import Combine
import Kingfisher
import PocketCastsDataModel
import PocketCastsServer
import PocketCastsUtils
import SafariServices
import UIKit
import WebKit

class EpisodeDetailViewController: FakeNavViewController, UIDocumentInteractionControllerDelegate {
    @IBOutlet var containerScrollView: PagedUIScrollView!

    private var cancellables = Set<AnyCancellable>()

    // Tabs
    private var tabContainerView: UIView? = nil
    private var tabContainerTrailingAnchor: NSLayoutConstraint? = nil
    private var tabViewModel: EpisodeTabsViewModel? = nil

    private lazy var bookmarksController: BookmarkEpisodeListController = {
        return BookmarkEpisodeListController(episode: episode, themeOverride: themeOverride)
    }()

    // Fork: the Sessions tab — sessions whose lineup holds this episode.
    private lazy var sessionsViewModel: EpisodeSessionsViewModel = {
        let viewModel = EpisodeSessionsViewModel(episodeUuid: episode.uuid)
        viewModel.onOpenSession = { [weak self] row in
            // Open the session's playlist on its Session (lineup) tab, dismissing this card first.
            PlaylistDetailViewModel.pendingInitialTab[row.storeUuid] = .lineup
            self?.dismiss(animated: true) {
                NavigationManager.shared.navigateTo(NavigationManager.filterPageKey, data: [NavigationManager.filterUuidKey: row.storeUuid])
            }
        }
        // Sessions exist only for subscribed podcasts — leave the Add to Session row off
        // when nothing could receive the episode (podcast unsubscribed, no covering session).
        if DataManager.shared.findPodcast(uuid: episode.podcastUuid) != nil
            || !SessionManager.shared.sessionsCovering(podcastUuid: episode.podcastUuid).isEmpty {
            viewModel.onAddToSession = { [weak self] in
                // The standard add flow; any "which session?" picker presents over this card
                // (without dismissing it), and the list refreshes via playlistChanged.
                guard let self else { return }
                SessionManager.shared.addToSessions(episodeUuids: [self.episode.uuid], preferred: nil, presenting: self)
            }
        }
        return viewModel
    }()

    private lazy var sessionsController = ThemedHostingController(rootView: EpisodeSessionsListView(viewModel: sessionsViewModel, style: .episodeCard))

    @IBOutlet var podcastImage: PodcastImageView!
    @IBOutlet var episodeName: ThemeableLabel! {
        didSet {
            episodeName.font = UIFont.font(ofSize: 22, weight: .bold, scalingWith: .title2)
            episodeName.adjustsFontForContentSizeCategory = true
        }
    }

    @IBOutlet var podcastName: UILabel! {
        didSet {
            let tapGesture = UITapGestureRecognizer(target: self, action: #selector(podcastNameTapped))
            podcastName.addGestureRecognizer(tapGesture)
            podcastName.isUserInteractionEnabled = true
            podcastName.font = UIFont.font(ofSize: 16, weight: .medium, scalingWith: .callout)
            podcastName.adjustsFontForContentSizeCategory = true
        }
    }

    @IBOutlet var episodeChevron: UIImageView! {
        didSet {
            let tapGesture = UITapGestureRecognizer(target: self, action: #selector(podcastNameTapped))
            episodeChevron.addGestureRecognizer(tapGesture)
            episodeChevron.isUserInteractionEnabled = true
        }
    }

    @IBOutlet var downloadIndicator: AngularProgressIndicator!

    @IBOutlet var topDivider: ThemeDividerView!
    @IBOutlet var bottomDivider: ThemeDividerView!

    @IBOutlet var showNotesHolderView: UIView!
    @IBOutlet var showNotesHolderViewHeight: NSLayoutConstraint!
    @IBOutlet var showNotesHolderTopAnchor: NSLayoutConstraint!
    @IBOutlet var loadingIndicator: UIActivityIndicatorView!
    var showNotesWebViewTopConstraint: NSLayoutConstraint?
    @IBOutlet var transcriptExcerpt: UIView?

    /// Fork: the constraints installed by `applyArtworkAspectRatio`, kept so a second load can
    /// replace rather than stack them.
    private var artworkAspectConstraints: [NSLayoutConstraint] = []
    private var appliedArtworkAspect: CGFloat = 0

    /// Fork: hosts the episode screen's chapter list. See EpisodeDetailViewController+Chapters.
    var chaptersHostingController: UIViewController?

    @IBOutlet var mainScrollView: UIScrollView! {
        didSet {
            mainScrollView.contentInset = UIEdgeInsets(top: EpisodeDetailConstants.topPadding, left: 0, bottom: Constants.effectiveMiniPlayerOffset, right: 0)
            mainScrollView.delegate = self
        }
    }

    @IBOutlet var buttonsStackView: UIStackView!
    @IBOutlet var downloadBtn: UIButton! {
        didSet {
            downloadBtn.titleLabel?.font = UIFont.font(ofSize: 13, weight: .regular, scalingWith: .footnote, maxSizeCategory: .extraExtraExtraLarge)
            downloadBtn.titleLabel?.adjustsFontForContentSizeCategory = true
            downloadBtn.titleLabel?.numberOfLines = 3
            downloadBtn.imageView?.adjustsImageSizeForAccessibilityContentSizeCategory = true
        }
    }

    @IBOutlet var addButton: UIButton! {
        didSet {
            addButton.titleLabel?.font = UIFont.font(ofSize: 13, weight: .regular, scalingWith: .footnote, maxSizeCategory: .extraExtraExtraLarge)
            addButton.titleLabel?.adjustsFontForContentSizeCategory = true
            addButton.titleLabel?.numberOfLines = 3
        }
    }

    @IBOutlet var playPauseBtn: PlayPauseButton!

    @IBOutlet var playStatusButton: UIButton! {
        didSet {
            playStatusButton.titleLabel?.font = UIFont.font(ofSize: 13, weight: .regular, scalingWith: .footnote, maxSizeCategory: .extraExtraExtraLarge)
            playStatusButton.titleLabel?.adjustsFontForContentSizeCategory = true
            playStatusButton.titleLabel?.numberOfLines = 3
            // Fork: long-pressing Mark as Played offers Mark as Unplayed for a started episode.
            playStatusButton.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(episodeStatusLongPressed(_:))))
        }
    }

    @IBOutlet var archiveButton: UIButton! {
        didSet {
            archiveButton.titleLabel?.font = UIFont.font(ofSize: 13, weight: .regular, scalingWith: .footnote, maxSizeCategory: .extraExtraExtraLarge)
            archiveButton.titleLabel?.adjustsFontForContentSizeCategory = true
            archiveButton.titleLabel?.numberOfLines = 3
        }
    }

    @IBOutlet var episodeInfo: ThemeableLabel! {
        didSet {
            episodeInfo.style = .primaryText02
            episodeInfo.font = UIFont.font(ofSize: 15, weight: .regular, scalingWith: .subheadline)
        }
    }

    var themeOverride: Theme.ThemeType?

    @IBOutlet var progressView: UIView!
    @IBOutlet var progressWidthConstraint: NSLayoutConstraint!

    @IBOutlet var playPauseBtnWidth: NSLayoutConstraint!

    @IBOutlet var messageContainerView: UIView!

    @IBOutlet var messageView: RoundedBorderView! {
        didSet {
            messageView.getBorderColor = { [weak self] in AppTheme.episodeMessageBorderColor(for: self?.themeOverride) }
            messageView.getBgColor = { [weak self] in AppTheme.episodeMessageBackgroundColor(for: self?.themeOverride) }
        }
    }

    @IBOutlet var messageIcon: UIImageView!
    @IBOutlet var messageTitle: ThemeableLabel! {
        didSet {
            messageTitle.style = .primaryText01
            messageTitle.font = UIFont.font(ofSize: 16, weight: .medium, scalingWith: .callout)
            messageTitle.adjustsFontForContentSizeCategory = true
        }
    }

    @IBOutlet var messageDetails: ThemeableLabel! {
        didSet {
            messageDetails.style = .primaryText02
            messageDetails.font = UIFont.font(ofSize: 14, weight: .medium, scalingWith: .subheadline)
            messageDetails.adjustsFontForContentSizeCategory = true
        }
    }

    @IBOutlet var failedToLoadLabel: ThemeableLabel! {
        didSet {
            failedToLoadLabel.font = UIFont.font(ofSize: 16, weight: .regular, scalingWith: .callout)
            failedToLoadLabel.adjustsFontForContentSizeCategory = true
        }
    }

    @IBOutlet var tryAgainButton: UIButton! {
        didSet {
            tryAgainButton.titleLabel?.font = UIFont.font(ofSize: 14, weight: .semibold, scalingWith: .subheadline)
            tryAgainButton.titleLabel?.adjustsFontForContentSizeCategory = true
        }
    }

    private var docController: UIDocumentInteractionController?
    private var starButton: UIButton?

    private var episodeArtworkURL: URL?
    private var didResolveEpisodeArtwork = false
    private var didLoadBaseEpisodeArtwork = false

    var rawShowNotes: String?
    var lastThemeRenderedNotesIn: Theme.ThemeType?
    var downloadingShowNotes = false
    var showNotesWebView: WKWebView!
    var safariViewController: SFSafariViewController?

    var episode: Episode
    var podcast: Podcast
    var timestamp: TimeInterval?

    let viewSource: EpisodeDetailViewSource

    let fromPlaylist: AutoplayHelper.Playlist?

    private var currentTab: Tab = .details

    // Fork: the Sessions page only exists when the episode is in at least one lineup
    // (checked once at load). Page indices map through this list, not Tab raw values.
    private lazy var tabs: [Tab] = {
        var tabs: [Tab] = [.details]
        if !SessionManager.shared.sessionsHolding(episodeUuids: [episode.uuid]).isEmpty {
            tabs.append(.sessions)
        }
        tabs.append(.bookmarks)
        return tabs
    }()

    // MARK: - Init

    init(episodeUuid: String, source: EpisodeDetailViewSource, playlist: AutoplayHelper.Playlist? = nil, timestamp: TimeInterval? = nil) {
        // it's ok to crash here, an episode card with no episode or podcast is invalid
        episode = DataManager.shared.findEpisode(uuid: episodeUuid)!
        podcast = DataManager.shared.findPodcast(uuid: episode.podcastUuid, includeUnsubscribed: true)!
        viewSource = source
        fromPlaylist = playlist
        self.timestamp = timestamp
        super.init(nibName: "EpisodeDetailViewController", bundle: nil)
    }

    init(episodeUuid: String, podcast: Podcast, source: EpisodeDetailViewSource, playlist: AutoplayHelper.Playlist? = nil) {
        episode = DataManager.shared.findEpisode(uuid: episodeUuid)! // it's ok to crash here, an episode card with no episode is invalid
        self.podcast = podcast
        viewSource = source
        fromPlaylist = playlist

        super.init(nibName: "EpisodeDetailViewController", bundle: nil)
    }

    /// Fork: the session whose lineup this card was opened from (its store uuid). Playing
    /// from here must play WITHIN that session — otherwise the episode plays as an ordinary
    /// queue episode and the session it belongs to never becomes active.
    var playFromSessionStoreUuid: String?

    init(episode: Episode, podcast: Podcast, source: EpisodeDetailViewSource, playlist: AutoplayHelper.Playlist? = nil) {
        self.episode = episode
        self.podcast = podcast
        viewSource = source
        fromPlaylist = playlist

        super.init(nibName: "EpisodeDetailViewController", bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        mainScrollView?.delegate = nil
        showNotesWebView?.navigationDelegate = nil
    }

    // MARK: - View

    override func viewDidLoad() {
        super.viewDidLoad()

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: EpisodeDetailViewController, _) in
            controller.updateSize()
        }

        addBookmarksTabIfNeeded()

        closeTapped = { [weak self] in
            guard let self else { return }

            self.dismiss(animated: true, completion: nil)
            self.didDismiss()
        }

        presentationController?.delegate = self

        // Hide the scroll title if the tabs are visible
        if tabContainerView == nil {
            scrollPointToChangeTitle = episodeName.frame.origin.y + episodeName.bounds.height
            navTitle = episode.title
        }

        setupWebView()
        updateMessageView()
        mainScrollView.contentOffset.y = -100

        hideErrorMessage(hide: true)
        Analytics.track(.episodeDetailShown, properties: ["source": viewSource])

        didSwitchToTab(.details, animated: false)

        updateSize()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        didLoadBaseEpisodeArtwork = false
        updateDisplayedData()
        updateColors()

        loadShowNotes()
        loadEpisodeArtwork()
        loadChapters()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)

        bookmarksController.view.isHidden = false
        if tabs.contains(.sessions) {
            sessionsController.view.isHidden = false
        }

        addCustomObserver(Constants.Notifications.playbackStarted, selector: #selector(playbackEventDidFire))
        addCustomObserver(Constants.Notifications.playbackPaused, selector: #selector(playbackEventDidFire))
        addCustomObserver(Constants.Notifications.playbackEnded, selector: #selector(playbackEventDidFire))
        addCustomObserver(Constants.Notifications.playbackProgress, selector: #selector(playbackEventDidFire))
        addCustomObserver(Constants.Notifications.playbackTrackChanged, selector: #selector(playbackEventDidFire))
        addCustomObserver(Constants.Notifications.upNextQueueChanged, selector: #selector(playbackEventDidFire))
        addCustomObserver(Constants.Notifications.upNextEpisodeAdded, selector: #selector(playbackEventDidFire))
        addCustomObserver(Constants.Notifications.upNextEpisodeRemoved, selector: #selector(playbackEventDidFire))
        addCustomObserver(Constants.Notifications.playbackProgress, selector: #selector(playbackProgressDidChange))

        addCustomObserver(Constants.Notifications.downloadProgress, selector: #selector(updateDownloadProgress))
        addCustomObserver(Constants.Notifications.episodeDownloaded, selector: #selector(episodeDownloadedEvent))
        addCustomObserver(.episodeEmbeddedArtworkLoaded, selector: #selector(episodeEmbeddedArtworkLoaded))

        addCustomObserver(Constants.Notifications.episodePlayStatusChanged, selector: #selector(specificEpisodeEventDidFire(_:)))
        addCustomObserver(Constants.Notifications.episodeArchiveStatusChanged, selector: #selector(specificEpisodeEventDidFire(_:)))
        addCustomObserver(Constants.Notifications.episodeDurationChanged, selector: #selector(specificEpisodeEventDidFire(_:)))
        addCustomObserver(Constants.Notifications.episodeStarredChanged, selector: #selector(specificEpisodeEventDidFire(_:)))
        addCustomObserver(Constants.Notifications.episodeDownloadStatusChanged, selector: #selector(specificEpisodeEventDidFire(_:)))
        addCustomObserver(ServerNotifications.episodeTypeOrLengthChanged, selector: #selector(specificEpisodeEventDidFire(_:)))

        addCustomObserver(Constants.Notifications.manyEpisodesChanged, selector: #selector(generalEpisodeEventDidFire))

        AnalyticsHelper.episodeOpened(podcastUuid: episode.podcastUuid, episodeUuid: episode.uuid)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)

        removeAllCustomObservers()
    }

    private var lastLayedOutWidth: CGFloat = 0
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        // Hide the scroll title if the tabs are visible
        if tabContainerView == nil {
            scrollPointToChangeTitle = episodeName.frame.origin.y + episodeName.bounds.height
        }

        if lastLayedOutWidth != view.bounds.width {
            lastLayedOutWidth = view.bounds.width
            // make the play button smaller on tiny phones and iPad split screen tiny view
            if lastLayedOutWidth <= 320 {
                playPauseBtnWidth.constant = 60
                view.layoutIfNeeded()
            }
        }
    }

    // MARK: - Event Based Updates

    @objc private func specificEpisodeEventDidFire(_ notification: Notification) {
        guard let episodeUuid = notification.object as? String, episodeUuid == episode.uuid else {
            return
        }

        updateDisplayedData()
    }

    @objc private func playbackEventDidFire() {
        updateDisplayedData()
    }

    @objc private func updateDownloadProgress() {
        updateDisplayedData(reloadingEpisode: false)
    }

    @objc private func episodeDownloadedEvent() {
        didLoadBaseEpisodeArtwork = false
        updateDisplayedData()
        updateColors()
    }

    @objc private func episodeEmbeddedArtworkLoaded() {
        guard episodeArtworkURL == nil else { return }

        didLoadBaseEpisodeArtwork = false
        updateArtwork()
    }

    @objc private func generalEpisodeEventDidFire() {
        updateDisplayedData()
    }

    // MARK: - Scroll View Delegate

    override func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // If we're not changing pages, then forward the event to the fake nav bar
        guard scrollView == containerScrollView else {
            super.scrollViewDidScroll(scrollView)
            return
        }

        let currentPage = containerScrollView.currentPage

        // If we're swiping to the first page, then allow the navbar shadow to be shown, or hide it if not
        if tabs[safe: currentPage] == .details {
            super.scrollViewDidScroll(mainScrollView)
        } else {
            setShadowVisible(false)
        }

        // Hides the vertical scroll indicators when changing pages
        mainScrollView.hideVerticalScrollIndicator()

        guard let tab = tabs[safe: currentPage], tab != currentTab else {
            return
        }

        didSwitchToTab(tab)
    }

    // MARK: - Update Display

    func updateDisplayedData(reloadingEpisode: Bool = true) {
        if Thread.isMainThread {
            performUpdateDisplayedData(reloadingEpisode: reloadingEpisode)
        } else {
            DispatchQueue.main.sync { [weak self] in
                guard let self else { return }

                self.performUpdateDisplayedData(reloadingEpisode: reloadingEpisode)
            }
        }
    }

    private func performUpdateDisplayedData(reloadingEpisode: Bool = true) {
        if reloadingEpisode {
            guard let updatedEpisode = DataManager.shared.findEpisode(uuid: episode.uuid) else { return }
            episode = updatedEpisode
        }

        if episode.downloading() || episode.queued() || episode.waitingForWifi() {
            if downloadIndicator.isHidden { downloadIndicator.isHidden = false }

            if episode.waitingForWifi() {
                downloadBtn.setTitle(L10n.cancel, for: .normal)
                downloadIndicator.progress = 1
                downloadIndicator.color = ThemeColor.secondaryIcon01(for: themeOverride)
            } else if let progress = DownloadManager.shared.progressManager.progress(forEpisodeUuid: episode.uuid) {
                downloadBtn.setTitle(progress.percentageProgressAsString(), for: .normal)
                downloadIndicator.progress = CGFloat(progress.progress())
            } else {
                downloadBtn.setTitle(L10n.podcastDetailsQueued, for: .normal)
                downloadIndicator.progress = 0.1
            }
        } else {
            if !downloadIndicator.isHidden { downloadIndicator.isHidden = true }
        }

        episodeName.text = episode.displayableTitle()
        podcastName.text = podcast.title
        updateArtwork()

        episodeInfo.text = DateFormatHelper.shared.longLocalizedFormat(episode.publishedDate) + " · " + episode.displayableTimeLeft()

        updateStar()

        updateButtonStates()
        updateProgress()
        updateMessageView()
        updateColors()
    }

    private func updateArtwork() {
        guard Settings.loadEmbeddedImages else {
            didLoadBaseEpisodeArtwork = false
            podcastImage.setPodcast(uuid: podcast.uuid, size: .page)
            return
        }

        if let episodeArtworkURL {
            podcastImage.setEpisodeArtwork(url: episodeArtworkURL, size: .page) { [weak self] image in
                self?.applyArtworkAspectRatio(of: image)
            }
        } else if !didResolveEpisodeArtwork, !EpisodeArtwork().isCached(episodeUuid: episode.uuid) {
            podcastImage.setPlaceholder(size: .page)
        } else if !didLoadBaseEpisodeArtwork {
            // Reading embedded artwork from a downloaded file is expensive. Only retry when
            // artwork becomes available, a download finishes, or the screen is revisited.
            didLoadBaseEpisodeArtwork = true
            podcastImage.imageView?.kf.cancelDownloadTask()
            podcastImage.setBaseEpisode(episode: episode, size: .page)
        }
    }

    /// Fork: gives the artwork box one of two shapes — 1:1 or 16:9.
    ///
    /// The XIB pins it to 1:1 and `PodcastImageView` crops to fill, which is right for podcast
    /// covers, square by convention. A video podcast's episode image is a 16:9 frame, and squaring
    /// it cut both ends off, taking the title text with them.
    ///
    /// Snapped to those two ratios rather than tracking the image's own: thumbnails are rarely
    /// exactly 16:9 (letterboxing, odd encoder sizes), and honouring each one's true ratio makes
    /// the box jitter between episodes. Two shapes read as deliberate; a hundred near-16:9 ones
    /// read as broken.
    private func applyArtworkAspectRatio(of image: UIImage) {
        guard image.size.width > 0, image.size.height > 0 else { return }
        // Anything meaningfully wider than tall is treated as widescreen. The midpoint between 1:1
        // and 16:9 keeps a 4:3 frame (1.33) on the widescreen side, where it belongs — cropping it
        // to a square would lose just as much.
        let wide = (image.size.width / image.size.height) > 1.2
        let aspect: CGFloat = wide ? 16.0 / 9.0 : 1.0

        guard artworkAspectConstraints.isEmpty || appliedArtworkAspect != aspect else { return }

        NSLayoutConstraint.deactivate(artworkAspectConstraints)
        artworkAspectConstraints = []
        appliedArtworkAspect = aspect

        // Square is the XIB's own state — restore it by reactivating what is already there rather
        // than layering an equivalent constraint on top.
        let xibRatio = podcastImage.constraints.filter {
            $0.firstAttribute == .width && $0.secondAttribute == .height && $0.firstItem === podcastImage
        }
        guard wide else {
            xibRatio.forEach { $0.isActive = true }
            view.layoutIfNeeded()
            return
        }

        xibRatio.forEach { $0.isActive = false }
        // The XIB leaves the size ambiguous (two `<=175` limits tied together by 1:1), so pin the
        // width explicitly — without it, dropping 1:1 leaves nothing to resolve the width against.
        let width = podcastImage.widthAnchor.constraint(equalToConstant: Self.artworkMaxDimension)
        width.priority = .required - 1 // stays under the XIB's own <=175 limits
        let ratio = podcastImage.widthAnchor.constraint(equalTo: podcastImage.heightAnchor, multiplier: aspect)
        artworkAspectConstraints = [width, ratio]
        NSLayoutConstraint.activate(artworkAspectConstraints)
        view.layoutIfNeeded()
    }

    private static let artworkMaxDimension: CGFloat = 175

    private func loadEpisodeArtwork() {
        guard Settings.loadEmbeddedImages, !didResolveEpisodeArtwork else { return }

        let podcastUuid = episode.parentIdentifier()
        let episodeUuid = episode.uuid
        Task { @MainActor [weak self] in
            let url = try? await ShowInfoCoordinator.shared.loadEpisodeArtworkUrl(podcastUuid: podcastUuid, episodeUuid: episodeUuid)
            guard let self, self.episode.uuid == episodeUuid else { return }
            self.episodeArtworkURL = url
            self.didResolveEpisodeArtwork = true
            self.updateArtwork()
        }
    }

    @objc private func playbackProgressDidChange() {
        updateProgress()
    }

    override func handleThemeChanged() {
        updateColors()
    }

    func updateStar() {
        guard let starButton else { return }

        let starImageName = episode.keepEpisode ? "star_filled" : "star_empty"
        starButton.setImage(UIImage(named: starImageName), for: .normal)
        starButton.accessibilityLabel = episode.keepEpisode ? L10n.statusStarred : L10n.statusNotStarred
        starButton.accessibilityHint = episode.keepEpisode ? L10n.accessibilityHintUnstar : L10n.accessibilityHintStar
    }

    func updateColors() {
        episodeInfo.themeOverride = themeOverride
        topDivider.themeOverride = themeOverride
        bottomDivider.themeOverride = themeOverride
        episodeName.themeOverride = themeOverride

        let bgColor = ThemeColor.primaryUi01(for: themeOverride)
        showNotesWebView.backgroundColor = bgColor
        view.backgroundColor = bgColor

        let podcastColor = (themeOverride?.isDark ?? Theme.isDarkTheme) ? ColorManager.darkThemeTint(for: podcast) : ColorManager.lightThemeTint(for: podcast)
        podcastName.textColor = ThemeColor.podcastText02(podcastColor: podcastColor, for: themeOverride)
        episodeChevron.tintColor = ThemeColor.podcastIcon02(podcastColor: podcastColor, for: themeOverride)
        progressView.backgroundColor = ThemeColor.podcastIcon02(podcastColor: podcastColor, for: themeOverride)
        loadingIndicator.color = ThemeColor.podcastIcon02(podcastColor: podcastColor, for: themeOverride)

        let actionColor = podcast.iconTintColor(for: themeOverride)
        downloadBtn.tintColor = episode.downloaded(pathFinder: DownloadManager.shared) ? AppTheme.successGreen() : actionColor
        addButton.tintColor = actionColor
        playPauseBtn.circleColor = actionColor
        playPauseBtn.playButtonColor = bgColor
        playStatusButton.tintColor = actionColor
        archiveButton.tintColor = actionColor
        downloadIndicator.color = episode.waitingForWifi() ? ThemeColor.secondaryIcon01(for: themeOverride) : actionColor

        let primaryText02 = ThemeColor.primaryText02(for: themeOverride)
        downloadBtn.setTitleColor(primaryText02, for: .normal)
        addButton.setTitleColor(primaryText02, for: .normal)
        playStatusButton.setTitleColor(primaryText02, for: .normal)
        archiveButton.setTitleColor(primaryText02, for: .normal)

        messageIcon.tintColor = primaryText02

        if lastThemeRenderedNotesIn != (themeOverride ?? Theme.shared.activeTheme) {
            renderShowNotes()
        }

        updateButtonStates()
        updateNavColors(bgColor: bgColor, titleColor: ThemeColor.secondaryText01(for: themeOverride), buttonColor: actionColor, buttonBackgroundColor: .clear)
    }

    @objc private func starTapped(_ sender: UIButton) {
        EpisodeManager.setStarred(!episode.keepEpisode, episode: episode, updateSyncStatus: SyncManager.isUserLoggedIn())
    }

    // MARK: - Sharing

    @objc private func shareTapped(_ sender: UIButton) {
        SharingModal.showModal(episode: episode, from: analyticsSource, in: self, usePlayerStyle: false, themeOverride: themeOverride)
    }

    @objc private func podcastNameTapped() {
        guard let podcast = episode.parentPodcast() else { return }

        Analytics.track(.episodeDetailPodcastNameTapped, properties: ["source": viewSource])

        dismiss(animated: true) {
            NavigationManager.shared.navigateTo(NavigationManager.podcastPageKey, data: [NavigationManager.podcastKey: podcast, NavigationManager.podcastSourceKey: PodcastScreenSource.episodeDetails])
        }
    }

    // MARK: - Orientation

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        .portrait // since this controller is presented modally it needs to tell iOS it only goes portrait
    }

    // MARK: - UIDocumentInteractionControllerDelegate

    func documentInteractionControllerDidDismissOpenInMenu(_ controller: UIDocumentInteractionController) {
        docController = nil
    }

    func episodeFileAction(from sourceRect: CGRect) -> OptionAction? {
        guard episode.downloaded(pathFinder: DownloadManager.shared) else {
            return nil
        }
        let openFileAction = OptionAction(label: L10n.podcastShareOpenFile, icon: nil) { [weak self] in
            self?.shareEpisodeFile(sourceRect: sourceRect)
        }
        return openFileAction
    }

    func shareEpisodeFile(sourceRect: CGRect) {
        let fileUrl = URL(fileURLWithPath: episode.pathToDownloadedFile(pathFinder: DownloadManager.shared))
        docController = UIDocumentInteractionController(url: fileUrl)
        docController?.name = episode.displayableTitle()
        docController?.delegate = self

        Analytics.track(.podcastShared, properties: ["type": "episode_file", "source": analyticsSource])

        let canOpen = docController?.presentOpenInMenu(from: sourceRect, in: view, animated: true) ?? false
        if !canOpen {
            let alert = UIAlertController(title: L10n.error, message: L10n.podcastShareEpisodeErrorMsg, preferredStyle: UIAlertController.Style.alert)
            alert.addAction(UIAlertAction(title: L10n.ok, style: UIAlertAction.Style.cancel, handler: nil))
            present(alert, animated: true, completion: nil)

            docController?.delegate = nil
            docController = nil
        }
    }

    // MARK: - Show notes error handling

    @IBAction func reloadShowNotes(_ sender: Any) {
        loadShowNotes()
    }

    func hideErrorMessage(hide: Bool) {
        tryAgainButton.isHidden = hide
        failedToLoadLabel.isHidden = hide
    }

    private func didDismiss() {
        Analytics.track(.episodeDetailDismissed, properties: ["source": viewSource])
    }

    private enum Tab: Int, AnalyticsDescribable {
        case details, sessions, bookmarks

        var analyticsDescription: String {
            switch self {
            case .details:
                return "details"
            case .sessions:
                return "sessions"
            case .bookmarks:
                return "bookmarks"
            }
        }

        var title: String {
            switch self {
            case .details:
                return L10n.episodeDetailsTitle
            case .sessions:
                return L10n.sessions
            case .bookmarks:
                return L10n.bookmarks
            }
        }
    }
}

// MARK: - UIAdaptivePresentationControllerDelegate

extension EpisodeDetailViewController: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        didDismiss()
    }
}

// MARK: - Analytics

extension EpisodeDetailViewController: AnalyticsSourceProvider {
    var analyticsSource: AnalyticsSource {
        .episodeDetail
    }
}

// MARK: - Bookmark Tabs
private extension EpisodeDetailViewController {
    private func addBookmarksTabIfNeeded() {
        containerScrollView.addPage(mainScrollView)

        // Fork: the Sessions page sits between Details and Bookmarks, but only when the
        // episode is in at least one lineup (page order must match the `tabs` list).
        if tabs.contains(.sessions), let sessionsView = sessionsController.view {
            sessionsView.translatesAutoresizingMaskIntoConstraints = false

            // Same trick as bookmarks below: kept hidden until viewDidAppear so it
            // doesn't animate into position when added.
            sessionsView.isHidden = true

            containerScrollView.addPage(sessionsView, padding: .init(top: EpisodeDetailConstants.topPadding, left: 0, bottom: 0, right: 0))

            addChild(sessionsController)
            sessionsController.didMove(toParent: self)
        }

        guard let bookmarksView = bookmarksController.view else {
            return
        }

        bookmarksView.translatesAutoresizingMaskIntoConstraints = false

        // This fixes a bug where the view oddly animates into position when the view is added.
        // in viewDidAppear we mark this to false
        bookmarksView.isHidden = true

        containerScrollView.addPage(bookmarksView, padding: .init(top: EpisodeDetailConstants.topPadding, left: 0, bottom: 0, right: 0))
        containerScrollView.isPagingEnabled = true
        containerScrollView.isDirectionalLockEnabled = true
        containerScrollView.delegate = self

        mainScrollView.isDirectionalLockEnabled = true

        addChild(bookmarksController)
        bookmarksController.didMove(toParent: self)

        // Listen for changes to the items so we can hide the more button if needed
        bookmarksController.viewModel.$numberOfItems
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateRightButtons()
            }
            .store(in: &cancellables)

        addTabs()
    }

    private func addTabs() {
        let tabContainerView = UIView()
        tabContainerView.backgroundColor = .clear
        tabContainerView.translatesAutoresizingMaskIntoConstraints = false

        fakeNavView.addSubview(tabContainerView)

        let trailingAnchor = tabContainerView.trailingAnchor.constraint(equalTo: fakeNavView.safeAreaLayoutGuide.trailingAnchor)
        NSLayoutConstraint.activate([
            tabContainerView.leadingAnchor.constraint(equalTo: backBtn.trailingAnchor),
            trailingAnchor,
            tabContainerView.topAnchor.constraint(equalTo: backBtn.topAnchor),
            tabContainerView.bottomAnchor.constraint(equalTo: backBtn.bottomAnchor)
        ])

        self.tabContainerView = tabContainerView
        self.tabContainerTrailingAnchor = trailingAnchor

        let viewModel = EpisodeTabsViewModel(tabs: tabs.map { .init(title: $0.title) })

        let controller = ThemedHostingController(rootView: EpisodeDetailTabView(viewModel: viewModel))

        tabContainerView.addSubview(controller.view)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        controller.view.anchorToAllSidesOf(view: tabContainerView)
        addChild(controller)
        controller.didMove(toParent: self)

        tabViewModel = viewModel

        // Listen for if the user taps the tab button directly
        viewModel.$selectedTab
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.selectedTabDidChange()
            }
            .store(in: &cancellables)
    }

    func selectedTabDidChange() {
        guard let index = tabViewModel?.selectedIndex, let tab = tabs[safe: index], tab != currentTab else {
            return
        }

        containerScrollView.scrollToPage(index)
    }

    private func didSwitchToTab(_ tab: Tab, animated: Bool = true) {
        if currentTab != tab {
            Analytics.track(.episodeDetailTabChanged, properties: ["value": tab])
        }

        currentTab = tab
        tabViewModel?.selectTabIndex(tabs.firstIndex(of: tab) ?? 0)

        guard animated else {
            updateRightButtons()
            return
        }

        UIView.animate(withDuration: 0.2) {
            for button in self.rightActionButtons {
                button.alpha = 0
            }
        } completion: { _ in
            self.updateRightButtons()
        }
    }

    private func updateRightButtons() {
        removeAllButtons()

        switch currentTab {
        case .details:
            addRightAction(image: UIImage(named: "podcast-share"), accessibilityLabel: L10n.share, action: #selector(shareTapped(_:)))
            starButton = addRightAction(image: UIImage(named: "star_empty"), accessibilityLabel: L10n.starEpisode, action: #selector(starTapped(_:)))
            updateStar()
        case .sessions:
            break
        case .bookmarks:
            if bookmarksController.viewModel.numberOfItems != 0 {
                addRightAction(image: UIImage(named: "more"),
                               accessibilityLabel: L10n.accessibilityMoreActions,
                               action: #selector(showBookmarksMore(_:)))
            }

            break
        }

        adjustTabContainer()
        updateColors()
    }

    @objc private func showBookmarksMore(_ sender: UIButton) {
        bookmarksController.viewModel.showMoreOptions()
    }

    func adjustTabContainer() {
        guard let tabContainerView, let tabContainerTrailingAnchor else {
            return
        }

        tabContainerTrailingAnchor.isActive = false

        let anchor = rightActionButtons.last?.leadingAnchor ?? fakeNavView.safeAreaLayoutGuide.trailingAnchor
        let trailingAnchor = tabContainerView.trailingAnchor.constraint(equalTo: anchor)

        trailingAnchor.isActive = true

        self.tabContainerTrailingAnchor = trailingAnchor
    }
}

enum EpisodeDetailViewSource: String, AnalyticsDescribable {
    case bookmarks
    case discover
    case downloads
    case listeningHistory = "listening_history"
    case homeScreenWidget = "home_screen_widget"
    case filters
    case podcastScreen = "podcast_screen"
    case starred
    case upNext = "up_next"

    var analyticsDescription: String { rawValue }
}

// MARK: - Constants
private enum EpisodeDetailConstants {
    /// The amount of padding to apply to the top of the view
    /// This allows it to clear the fake nav bar
    static let topPadding = 56.0
}

// MARK: - Dynamic Type support
extension EpisodeDetailViewController {

    func updateSize() {
        let metric = UIFontMetrics(forTextStyle: .largeTitle)
        let iconSize = max(24, metric.scaledValue(for: 24))
        messageIcon.updateSizeConstraints(to: iconSize)
        downloadIndicator.updateSizeConstraints(to: iconSize)
    }
}
