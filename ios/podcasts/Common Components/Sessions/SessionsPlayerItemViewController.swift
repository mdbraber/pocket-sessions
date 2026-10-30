import Combine
import PocketCastsDataModel
import UIKit

/// Fork: wraps the episode Sessions list as a full-screen player tab (after Chapters,
/// before Bookmarks), following the current track.
class SessionsPlayerItemViewController: PlayerItemViewController {
    private let viewModel = EpisodeSessionsViewModel()
    private let controller: ThemedHostingController<EpisodeSessionsListView>

    private var cancellables = Set<AnyCancellable>()

    init() {
        controller = ThemedHostingController(rootView: EpisodeSessionsListView(viewModel: viewModel, style: .player))
        super.init(nibName: nil, bundle: nil)

        viewModel.onOpenSession = { row in
            // Open the session's playlist on its Session (lineup) tab. Switching tabs
            // closes the full-screen player on the way.
            PlaylistDetailViewModel.pendingInitialTab[row.storeUuid] = .lineup
            NavigationManager.shared.navigateTo(NavigationManager.filterPageKey, data: [NavigationManager.filterUuidKey: row.storeUuid])
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = controller.view.map {
            let view = UIStackView(arrangedSubviews: [$0])
            view.translatesAutoresizingMaskIntoConstraints = false
            view.backgroundColor = .clear
            return view
        } ?? UIView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        addChild(controller)
    }

    // MARK: - Player Events

    override func willBeAddedToPlayer() {
        // The player rebuilds its tabs on every track change, so this can run more
        // than once — drop stale subscriptions before adding new ones.
        cancellables.removeAll()
        updateCurrentEpisode()

        Constants.Notifications.playbackTrackChanged.publisher().sink { [weak self] _ in
            self?.updateCurrentEpisode()
        }.store(in: &cancellables)

        // Fork: whether a session covers this track changes when sessions are created or deleted
        // (here or by sync), not only when the track does.
        SessionStore.changed.publisher().receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.updateAddToSession()
        }.store(in: &cancellables)
    }

    override func willBeRemovedFromPlayer() {
        cancellables.removeAll()
        viewModel.episodeUuid = nil
    }

    private func updateCurrentEpisode() {
        let episode = PlaybackManager.shared.currentEpisode as? Episode
        viewModel.episodeUuid = episode?.uuid
        updateAddToSession()
    }

    private func updateAddToSession() {
        let episode = PlaybackManager.shared.currentEpisode as? Episode
        // Sessions exist only for subscribed podcasts — drop the Add to Session row when
        // nothing could receive this track (unsubscribed podcast, no covering session),
        // matching every other surface. Re-evaluated per track, since the player's tab
        // follows playback rather than a fixed episode.
        let canAdd = episode.map { episode in
            DataManager.shared.findPodcast(uuid: episode.podcastUuid) != nil
                || !SessionManager.shared.sessionsCovering(podcastUuid: episode.podcastUuid).isEmpty
        } ?? false
        viewModel.onAddToSession = canAdd ? addToSessionAction : nil
    }

    /// Held separately so `updateCurrentEpisode` can attach or detach it per track.
    private lazy var addToSessionAction: () -> Void = { [weak self] in
        // The standard add flow; any "which session?" picker presents over the player.
        guard let self, let episode = PlaybackManager.shared.currentEpisode as? Episode else { return }
        SessionManager.shared.addToSessions(episodeUuids: [episode.uuid], preferred: nil, presenting: self)
    }
}
