import Combine
import UIKit
import SwiftUI
import PocketCastsDataModel
import PocketCastsServer
import PocketCastsUtils

class NewPlaylistCell: ThemeableCell {
    let playlistMetadataLoader = PlaylistMetadataLoader.shared

    lazy var artworkImageSource: UIView = {
        let view = UIView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.backgroundColor = .clear
        return view
    }()

    static let reuseIdentifier = "PlaylistCell"
    static let cellHeight = 81.0

    lazy var separatorView: UIView = {
        let view = UIView()
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    private var viewModel = NewPlaylistCellViewModel()
    private var playlistCountLoadTask: Task<Void, Never>?
    private var playlistImageLoadTask: Task<Void, Never>?
    private var badgeLoadTask: Task<Void, Never>?
    private var playlistID: String = ""
    private var cancellables = Set<AnyCancellable>()

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        updateAccessoryLayoutMargins()
    }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        // Fork: chevrons mark folders only — playlist rows go without.
        accessoryType = .none

        self.style = .primaryUi02
        iconStyle = .primaryIcon02

        updateColor()

        separatorView.backgroundColor = AppTheme.colorForStyle(.primaryUi05)

        separatorInset = UIEdgeInsets(top: 0, left: .greatestFiniteMagnitude, bottom: 0, right: 0)
        updateAccessoryLayoutMargins()

        self.contentConfiguration = UIHostingConfiguration {
            NewPlaylistCellView(viewModel: viewModel)
                .environmentObject(Theme.shared)
        }
        .margins(.vertical, 12)
        // Symmetric row insets — the trailing side matches the leading 16.
        .margins(.horizontal, 16)

        addSubview(artworkImageSource)
        addSubview(separatorView)
        bringSubviewToFront(separatorView)
        NSLayoutConstraint.activate([
            artworkImageSource.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor, constant: 16.0),
            artworkImageSource.widthAnchor.constraint(equalToConstant: 56.0),
            artworkImageSource.heightAnchor.constraint(equalToConstant: 56.0),
            artworkImageSource.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),

            separatorView.bottomAnchor.constraint(equalTo: bottomAnchor),
            separatorView.leadingAnchor.constraint(equalTo: leadingAnchor),
            separatorView.trailingAnchor.constraint(equalTo: trailingAnchor),
            separatorView.heightAnchor.constraint(equalToConstant: 1.0)
        ])
    }

    override func setSelected(_ selected: Bool, animated: Bool) {
        super.setSelected(selected, animated: animated)
        ensureCorrectReorderColor()
    }

    override func setHighlighted(_ highlighted: Bool, animated: Bool) {
        super.setHighlighted(highlighted, animated: animated)
        ensureCorrectReorderColor()
    }

    private func ensureCorrectReorderColor() {
        let theme = themeOverride ?? Theme.shared.activeTheme

        overrideUserInterfaceStyle = theme.isDark ? .dark : .light
    }

    override func updateColor() {
        super.updateColor()
        separatorView.backgroundColor = AppTheme.colorForStyle(.primaryUi05)
    }

    @MainActor required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func reset() {
        viewModel.playlistName = ""
        viewModel.isSmartPlaylist = false
        viewModel.episodesCount = 0
        viewModel.images = []
        viewModel.displayType = .count
        viewModel.badgeType = .off
        viewModel.badgeCount = 0
        playlistCountLoadTask?.cancel()
        playlistCountLoadTask = nil
        playlistImageLoadTask?.cancel()
        playlistImageLoadTask = nil
        badgeLoadTask?.cancel()
        badgeLoadTask = nil
        if FeatureFlag.playlistCacheInvalidation.enabled {
            cancellables.removeAll()
        }
        let playlistID = self.playlistID
        Task {
            await playlistMetadataLoader.cancelLoadCount(for: playlistID)
            await playlistMetadataLoader.cancelLoadImages(for: playlistID)
        }
    }

    /// Fork: the Switch Session sheet's "Up Next" row — identical layout to a playlist
    /// row, with the up-next glyph on the artwork tile and the queue count trailing.
    func configureUpNext(title: String = L10n.upNext, episodeCount: Int) {
        reset()
        viewModel.playlistName = title
        viewModel.displayType = .upNext
        viewModel.episodesCount = episodeCount
    }

    /// Fork: subtitle for session stores ("Session playlist · fed from ...").
    func setSessionSubtitle(_ subtitle: String?) {
        viewModel.sessionSubtitle = subtitle
    }

    func set(playlistName: String, isManualPlaylist: Bool) {
        viewModel.playlistName = playlistName
        viewModel.isSmartPlaylist = !isManualPlaylist
    }

    func loadMetadata(for playlist: EpisodeFilter) {
        playlistID = playlist.uuid

        // Fork: the row badge (replaces the plain count when a type is chosen).
        let badgeType = Settings.playlistsBadgeType
        viewModel.badgeType = badgeType
        badgeLoadTask?.cancel()
        badgeLoadTask = nil
        if badgeType != .off {
            let loadingPlaylist = playlist.uuid
            let cache = PlaylistBadgeCountCache.shared
            if let cached = cache.count(forPlaylist: loadingPlaylist, badgeType: badgeType) {
                if cached != viewModel.badgeCount {
                    viewModel.badgeCount = cached
                }
            } else {
                // Detached: a plain `Task` here inherits the cell's main actor, and some badge
                // types load the playlist's whole episode list to count it.
                badgeLoadTask = Task.detached(priority: .utility) { [weak self] in
                    let generation = cache.generation
                    let count = SessionFeederEngine.badgeCount(forPlaylist: playlist, badgeType: badgeType)
                    cache.store(count, forPlaylist: loadingPlaylist, badgeType: badgeType, generation: generation)
                    guard let self, !Task.isCancelled else { return }
                    await MainActor.run {
                        // The cell may have been reused for another playlist (or another badge
                        // type) while the count was worked out.
                        guard self.playlistID == loadingPlaylist, self.viewModel.badgeType == badgeType else { return }
                        if count != self.viewModel.badgeCount {
                            self.viewModel.badgeCount = count
                        }
                    }
                }
            }
        }

        // Cancel previous subscriptions and set up new ones for this playlist
        if FeatureFlag.playlistCacheInvalidation.enabled {
            cancellables.removeAll()
            subscribeToUpdates(for: playlist.uuid)
        }

        playlistCountLoadTask = Task { [weak self] in
            guard let self else { return }
            let loadingPlaylist = playlistID

            if FeatureFlag.playlistDataCacheBeforeQuery.enabled {
                if let cachedCount = await self.playlistMetadataLoader.cachedCount(for: playlist.uuid) {
                    await MainActor.run {
                        self.viewModel.episodesCount = cachedCount
                    }
                }
            }

            let count = await self.playlistMetadataLoader.loadCount(for: playlist)
            if self.playlistID != loadingPlaylist {
                return
            }
            await MainActor.run {
                if count != self.viewModel.episodesCount {
                    self.viewModel.episodesCount = count
                }
            }
        }
        playlistImageLoadTask = Task { [weak self] in
            guard let self else { return }
            let loadingPlaylist = playlistID

            if FeatureFlag.playlistDataCacheBeforeQuery.enabled {
                if let cachedImages = await self.playlistMetadataLoader.cachedImages(for: playlist.uuid) {
                    self.viewModel.images = cachedImages
                }
            }

            let images = await self.playlistMetadataLoader.loadImages(for: playlist)
            if self.playlistID != loadingPlaylist {
                return
            }
            await MainActor.run {
                if images != self.viewModel.images {
                    self.viewModel.images = images
                }
            }
        }
    }

    /// Subscribe to metadata updates for the specified playlist.
    /// This enables reactive updates when counts or images change from other sources.
    private func subscribeToUpdates(for playlistID: String) {
        // Subscribe to count updates
        playlistMetadataLoader.countUpdatesPublisher
            .filter { $0.playlistID == playlistID }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] update in
                guard let self, self.playlistID == playlistID else { return }
                if update.count != self.viewModel.episodesCount {
                    self.viewModel.episodesCount = update.count
                }
            }
            .store(in: &cancellables)

        // Subscribe to image updates
        playlistMetadataLoader.imageUpdatesPublisher
            .filter { $0.playlistID == playlistID }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] update in
                guard let self, self.playlistID == playlistID else { return }
                if update.images != self.viewModel.images {
                    self.viewModel.images = update.images
                }
            }
            .store(in: &cancellables)
    }

    func hideSeparator(_ hide: Bool) {
        separatorView.alpha = hide ? 0 : 1
    }
}

/// Fork: a playlist row's badge number, remembered per playlist so scrolling a row back into view
/// (or a table reload that changes nothing) doesn't count the playlist again.
///
/// It owns no data: everything is dropped on any of the notifications that make the Playlists page
/// reload or that can move a count, and the next row to appear counts afresh.
final class PlaylistBadgeCountCache {
    static let shared = PlaylistBadgeCountCache()

    private struct Key: Hashable {
        let playlistUuid: String
        let badgeType: BadgeType
    }

    private let lock = NSLock()
    private var counts = [Key: Int]()
    private var currentGeneration = 0
    private var observers = [NSObjectProtocol]()

    private init() {
        let names: [Notification.Name] = [
            Constants.Notifications.playlistChanged,
            PlaylistFolderManager.foldersChanged,
            SessionStore.changed,
            Constants.Notifications.episodePlayStatusChanged,
            Constants.Notifications.episodeArchiveStatusChanged,
            Constants.Notifications.upNextQueueChanged,
            Constants.Notifications.manyEpisodesChanged,
            Constants.Notifications.episodeStarredChanged,
            Constants.Notifications.episodeDownloaded,
            Constants.Notifications.episodeDownloadStatusChanged,
            ServerNotifications.podcastsRefreshed,
            ServerNotifications.syncCompleted
        ]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.invalidate()
            }
        }
    }

    /// Bumped by every `invalidate()`. Read it before counting and hand it to `store`, so a count
    /// that was under way when the data changed is not remembered.
    var generation: Int {
        lock.lock()
        defer { lock.unlock() }
        return currentGeneration
    }

    func count(forPlaylist playlistUuid: String, badgeType: BadgeType) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return counts[Key(playlistUuid: playlistUuid, badgeType: badgeType)]
    }

    func store(_ count: Int, forPlaylist playlistUuid: String, badgeType: BadgeType, generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard generation == currentGeneration else { return }
        counts[Key(playlistUuid: playlistUuid, badgeType: badgeType)] = count
    }

    func invalidate() {
        lock.lock()
        currentGeneration += 1
        counts.removeAll()
        lock.unlock()
    }
}
