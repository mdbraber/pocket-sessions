import UIKit
import SwiftUI
import PocketCastsDataModel
import PocketCastsServer
import PocketCastsUtils

/// Fork: the global Inbox tab — one triage stream of newly-arrived episodes. Tap opens
/// the episode card (never plays); swipes queue, shelve, keep, or archive. Decisive
/// actions anywhere in the app clear entries, so the list tends to zero by itself.
/// Episode search under the counts line, and a ⋯ options button mirroring the playlist
/// page's: Chromecast, multi-select, grouping (release-date buckets by default),
/// download all, archive all.
class InboxViewController: PCViewController, UITableViewDataSource, UITableViewDelegate {
    private static let episodeCellId = "EpisodeCell"
    private static let groupByKey = "SJInboxGroupBy"
    private static let groupLimitKey = "SJInboxGroupLimit"
    private static let reverseGroupKey = "SJInboxReverseGroup"
    private static let groupAddedOnTopKey = "SJInboxGroupAddedOnTop"

    private struct Group {
        let title: String?
        let episodes: [BaseEpisode]
    }

    private let table = ThemeableTable()
    private let countsLabel = ThemeableLabel()
    private var allEpisodes: [BaseEpisode] = [] {
        didSet { cachedVisibleEpisodes = nil }
    }

    private var groups: [Group] = []
    private var searchTerm = "" {
        didSet { cachedVisibleEpisodes = nil }
    }

    /// `visibleEpisodes`, computed once per change of the list or the search term.
    private var cachedVisibleEpisodes: [BaseEpisode]?

    // MARK: - Reload coalescing

    /// A reload is already queued for this run loop turn.
    private var reloadScheduled = false
    /// Something changed while the list was off screen; reload when it comes back.
    private var dataIsStale = true
    private var searchController: PCSearchBarController?
    private var searchHeaderContainer: UIView?
    private var ellipsisButton: UIBarButtonItem?
    private var clearFooterHost: UIHostingController<AnyView>?

    // MARK: - Multi-select state

    var selectedEpisodes = [BaseEpisode]() {
        didSet {
            // The select/deselect paths keep `selectedUuids` in step themselves (O(1) per row);
            // this only catches wholesale changes (clear, filter).
            if selectedUuids.count != selectedEpisodes.count {
                selectedUuids = Set(selectedEpisodes.map(\.uuid))
            }
            multiSelectFooter.setSelectedCount(count: selectedEpisodes.count)
            updateSelectAllBtn()
        }
    }

    /// The uuids of `selectedEpisodes`, for O(1) "is this row selected".
    private var selectedUuids = Set<String>()

    var multiSelectGestureInProgress = false
    var multiSelectActionInProgress = false
    var multiSelectFooter: MultiSelectFooterView!
    var multiSelectFooterBottomConstraint: NSLayoutConstraint!
    var multiSelectAllBarButton: UIBarButtonItem?

    var isMultiSelectEnabled = false {
        didSet {
            guard oldValue != isMultiSelectEnabled else { return }
            setEnclosingTabBarHidden(isMultiSelectEnabled, animated: false)
            table.beginUpdates()
            table.setEditing(isMultiSelectEnabled, animated: true)
            table.endUpdates()

            if isMultiSelectEnabled {
                multiSelectFooter.setSelectedCount(count: selectedEpisodes.count)
                multiSelectFooter.isHidden = false
                multiSelectFooterBottomConstraint.constant = Constants.effectiveFooterViewPadding
                table.contentInset.bottom = Constants.effectiveMiniPlayerOffset + 80
            } else {
                multiSelectFooter.isHidden = true
                selectedEpisodes.removeAll()
                table.contentInset.bottom = Constants.effectiveMiniPlayerOffset
            }
            updateMultiSelectNavBar()
            updateClearFooter()
            table.reloadData()
        }
    }

    private var groupBy: EpisodeGroupBy {
        get {
            guard UserDefaults.standard.object(forKey: Self.groupByKey) != nil else { return .releaseDate }
            return EpisodeGroupBy(rawValue: UserDefaults.standard.integer(forKey: Self.groupByKey)) ?? .releaseDate
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.groupByKey)
            reloadData()
        }
    }

    /// Episodes per group; 0 means no limit.
    private var groupLimit: Int {
        get { UserDefaults.standard.integer(forKey: Self.groupLimitKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.groupLimitKey)
            reloadData()
        }
    }

    /// Fork: episodes already in a session or Up Next gather in their own group at the top. On by default.
    private var groupAddedOnTop: Bool {
        get { UserDefaults.standard.object(forKey: Self.groupAddedOnTopKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.groupAddedOnTopKey)
            reloadData()
        }
    }

    /// Reverses the order the groups appear in (items inside each group keep their sort).
    private var reverseGroup: Bool {
        get { UserDefaults.standard.bool(forKey: Self.reverseGroupKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.reverseGroupKey)
            reloadData()
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = L10n.inboxTitle
        view.backgroundColor = AppTheme.viewBackgroundColor

        table.register(UINib(nibName: "EpisodeCell", bundle: nil), forCellReuseIdentifier: Self.episodeCellId)
        table.register(EmptyStateCell.self, forCellReuseIdentifier: EmptyStateCell.reuseIdentifier)
        table.dataSource = self
        table.delegate = self
        table.separatorStyle = .none
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 100
        table.sectionHeaderTopPadding = 0
        table.allowsMultipleSelectionDuringEditing = true
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)

        multiSelectFooter = MultiSelectFooterView(frame: .zero)
        multiSelectFooter.translatesAutoresizingMaskIntoConstraints = false
        multiSelectFooter.isHidden = true
        multiSelectFooter.delegate = self
        view.addSubview(multiSelectFooter)
        multiSelectFooterBottomConstraint = view.safeAreaLayoutGuide.bottomAnchor.constraint(equalTo: multiSelectFooter.bottomAnchor)

        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.topAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            multiSelectFooter.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8.0),
            multiSelectFooter.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8.0),
            multiSelectFooterBottomConstraint,
            multiSelectFooter.heightAnchor.constraint(equalToConstant: 64)
        ])

        // Opaque slab behind the nav chrome (Clear / Inbox / ⋯) so scrolled rows don't
        // show through it.
        // Same style as ThemeableTable's default so the slab is indistinguishable
        // from the list background.
        let chromeBackground = ThemeableView()
        chromeBackground.style = .primaryUi04
        chromeBackground.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(chromeBackground)
        NSLayoutConstraint.activate([
            chromeBackground.topAnchor.constraint(equalTo: view.topAnchor),
            chromeBackground.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            chromeBackground.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            chromeBackground.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor)
        ])

        // PCViewController manages the right slot — setting rightBarButtonItem directly
        // gets clobbered.
        let ellipsis = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), style: .plain, target: self, action: #selector(optionsTapped))
        ellipsisButton = ellipsis
        customRightBtn = ellipsis

        countsLabel.style = .primaryText02
        countsLabel.font = UIFont.font(ofSize: 14, weight: .medium, scalingWith: .footnote)

        setupSearchHeader()
        setupClearFooter()

        // Fork: long-press toggles seen/unseen (a local attention mark).
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(rowLongPressed(_:)))
        table.addGestureRecognizer(longPress)

        // Membership of the Inbox playlist IS the list, so playlistChanged is the primary signal.
        NotificationCenter.default.addObserver(self, selector: #selector(reloadData), name: Constants.Notifications.playlistChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reloadData), name: SessionStore.changed, object: nil)
        // Rows show whether they're in Up Next (and may group by it), so queue changes redraw the list too.
        NotificationCenter.default.addObserver(self, selector: #selector(reloadData), name: Constants.Notifications.upNextQueueChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reloadData), name: Constants.Notifications.upNextEpisodeAdded, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reloadData), name: Constants.Notifications.upNextEpisodeRemoved, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reloadData), name: Constants.Notifications.episodeDownloadStatusChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reloadData), name: Constants.Notifications.episodePlayStatusChanged, object: nil)
        // No load here: nothing is on screen yet, and `viewWillAppear` loads before it is.
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Always, as before: this is also what picks up everything that changed while the tab was
        // off screen (those notifications only marked the data stale).
        reloadNow()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // A change that arrived during the appearance transition, before the view had a window.
        if dataIsStale {
            reloadNow()
        }
    }

    /// Counts line + episode search, riding above the groups as the table's header.
    private func setupSearchHeader() {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: table.bounds.width, height: PCSearchBarController.defaultHeight + 30))
        container.autoresizingMask = [.flexibleWidth]

        countsLabel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(countsLabel)

        let search = PCSearchBarController()
        search.searchDebounce = 0.2
        search.placeholderText = L10n.search
        search.searchDelegate = self
        addChild(search)
        container.addSubview(search.view)
        search.didMove(toParent: self)
        search.view.translatesAutoresizingMaskIntoConstraints = false
        searchController = search

        NSLayoutConstraint.activate([
            countsLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            countsLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),

            search.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            search.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            search.view.heightAnchor.constraint(equalToConstant: PCSearchBarController.defaultHeight),
            search.view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        searchHeaderContainer = container
        table.tableHeaderView = container
    }

    /// Inbox zero needs no search box (or counts) — but a search that merely has
    /// no RESULTS must keep the bar, or there'd be no way to clear the term.
    private func updateSearchHeaderVisibility() {
        let hideHeader = allEpisodes.isEmpty && searchTerm.isEmpty
        table.tableHeaderView = hideHeader ? nil : searchHeaderContainer
    }

    /// The Clear button under the list — the inbox pill every other inbox surface
    /// uses, offered once the reader reaches the bottom of the stream.
    private func setupClearFooter() {
        let host = UIHostingController(rootView: AnyView(
            InboxClearPill(
                action: { [weak self] in self?.markAllSeen() },
                longPress: { [weak self] in self?.clearTapped() }
            )
            .environmentObject(Theme.shared)
        ))
        host.view.backgroundColor = .clear
        addChild(host)
        host.didMove(toParent: self)
        clearFooterHost = host
    }

    private func updateClearFooter() {
        guard let footerView = clearFooterHost?.view else { return }
        if allEpisodes.isEmpty || isMultiSelectEnabled {
            table.tableFooterView = nil
        } else {
            let height = footerView.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height
            footerView.frame = CGRect(x: 0, y: 0, width: table.bounds.width, height: max(height, 88))
            table.tableFooterView = footerView
        }
    }

    /// Asks for a reload. Seven notifications land here, often several in one burst (a sync, a
    /// bulk action); they collapse into ONE reload on the next run loop turn. While the list is
    /// off screen that reload does nothing but mark the data stale — hydrating up to 900 episodes
    /// for a table nobody is looking at was the cost — and `viewWillAppear` reloads.
    @objc private func reloadData() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.reloadData() }
            return
        }
        guard !reloadScheduled else { return }
        reloadScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reloadScheduled = false
            guard self.isViewLoaded, self.view.window != nil else {
                self.dataIsStale = true
                return
            }
            self.reloadNow()
        }
    }

    private func reloadNow() {
        dataIsStale = false
        // The Inbox tab IS the Inbox playlist. One indexed read, newest first — no
        // sweep over every unarchived episode of every subscribed podcast.
        allEpisodes = InboxManager.shared.unseenEpisodes()
        rebuildGroups()
        refreshMultiSelectEpisodes()
        updateCountsLabel()
        updateClearFooter()
        updateSearchHeaderVisibility()
        table.reloadData()
    }

    /// What the list shows: everything, or the matches of the search term. Cached, because it is
    /// asked for on every selection change (the Select All button) and a search makes it a full
    /// re-filter with a podcast lookup per episode.
    private var visibleEpisodes: [BaseEpisode] {
        if let cachedVisibleEpisodes { return cachedVisibleEpisodes }
        let visible = filteredEpisodes()
        cachedVisibleEpisodes = visible
        return visible
    }

    private func filteredEpisodes() -> [BaseEpisode] {
        guard !searchTerm.isEmpty else { return allEpisodes }
        let term = searchTerm.lowercased()
        return allEpisodes.filter { episode in
            if episode.displayableTitle().lowercased().contains(term) { return true }
            if let episode = episode as? Episode, episode.parentPodcast()?.title?.lowercased().contains(term) == true { return true }
            return false
        }
    }

    private func rebuildGroups() {
        var remaining = visibleEpisodes
        var addedGroup: Group?
        if groupAddedOnTop {
            let added = remaining.filter(isAdded)
            if !added.isEmpty {
                addedGroup = Group(title: L10n.inboxGroupAdded, episodes: added)
                remaining.removeAll(where: isAdded)
            }
        }
        groups = EpisodeGrouper.group(remaining, by: groupBy, limit: groupLimit, reversed: reverseGroup) { $0 }
            .map { Group(title: $0.title, episodes: $0.items) }
        if let addedGroup {
            // Without Group By the rest has no heading, and would read as part of the group above.
            if groups.count == 1, groups[0].title == nil {
                groups = [Group(title: L10n.inboxGroupNotAdded, episodes: groups[0].episodes)]
            }
            groups.insert(addedGroup, at: 0)
        }
        if groups.isEmpty {
            groups = [Group(title: nil, episodes: [])]
        }
    }

    private func updateCountsLabel() {
        let episodes = visibleEpisodes
        let totalDuration = episodes.reduce(0.0) { $0 + max(0, $1.duration - $1.playedUpTo) }
        let time = TimeFormatter.shared.multipleUnitFormattedShortTime(time: totalDuration)
        if episodes.isEmpty {
            countsLabel.text = nil
        } else if episodes.count == 1 {
            countsLabel.text = L10n.playlistDetailDescriptionOneEpisode(time)
        } else {
            countsLabel.text = L10n.playlistDetailDescription(episodes.count, time)
        }
    }

    private func episode(at indexPath: IndexPath) -> BaseEpisode? {
        groups[safe: indexPath.section]?.episodes[safe: indexPath.row]
    }

    @objc private func rowLongPressed(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began, !isMultiSelectEnabled,
              let indexPath = table.indexPathForRow(at: recognizer.location(in: table)),
              let episode = episode(at: indexPath) else { return }

        let optionsPicker = OptionsPicker(title: episode.displayableTitle().localizedUppercase)
        let unseen = InboxManager.shared.isUnseen(episodeUuid: episode.uuid)
        optionsPicker.addAction(action: OptionAction(label: unseen ? L10n.episodeMarkSeen : L10n.episodeMarkUnseen, icon: nil) { [weak self] in
            self?.toggleSeen(episodeUuid: episode.uuid)
        })
        for option in removalOptions(for: episode) {
            optionsPicker.addAction(action: option)
        }
        optionsPicker.present(from: self)
    }

    private func isInAnySession(_ episode: BaseEpisode) -> Bool {
        SessionMembership.shared.inAnySession.contains(episode.uuid)
    }

    /// Already in a session or Up Next.
    private func isAdded(_ episode: BaseEpisode) -> Bool {
        isInAnySession(episode) || PlaybackManager.shared.inUpNext(episode: episode)
    }

    /// The red remove choices for a row, as menu items: from every session, from Up Next, and
    /// from both when it's in both. The episode always stays in the Inbox.
    private func removalOptions(for episode: BaseEpisode) -> [OptionAction] {
        let inSession = isInAnySession(episode)
        let inUpNext = PlaybackManager.shared.inUpNext(episode: episode)
        var options: [OptionAction] = []
        func add(_ label: String, sessions: Bool, upNext: Bool) {
            let option = OptionAction(label: label, icon: nil) { [weak self] in
                self?.remove(episode, fromSessions: sessions, fromUpNext: upNext)
            }
            option.destructive = true
            options.append(option)
        }
        if inSession { add(L10n.sessionRemoveFromAll, sessions: true, upNext: false) }
        if inUpNext { add(L10n.removeFromUpNext, sessions: false, upNext: true) }
        if inSession, inUpNext { add(L10n.sessionRemoveFromBoth, sessions: true, upNext: true) }
        return options
    }

    /// The red swipe: removes straight away when the episode is only in sessions or only in Up
    /// Next; when it's in both, asks which.
    private func removeFromSwipe(_ episode: BaseEpisode) {
        let options = removalOptions(for: episode)
        if options.count == 1 {
            options[0].action()
            return
        }
        guard !options.isEmpty else { return }
        let picker = OptionsPicker(title: episode.displayableTitle().localizedUppercase)
        options.forEach { picker.addAction(action: $0) }
        picker.present(from: self)
    }

    /// Takes the episode out of every session and/or Up Next; it stays in the Inbox.
    private func remove(_ episode: BaseEpisode, fromSessions: Bool, fromUpNext: Bool) {
        if fromSessions {
            SessionManager.shared.removeFromAllSessions(episodeUuids: [episode.uuid])
        }
        if fromUpNext, let fresh = DataManager.shared.findBaseEpisode(uuid: episode.uuid) {
            // Fork: Remove from Up Next — a session's playing episode keeps playing from the session.
            PlaybackManager.shared.removeFromUpNext(episode: fresh, userInitiated: true)
        }
        reloadData()
    }

    /// Seen/unseen toggle behind the row long-press. Resolves the state at invocation time so
    /// a stale sheet label can never invert the intent.
    private func toggleSeen(episodeUuid: String) {
        if InboxManager.shared.isUnseen(episodeUuid: episodeUuid) {
            InboxManager.shared.markSeen(episodeUuids: [episodeUuid])
        } else {
            InboxManager.shared.markUnseen(episodeUuids: [episodeUuid])
        }
    }

    // MARK: - Nav actions

    /// The primary Inbox action: mark every episode seen. Tapping the pill always does this — the
    /// options (incl. Archive All) live behind a long press, so the common case is a single tap.
    private func markAllSeen() {
        InboxManager.shared.markSeen(episodeUuids: allEpisodes.map(\.uuid))
    }

    private func clearTapped() {
        let optionsPicker = OptionsPicker(title: L10n.inboxMarkAllSeen.localizedUppercase)

        // Mark All as Seen: the soft clear — one DELETE and one notification, however many
        // episodes. Nothing else about them moves.
        optionsPicker.addAction(action: OptionAction(label: L10n.inboxMarkAllSeen, icon: "eye.slash") { [weak self] in
            guard let self else { return }
            InboxManager.shared.markSeen(episodeUuids: self.allEpisodes.map(\.uuid))
        })

        // Archive: archives every inbox episode (which also clears them).
        // Recoverable, so it reads as a normal action — not destructive red.
        optionsPicker.addAction(action: OptionAction(label: L10n.inboxClearArchiveAll, icon: "list_archive") { [weak self] in
            self?.archiveAllInboxEpisodes()
        })

        optionsPicker.present(from: self)
    }

    /// The ⋯ menu — same options as the playlist page's, minus what a self-clearing
    /// stream has no use for (sort orders, playlist settings).
    @objc private func optionsTapped() {
        let optionsPicker = OptionsPicker(title: nil)

        optionsPicker.addAction(action: OptionAction(label: L10n.chromecast, icon: "nav_cast_off") { [weak self] in
            self?.castButtonTapped()
        })

        let multiSelectAction = OptionAction(label: L10n.selectEpisodes, icon: "option-multiselect") { [weak self] in
            self?.isMultiSelectEnabled = true
        }
        optionsPicker.addAction(action: multiSelectAction)

        let groupAction = OptionAction(label: L10n.inboxGroupBy, secondaryLabel: groupBy.title, icon: "option-group") {}
        groupAction.submenu = { [weak self] in
            guard let self else { return nil }
            let picker = OptionsPicker(title: L10n.inboxGroupBy.localizedUppercase)
            for option in EpisodeGroupBy.menuOrder {
                picker.addAction(action: OptionAction(label: option.title, selected: self.groupBy == option) {
                    self.groupBy = option
                })
            }
            picker.addSectionTitle("")
            picker.addAction(action: OptionAction(label: L10n.groupReverseOrder, selected: self.reverseGroup) {
                self.reverseGroup.toggle()
            })
            return picker
        }
        optionsPicker.addAction(action: groupAction)

        let addedOnTopAction = OptionAction(label: L10n.inboxGroupAddedOnTop, selected: groupAddedOnTop) { [weak self] in
            self?.groupAddedOnTop.toggle()
        }
        optionsPicker.addAction(action: addedOnTopAction)

        let limitAction = OptionAction(label: L10n.episodeGroupLimit, secondaryLabel: groupLimit > 0 ? "\(groupLimit)" : L10n.off, icon: "option-group") {}
        limitAction.submenu = { [weak self] in
            guard let self else { return nil }
            let picker = OptionsPicker(title: L10n.episodeGroupLimit.localizedUppercase)
            picker.addAction(action: OptionAction(label: L10n.off, selected: self.groupLimit == 0) {
                self.groupLimit = 0
            })
            for limit in EpisodeGrouper.limitOptions {
                picker.addAction(action: OptionAction(label: "\(limit)", selected: self.groupLimit == limit) {
                    self.groupLimit = limit
                })
            }
            return picker
        }
        optionsPicker.addAction(action: limitAction)

        let downloadAllAction = OptionAction(label: L10n.downloadAll, icon: "filter_downloaded") {}
        downloadAllAction.submenu = { [weak self] in self?.makeDownloadAllPicker() }
        optionsPicker.addAction(action: downloadAllAction)

        if visibleEpisodes.contains(where: { ($0 as? Episode)?.archived == false }) {
            optionsPicker.addAction(action: OptionAction(label: L10n.podcastArchiveAll, icon: "podcast-archiveall") { [weak self] in
                self?.archiveAllInboxEpisodes()
            })
        }

        optionsPicker.present(from: self)
    }

    private func archiveAllInboxEpisodes() {
        let episodes = allEpisodes.compactMap { $0 as? Episode }.filter { !$0.archived }
        DispatchQueue.global().async {
            // Archived episodes never match an inbox, so no dismissal bookkeeping needed.
            EpisodeManager.bulkArchive(episodes: episodes, updateSyncFlag: true)
        }
    }

    // MARK: - Download all

    private func makeDownloadAllPicker() -> OptionsPicker? {
        let downloadableCount = downloadableCount(episodes: visibleEpisodes)
        let downloadLimitExceeded = downloadableCount > Constants.Limits.maxBulkDownloads
        let actualDownloadCount = downloadLimitExceeded ? Constants.Limits.maxBulkDownloads : downloadableCount
        if actualDownloadCount == 0 { return nil }
        let downloadText = L10n.downloadCountPrompt(actualDownloadCount)
        let downloadAction = OptionAction(label: downloadText, icon: nil) { [weak self] in
            self?.downloadAll()
        }

        let confirmPicker = OptionsPicker(title: nil)
        var warningMessage = downloadLimitExceeded ? L10n.bulkDownloadMax : ""

        if NetworkUtils.shared.isConnectedToUnexpensiveConnection() {
            confirmPicker.addDescriptiveActions(title: L10n.downloadAll, message: warningMessage, icon: "filter_downloaded", actions: [downloadAction])
        } else {
            downloadAction.destructive = true

            let queueAction = OptionAction(label: L10n.queueForLater, icon: nil) { [weak self] in
                self?.queueAllForLater()
            }

            if !Settings.mobileDataAllowed() {
                warningMessage = L10n.downloadDataWarningWithSettingsLink("pktc://settings/storage-and-data") + "\n" + warningMessage
            }

            confirmPicker.addAttributedDescriptiveActions(title: L10n.notOnWifi, message: warningMessage, icon: "option-alert", actions: [downloadAction, queueAction])
        }
        return confirmPicker
    }

    private func downloadableCount(episodes: [BaseEpisode]) -> Int {
        episodes.filter { !$0.downloaded(pathFinder: DownloadManager.shared) && !$0.downloading() && !$0.queued() }.count
    }

    private func downloadAll() {
        bulkFetch(queueForLater: false)
    }

    private func queueAllForLater() {
        bulkFetch(queueForLater: true)
    }

    private func bulkFetch(queueForLater: Bool) {
        let episodes = visibleEpisodes
        DispatchQueue.global().async {
            var queuedEpisodes = 0
            for episode in episodes {
                if episode.downloading() || episode.downloaded(pathFinder: DownloadManager.shared) || episode.queued() {
                    continue
                }

                if queueForLater {
                    DownloadManager.shared.queueForLaterDownload(episodeUuid: episode.uuid, fireNotification: true, autoDownloadStatus: .notSpecified)
                } else {
                    DownloadManager.shared.addToQueue(episodeUuid: episode.uuid, fireNotification: true, autoDownloadStatus: .notSpecified)
                }

                queuedEpisodes += 1
                if queuedEpisodes == Constants.Limits.maxBulkDownloads {
                    return
                }
            }
        }
    }

    // MARK: - Table

    func numberOfSections(in tableView: UITableView) -> Int {
        groups.count
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        let group = groups[section]
        if groups.count == 1, group.episodes.isEmpty { return 1 } // empty state
        return group.episodes.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let episode = episode(at: indexPath) else {
            let emptyCell = tableView.dequeueReusableCell(withIdentifier: EmptyStateCell.reuseIdentifier, for: indexPath) as! EmptyStateCell
            emptyCell.configure(title: searchTerm.isEmpty ? L10n.inboxEmptyTitle : L10n.discoverNoEpisodesFound,
                                message: searchTerm.isEmpty ? L10n.inboxEmptyMessage : L10n.discoverNoPodcastsFoundMsg,
                                icon: { Image(systemName: "tray") },
                                fillsHeight: true)
            return emptyCell
        }

        let cell = tableView.dequeueReusableCell(withIdentifier: Self.episodeCellId, for: indexPath) as! EpisodeCell
        cell.populateFrom(episode: episode, tintColor: nil)
        // The Inbox has no session of its own, so an in-session episode resolves as "other
        // session". The Up Next indicator is set automatically by populateFrom.
        cell.setSessionIndicator(SessionIndicatorState.resolve(episode.uuid, thisSession: []))
        // Every row here is in the Inbox by construction, so every row carries the unread dot.
        cell.setUnseenIndicator(visible: true)
        // Already in a session or Up Next: the info line says where.
        cell.placement = (isInAnySession(episode), PlaybackManager.shared.inUpNext(episode: episode))
        cell.shouldShowSelect = isMultiSelectEnabled
        if isMultiSelectEnabled {
            cell.showTick = selectedEpisodesContains(uuid: episode.uuid)
        }
        // The long-press seen/unseen toggle is invisible to VoiceOver, so expose it as a custom
        // action too. Every row here is unseen by construction — the list IS the Inbox playlist,
        // and a per-row membership query is exactly what InboxManager forbids — so the action
        // reads Mark as Seen and does exactly that (idempotent if the row drifted seen before
        // the reload landed). Mark as Unseen never applies: a seen episode is never in this list.
        cell.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: L10n.episodeMarkSeen) { _ in
                InboxManager.shared.markSeen(episodeUuids: [episode.uuid])
                return true
            }
        ]
        return cell
    }

    /// Group headers, same type treatment as the podcast page's Group By headings.
    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard let title = groups[safe: section]?.title else { return nil }
        let container = UIView()
        container.backgroundColor = AppTheme.colorForStyle(.primaryUi02)
        let label = UILabel()
        label.text = title
        label.font = UIFont.font(ofSize: 22, weight: .medium, scalingWith: .title2)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = AppTheme.colorForStyle(.primaryText01)
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8)
        ])
        return container
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        groups[safe: section]?.title != nil ? 52 : .leastNormalMagnitude
    }

    func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        episode(at: indexPath) != nil
    }

    func tableView(_ tableView: UITableView, willSelectRowAt indexPath: IndexPath) -> IndexPath? {
        guard episode(at: indexPath) != nil else { return nil }
        guard tableView.isEditing, !multiSelectGestureInProgress else { return indexPath }
        if let episode = episode(at: indexPath), selectedEpisodesContains(uuid: episode.uuid) {
            tableView.delegate?.tableView?(tableView, didDeselectRowAt: indexPath)
            return nil
        }
        return indexPath
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let episode = episode(at: indexPath) else { return }

        if isMultiSelectEnabled {
            if !multiSelectGestureInProgress {
                // If the episode is already selected move it to the end of the array.
                selectedEpisodesRemove(uuid: episode.uuid)
            }
            if !multiSelectGestureInProgress || !selectedEpisodesContains(uuid: episode.uuid) {
                selectedUuids.insert(episode.uuid)
                selectedEpisodes.append(episode)
                if let cell = tableView.cellForRow(at: indexPath) as? EpisodeCell {
                    cell.showTick = true
                }
            }
            return
        }

        tableView.deselectRow(at: indexPath, animated: true)
        // Pure triage: a tap never starts playback — it opens the episode card.
        if let episode = episode as? Episode, let parentPodcast = episode.parentPodcast() {
            let episodeController = EpisodeDetailViewController(episode: episode, podcast: parentPodcast, source: .upNext)
            episodeController.modalPresentationStyle = .formSheet
            present(episodeController, animated: true)
        }
    }

    func tableView(_ tableView: UITableView, didDeselectRowAt indexPath: IndexPath) {
        guard isMultiSelectEnabled, let episode = episode(at: indexPath) else { return }
        selectedEpisodesRemove(uuid: episode.uuid)
        if let cell = tableView.cellForRow(at: indexPath) as? EpisodeCell {
            cell.showTick = false
        }
    }

    func tableView(_ tableView: UITableView, shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath) -> Bool {
        guard episode(at: indexPath) != nil else { return false }
        return Settings.multiSelectGestureEnabled()
    }

    func tableView(_ tableView: UITableView, didBeginMultipleSelectionInteractionAt indexPath: IndexPath) {
        guard episode(at: indexPath) != nil else { return }
        isMultiSelectEnabled = true
        multiSelectGestureInProgress = true
    }

    func tableViewDidEndMultipleSelectionInteraction(_ tableView: UITableView) {
        multiSelectGestureInProgress = false
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        guard episode(at: indexPath) == nil else { return UITableView.automaticDimension }
        // The empty state fills the visible area so its content centers vertically.
        let visible = tableView.bounds.height
            - tableView.adjustedContentInset.top
            - tableView.adjustedContentInset.bottom
            - (tableView.tableHeaderView?.frame.height ?? 0)
        return max(320, visible)
    }

    // MARK: - Swipes

    func tableView(_ tableView: UITableView, leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !isMultiSelectEnabled, let episode = episode(at: indexPath) else { return nil }

        return TriageSwipes.leftActions(for: episode, inLocalSession: false, presenting: self, source: "inbox", addToSession: { [weak self] in
            guard let self, let episode = episode as? Episode else { return }
            SessionManager.shared.addToSessions(episodeUuids: [episode.uuid], preferred: nil, presenting: self) { landed in
                guard !landed.isEmpty else { return }
                // It stays in the Inbox (now with the session badge) until marked seen.
                let names = landed.compactMap { SessionManager.shared.store(for: $0)?.playlistName }
                Toast.show(L10n.inboxShelvedToast(names.joined(separator: ", ")))
            }
        }).configuration()
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !isMultiSelectEnabled, let episode = episode(at: indexPath) else { return nil }

        // Remove (red) leads when the episode is in a session or Up Next: from all sessions,
        // from Up Next, or — when it's in both — a choice.
        let inSession = isInAnySession(episode)
        let inUpNext = PlaybackManager.shared.inUpNext(episode: episode)
        let upNextOnly = inUpNext && !inSession
        return TriageSwipes.rightActions(
            for: episode,
            inLocalSession: inSession || inUpNext,
            removeLabel: upNextOnly ? L10n.removeFromUpNext : (inUpNext ? L10n.remove : L10n.sessionRemoveFromAll),
            removeImage: upNextOnly ? UIImage(named: "episode-removenext") : nil,
            removeFromSession: { [weak self] in self?.removeFromSwipe(episode) },
            reload: { [weak self] in self?.reloadData() }
        ).configuration(fullSwipe: false) // a long swipe here never fires Remove
    }
}

// MARK: - Multi-select

extension InboxViewController: MultiSelectActionDelegate {
    func multiSelectPresentingViewController() -> UIViewController {
        self
    }

    func multiSelectedBaseEpisodes() -> [BaseEpisode] {
        selectedEpisodes
    }

    func multiSelectedPlayListEpisodes() -> [PlaylistEpisode]? {
        nil
    }

    func multiSelectActionBegan(status: String) {
        multiSelectActionInProgress = true
        multiSelectFooter.setStatus(status: status)
    }

    func multiSelectActionCompleted() {
        view.layoutIfNeeded()
        UIView.animate(withDuration: Constants.Animation.defaultAnimationTime, animations: {
            self.multiSelectFooterBottomConstraint.constant = 0
            self.view.layoutIfNeeded()
        }, completion: { _ in
            self.multiSelectActionInProgress = false
            self.isMultiSelectEnabled = false
        })
    }

    var multiSelectViewSource: AnalyticsSource {
        .unknown
    }

    func selectedEpisodesContains(uuid: String) -> Bool {
        selectedUuids.contains(uuid)
    }

    func selectedEpisodesRemove(uuid: String) {
        // The common call is for a row that isn't selected (every select removes first, so a
        // re-selected row moves to the end): answer that from the set, without scanning the array.
        guard selectedUuids.remove(uuid) != nil else { return }
        if let index = selectedEpisodes.firstIndex(where: { $0.uuid == uuid }) {
            selectedEpisodes.remove(at: index)
        }
    }

    private func updateMultiSelectNavBar() {
        if isMultiSelectEnabled {
            let cancel = UIBarButtonItem(title: L10n.cancel, style: .plain, target: self, action: #selector(cancelTapped))
            cancel.accessibilityLabel = L10n.accessibilityCancelMultiselect
            customRightBtn = cancel

            let selectAll = UIBarButtonItem(title: L10n.selectAll, style: .plain, target: self, action: #selector(selectAllTapped))
            multiSelectAllBarButton = selectAll
            navigationItem.setLeftBarButton(selectAll, animated: true)
            updateSelectAllBtn()
        } else {
            multiSelectAllBarButton = nil
            customRightBtn = ellipsisButton
            navigationItem.setLeftBarButton(nil, animated: false)
        }
    }

    func updateSelectAllBtn() {
        guard isMultiSelectEnabled, let multiSelectAllBarButton else { return }
        multiSelectAllBarButton.title = MultiSelectHelper.shouldSelectAll(onCount: selectedEpisodes.count, totalCount: visibleEpisodes.count) ? L10n.selectAll : L10n.deselectAll
    }

    @objc private func selectAllTapped() {
        if MultiSelectHelper.shouldSelectAll(onCount: selectedEpisodes.count, totalCount: visibleEpisodes.count) {
            table.selectAll()
        } else {
            table.deselectAll()
        }
        updateSelectAllBtn()
    }

    @objc private func cancelTapped() {
        isMultiSelectEnabled = false
    }

    /// Drops selections that fell out of the inbox behind our back.
    private func refreshMultiSelectEpisodes() {
        guard isMultiSelectEnabled, !multiSelectActionInProgress else { return }
        let currentUuids = Set(allEpisodes.map(\.uuid))
        selectedEpisodes = selectedEpisodes.filter { currentUuids.contains($0.uuid) }
    }
}

// MARK: - Search

extension InboxViewController: PCSearchBarDelegate {
    func searchDidBegin() {}

    func searchDidEnd() {
        searchTerm = ""
        reloadData()
    }

    func searchWasCleared() {
        searchTerm = ""
        reloadData()
    }

    func searchTermChanged(_ searchTerm: String) {}

    func performSearch(searchTerm: String, triggeredByTimer: Bool, completion: @escaping (() -> Void)) {
        self.searchTerm = searchTerm
        reloadData()
        completion()
    }
}

/// The global Inbox's Clear pill — outlined, theme-reactive, in the shared inbox
/// pill shape.
private struct InboxClearPill: View {
    @EnvironmentObject var theme: Theme
    let action: () -> Void
    let longPress: () -> Void

    var body: some View {
        InboxPillButton(
            icon: Image(systemName: "eye.slash"),
            title: L10n.inboxMarkAllSeen,
            color: theme.primaryUi01,
            background: theme.primaryInteractive01,
            stroke: nil,
            action: action,
            // The long press below is invisible to VoiceOver; expose the same options sheet as
            // a named action. Archive All is what distinguishes it from a plain tap.
            accessibilityActionName: L10n.inboxClearArchiveAll,
            accessibilityAction: longPress
        )
        .padding(16)
        // Long-press surfaces the fuller set (Mark All as Seen / Archive All).
        .onLongPressGesture { longPress() }
    }
}
