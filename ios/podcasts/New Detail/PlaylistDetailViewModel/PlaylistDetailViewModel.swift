import Foundation
import Combine
import PocketCastsDataModel
import PocketCastsUtils
import DifferenceKit
import UIKit

class PlaylistDetailViewModel: ObservableObject {
    let playlistMetadataLoader = PlaylistMetadataLoader.shared

    typealias DataSourceValue = [ArraySection<Section, ListItem>]

    enum Section: String, ContentEquatable, ContentIdentifiable {
        case header
        case archive
        case episodes
        /// Fork: the session page's Episodes tab — the feeder's full domain, browsed
        /// without triage semantics.
        case browse

        func isContentEqual(to source: Section) -> Bool {
            self == source
        }
    }

    /// Fork: which tab of a session page is shown — Session (the hand-ordered plays-next
    /// list) or Episodes (the feeder's full domain). There is no Inbox tab: unseen episodes
    /// are not partitioned off, they carry the unread dot in the Episodes list.
    enum TriageTab {
        case lineup
        case browse
    }

    /// Pages open on Episodes; only explicit navigation (`pendingInitialTab`) opens the Session tab.
    /// A manual playlist's session has no Episodes to browse (no feeder), so it is always its list.
    var selectedTriageTab: TriageTab {
        get { isManualSession ? .lineup : chosenTriageTab }
        set { chosenTriageTab = newValue }
    }

    @Published private var chosenTriageTab: TriageTab = .browse
    @Published private(set) var triageLineupCount = 0
    private(set) var triageLineupDuration: TimeInterval = 0
    private(set) var triageBrowseCount = 0
    private(set) var triageBrowseDuration: TimeInterval = 0

    /// The preset scope for this page's Episodes/Browse view. The Session lineup is a hand-made
    /// list that presets never narrow (matching the podcast page's Session tab), so the funnel only
    /// ever shows on, and edits, the Episodes/Browse views. A page with a session behind it (a
    /// session store or a smart playlist lens) browses in the session-Episodes scope, which offers
    /// contextual presets and opens on "Not in Session"; a plain playlist uses the Episodes scope.
    var browsePresetScope: FilterScope { usesTriageTabs ? .sessionEpisodes : .episodes }

    /// The scope of the filter control on screen: the Session tab has its own (presets narrow what
    /// the lineup shows, never what plays), the Episodes/Browse views theirs.
    var filterScope: FilterScope {
        usesTriageTabs && selectedTriageTab == .lineup ? .session : browsePresetScope
    }

    /// The preset narrowing the Episodes/Browse list, whichever tab is showing.
    var browsePreset: FilterPreset { FilterPresets.active(browsePresetScope, singlePodcast: presetListIsSinglePodcast) }

    /// The preset the page's own fetch applies. A session store's fetch IS the lineup — narrowed for
    /// display in `makeSections` — and the Episodes tab is built from the feeder's domain instead.
    var fetchPreset: FilterPreset? { session == nil ? browsePreset : nil }

    /// Whether the Session tab's preset hides part of the lineup (drag then stands down: the rows
    /// are a subset).
    var lineupPresetNarrowing: Bool {
        usesTriageTabs && FilterPresets.isNarrowing(.session, singlePodcast: presetListIsSinglePodcast)
    }

    /// Which of the page's shapes is live right now — what derived fetch content must match.
    private var currentPage: PlaylistDetailFetchContext.Page {
        if let session { return .sessionStore(sessionUuid: session.uuid, feeder: session.feeder) }
        if isLensPage { return .lens(storeUuid: lensSession?.storePlaylistUuid) }
        return .plain
    }

    /// The page state a fetch derives its lists from (see `PlaylistDetailFetchOperation.derive`).
    private func makeFetchContext() -> PlaylistDetailFetchContext {
        let singlePodcast = presetListIsSinglePodcast
        let lineupSession = self.lineupSession
        return PlaylistDetailFetchContext(
            page: currentPage,
            session: lineupSession,
            pageUuid: playlist.uuid,
            browsePreset: browsePreset,
            lineupPreset: lineupPresetNarrowing ? FilterPresets.active(.session, singlePodcast: singlePodcast) : nil,
            thisSessionStoreUuid: thisSessionStoreUuid,
            singlePodcast: singlePodcast,
            lineupGroupBy: lineupSession.map { LineupSort.grouping(of: $0) } ?? .none,
            groupBy: groupBy,
            groupLimit: groupLimit,
            reverseGroup: reverseGroup,
            tintColor: AppTheme.appTintColor
        )
    }

    /// The session this page belongs to, as a store uuid — what a contextual preset resolves against.
    var thisSessionStoreUuid: String? { (session ?? lensSession)?.storePlaylistUuid }

    /// Fork: the active Filter Preset for the current tab.
    var activePreset: FilterPreset { FilterPresets.active(filterScope, singlePodcast: presetListIsSinglePodcast) }

    /// A podcast's session browses that one podcast, so podcast/folder-limited presets don't apply.
    var presetListIsSinglePodcast: Bool {
        if case .podcast = session?.feeder { return true }
        return false
    }

    /// True when the current tab's preset genuinely narrows — drives the control's accent.
    var isPresetNarrowing: Bool { FilterPresets.isNarrowing(filterScope, singlePodcast: presetListIsSinglePodcast) }

    /// The full fetched list, regardless of the selected tab - the header artwork
    /// always reflects the whole playlist.
    private(set) var allOverlayEpisodes: [ListEpisode] = []

    /// Fork: THIS page's own session store members (empty on pages with no session). The in-session
    /// badge is full-brightness for these and half-brightness for episodes in *other* sessions.
    private(set) var thisSessionMemberUuids: Set<String> = []

    /// The badge state for an episode on this page: in-this-session / in-another-session / none.
    func sessionIndicatorState(for episodeUuid: String) -> SessionIndicatorState {
        SessionIndicatorState.resolve(episodeUuid, thisSession: thisSessionMemberUuids)
    }
    /// Inbox membership — the unread dot. Fetched ONCE per section build; the cell reads the Set.
    private(set) var unseenUuidsForDisplay: Set<String> = []

    /// The last fetch's episodes — lets tab switches rebuild sections instantly
    /// instead of waiting for the async fetch (which still follows for freshness).
    private var lastFetchedEpisodes: [ListEpisode] = []

    /// The last fetch in full: both tabs' lists, the unseen set and the grouped rows, all built off
    /// the main thread. `makeSections` assembles from it; a tab switch re-assembles without refetching.
    private var lastFetch: PlaylistDetailFetchResult?

    func selectTriageTab(_ tab: TriageTab) {
        guard selectedTriageTab != tab else { return }
        selectedTriageTab = tab

        // Instant: the new tab renders from data already in hand, so the table never
        // sits on the previous tab's rows.
        let changeSetTuple = buildChangeSet(source: episodes, newData: lastFetch?.episodes ?? lastFetchedEpisodes, fetched: lastFetch)
        onChange(changeSetTuple.1, false, changeSetTuple.0)

        // Freshness pass (engine sets, counts) in the background.
        reloadEpisodeList(animated: false)
    }

    enum ButtonTag {
        case smartRules
        case addEpisodes
        case playAll
        case queueSession
        case playlistFolder
        case playlistSettings
    }

    /// Fork: "Queue Session" — an outline button beside "Play Session" that floats this session to the
    /// TOP of the session list on the Queue page (without playing). Needs a real session behind the
    /// page: an existing one, or a lens or manual playlist that can become one.
    var showsQueueSession: Bool {
        session != nil || isLensPage || isManualPlaylist
    }

    let onButtonTapped: (ButtonTag) -> Void
    let dataManager: DataManager
    let episodesDataManager: EpisodesDataManager

    /// All visible episodes in display order.
    var episodes: [ListEpisode] {
        dataSource
            .filter { $0.model == .episodes }
            .flatMap { $0.elements.compactMap { $0 as? ListEpisode } }
    }

    /// Fork: the positioned episodes (the "Lineup").
    var lineupEpisodes: [ListEpisode] {
        dataSource.first(where: { $0.model == .episodes })?.elements.compactMap { $0 as? ListEpisode } ?? []
    }

    /// Fork: the session coordinating this playlist as its store, when there is one.
    var session: Session? {
        SessionStore.shared.session(forStore: playlist.uuid)
    }

    /// Fork: kept as the UI's switch for the triage experience — now meaning "this
    /// playlist is a session's store".
    var usesCustomOrderOverlay: Bool {
        session != nil
    }

    var sessionAutoAdd: Bool {
        session?.autoAdd ?? false
    }

    /// Fork: smart playlist (lens) pages carry the same triage tabs — the lens itself
    /// is the feeder; its session's store lives elsewhere and may not exist yet.
    /// A smart playlist that opted out of being a session playlist is NOT a lens page — it
    /// renders as a plain smart playlist: no triage tabs, no Play Session, no session rows in
    /// the ⋯ menu, and nothing here lazily creates a session for it.
    var isLensPage: Bool { !isManualPlaylist && !Settings.playlistOptedOutOfSession(uuid: playlist.uuid) }

    /// Nil once the playlist opts out of being a session playlist, even if a session still
    /// exists from before — the page must show no trace of it. The session itself is untouched.
    var lensSession: Session? {
        guard isLensPage else { return nil }
        return SessionStore.shared.session(forSmartPlaylistFeeder: playlist.uuid)
    }

    /// The feeder used to compute lens-page offers before a session exists.
    var lensFeederSession: Session {
        lensSession ?? Session(uuid: "lens-inbox-preview", storePlaylistUuid: nil, feeder: .smartPlaylist(uuid: playlist.uuid))
    }

    /// Fork: pages showing the Inbox | Session | Episodes strip.
    var usesTriageTabs: Bool { session != nil || isLensPage }

    /// Fork: a manual playlist's session — the playlist IS the lineup, with no feeder to browse.
    /// It behaves as the Session tab throughout, but shows no tab strip.
    var isManualSession: Bool { session?.feeder == SessionFeeder.none }

    /// Whether the Episodes | Session strip is on screen.
    var showsTriageTabStrip: Bool { usesTriageTabs && !isManualSession }

    /// Fork: the header's play button normally plays the SESSION lineup. A smart playlist that
    /// opted out of being a session playlist has no session to play, so it reads (and behaves
    /// as) stock Play All. Manual playlists are unaffected.
    var playAllButtonTitle: String {
        (!isManualPlaylist && !isLensPage) ? L10n.playAll : L10n.playlistPlayAsSession
    }

    /// Every episode that belongs to any session's store — the "in a session" badge set. Memoized
    /// (see `SessionMembership`) so it isn't re-queried on every reload.
    var inAnySessionUuids: Set<String> { SessionMembership.shared.inAnySession }

    /// The episode backing a table row, resilient to placeholder rows (empty states)
    /// sharing a section with episodes.
    func listEpisode(at indexPath: IndexPath) -> ListEpisode? {
        dataSource[safe: indexPath.section]?.elements[safe: indexPath.row] as? ListEpisode
    }

    func section(at index: Int) -> Section? {
        dataSource[safe: index]?.model
    }

    /// Fork: synchronously moves an element within the episodes section, keeping the
    /// table's data source consistent during an inline drag reorder. Persistence
    /// happens separately after the drop.
    func moveLineupElement(from sourceRow: Int, to destinationRow: Int) {
        guard let index = dataSource.firstIndex(where: { $0.model == .episodes }) else { return }
        var elements = dataSource[index].elements
        guard let element = elements[safe: sourceRow] else { return }
        elements.remove(at: sourceRow)
        elements.insert(element, at: min(destinationRow, elements.count))
        dataSource[index] = ArraySection(model: .episodes, elements: elements)
    }

    /// Fork: persists the lineup exactly as currently displayed (after a cross-section
    /// drag), then reloads so sections rebuild (e.g. an emptied inbox disappears).
    func commitLineupOrder() {
        var order = lineupEpisodes.map { $0.episode.uuid }
        if let session = session ?? lensSession {
            // A hand placement: the lineup is Manual from here (before the write, so it isn't re-sorted).
            LineupSort.switchToManual(session)
            // A filtered Session tab shows a subset: keep what the filter hid where it was.
            if lineupPresetNarrowing {
                order = LineupReorder.mergingVisibleOrder(order, into: LineupReorder.storedOrder(of: session))
            }
            // Store pages write their own session; lens pages write the fed one.
            SessionManager.shared.setLineupOrder(episodeUuids: order, session: session)
        } else {
            dataManager.setCustomOrder(episodeUuids: order, for: playlist)
        }
        reloadEpisodeList()
    }

    /// Fork: re-arrange the lineup ONCE into `order` and save it as the new canonical order.
    ///
    /// Not a sort: nothing is remembered beyond the positions themselves, so the list is
    /// hand-ordered again the moment this returns. The playing episode keeps position 0 — a
    /// lineup's head is what's playing, and re-arranging the rest never displaces it.
    func reorderLineup(_ order: EpisodeOrder) {
        // A session's lineup keeps a sticky sort instead (see `LineupSort`).
        if let session = lineupSession {
            setLineupSort(order, for: session)
            return
        }
        guard let index = dataSource.firstIndex(where: { $0.model == .episodes }) else { return }

        let episodes = dataSource[index].elements.compactMap { $0 as? ListEpisode }
        guard episodes.count > 1 else { return }

        var sorted = order.sorted(episodes) { $0.episode }
        if let pinned = LineupReorder.pinnedEpisodeUuid(forPlaylistUuid: pinnedLineupPlaylistUuid),
           let current = sorted.firstIndex(where: { $0.episode.uuid == pinned }) {
            sorted.insert(sorted.remove(at: current), at: 0)
        }

        dataSource[index] = ArraySection(model: .episodes, elements: sorted)
        commitLineupOrder()
    }

    /// The session whose lineup this page shows — its own, or a lens page's fed one.
    var lineupSession: Session? { session ?? lensSession }

    /// The session lineup's Sort By (nil = Manual).
    var lineupSort: EpisodeOrder? { lineupSession.flatMap(LineupSort.order(of:)) }

    func setLineupSort(_ order: EpisodeOrder?, for session: Session) {
        LineupSort.set(order, for: session)
        reloadEpisodeList(animated: false)
    }

    /// The playlist whose lineup this page shows — a lens page renders its fed session's store,
    /// not the smart playlist itself, so the "what's playing" pin has to be checked against that.
    private var pinnedLineupPlaylistUuid: String {
        (session ?? lensSession)?.storePlaylistUuid ?? playlist.uuid
    }

    var isManualPlaylist: Bool {
        playlist.manual
    }

    // Fork: Group By — a per-playlist display preference for the Episodes tab. It is no longer
    // session-backed: the Session tab renders its lineup in play order and never groups, so the
    // Session model dropped groupBy/groupLimit entirely.
    /// This page's Group By settings (shared with the Queue screen's view of the same session).
    var grouping: EpisodeListGrouping { EpisodeListGrouping(pageUuid: playlist.uuid) }

    var groupBy: EpisodeGroupBy {
        get { grouping.groupBy }
        set {
            grouping.groupBy = newValue
            reloadEpisodeList(animated: false)
        }
    }

    /// Episodes per group; 0 means no limit.
    var groupLimit: Int {
        get { grouping.limit }
        set {
            grouping.limit = newValue
            reloadEpisodeList(animated: false)
        }
    }

    /// Reverses the order the groups appear in (items inside each group keep their sort).
    var reverseGroup: Bool {
        get { grouping.reversed }
        set {
            grouping.reversed = newValue
            reloadEpisodeList(animated: false)
        }
    }

    /// Whether the Session lineup is grouped — grouped rows can't be dragged (a drag makes it Manual,
    /// so it goes through "Reorder Episodes" instead).
    var lineupIsGrouped: Bool {
        lineupSession.map { LineupSort.grouping(of: $0) != .none } ?? false
    }

    /// Interleaves Group By heading rows (and applies the group limit) in display order. Fetched
    /// lists arrive already grouped (see `PlaylistDetailFetchResult`); this is for the few lists
    /// that don't come from a fetch (search results, a row just removed).
    private func groupedElements(_ episodes: [ListEpisode]) -> [ListItem] {
        PlaylistDetailFetchOperation.groupedElements(episodes, groupBy: groupBy, limit: groupLimit, reversed: reverseGroup)
    }

    var hasSubscribedPodcasts: Bool {
        dataManager.podcastCount() > 0
    }

    var isPlaylistFull: Bool {
#if DEBUG
        playlistEpisodesCount >= Settings.debugPlaylistsLimit
#else
        playlistEpisodesCount >= Constants.Limits.maxFilterItems
#endif
    }

    @Published private(set) var dataSource: DataSourceValue = []
    @Published var images: [PlaylistArtworkView.ImageItem] = []
    @Published var playlistEpisodesCount: Int = 0
    @Published var playlistName: String = ""

    private(set) var playlist: EpisodeFilter
    @Published private(set) var isSearching = false
    private(set) var firstTimeLoading = true
    private(set) var hasCachedHeader = false
    private(set) var archivedEpisodesCount: Int = 0

    private var searchTerm: String = ""
    private var artworkLoadingTask: Task<Void, Never>?
    private let imageManager: ImageManager
    private let onChange: (StagedChangeset<DataSourceValue>, Bool, Bool) -> Void
    private var tempEpisodes: [ListEpisode] = []
    private let artworkImagesLimit = 4

    private lazy var operationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    init(
        playlist: EpisodeFilter,
        dataManager: DataManager = .shared,
        imageManager: ImageManager = .shared,
        episodesDataManager: EpisodesDataManager = .init(),
        onChange: @escaping (StagedChangeset<DataSourceValue>, Bool, Bool) -> Void,
        onButtonTapped: @escaping (ButtonTag) -> Void
    ) {
        self.playlist = playlist
        self.dataManager = dataManager
        self.imageManager = imageManager
        self.episodesDataManager = episodesDataManager
        self.onChange = onChange
        self.onButtonTapped = onButtonTapped
        // Fork: a one-shot initial tab set by navigation (e.g. Go to Session → Session tab).
        if let tab = Self.pendingInitialTab.removeValue(forKey: playlist.uuid) {
            selectedTriageTab = tab
        }
        applyCachedHeader()
        self.dataSource = makeSections(episodes: [])
    }

    /// Fork: navigation can request the tab a playlist opens on (keyed by uuid, consumed once).
    static var pendingInitialTab: [String: TriageTab] = [:]

    private func applyCachedHeader() {
        guard FeatureFlag.playlistDataCacheBeforeQuery.enabled,
              let metadata = playlistMetadataLoader.cachedMetadata(for: playlist.uuid),
              metadata.episodeCount > 0 else { return }
        hasCachedHeader = true
        playlistName = playlist.playlistName
        playlistEpisodesCount = metadata.episodeCount
        images = metadata.images
    }
    func update(data: DataSourceValue, then block: (() -> Void)? = nil) {
        self.dataSource = data

        artworkLoadingTask?.cancel()

        // Capture the newly updated episodes on the main thread before entering the async task.
        // Artwork comes from the unarchived subset so the Show Archived toggle (which only
        // interleaves archived rows into the same ordering) can't reshuffle it.
        let currentEpisodes = (allOverlayEpisodes.isEmpty ? self.episodes : allOverlayEpisodes)
            .filter { !(($0.episode as? Episode)?.archived ?? false) }
        // Fork: session artwork comes from the feeder (stable); lenses naming podcasts
        // use their rule. Neither shifts with episode order, tabs, or arrivals.
        let rulePodcastUuids: [String] = {
            if let session { return session.artworkPodcastUuids }
            if !isManualPlaylist, !playlist.filterAllPodcasts {
                return playlist.podcastUuids.components(separatedBy: ",").filter { !$0.isEmpty && $0 != "none" }
            }
            return []
        }()

        artworkLoadingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let count = await self.playlistMetadataLoader.loadCount(for: self.playlist)
                if self.isSearching {
                    await MainActor.run {
                        self.playlistEpisodesCount = count
                    }
                } else {
                    let images: [PlaylistArtworkView.ImageItem]
                    if !rulePodcastUuids.isEmpty {
                        images = self.imageItems(forPodcastUuids: rulePodcastUuids)
                    } else {
                        let firstFourDistinct = self.firstDistinctPodcasts(from: currentEpisodes, limit: self.artworkImagesLimit)
                        images = try await self.loadImagesURLs(episodes: firstFourDistinct)
                    }

                    guard !Task.isCancelled else { return }

                    await MainActor.run {
                        // Re-publishing identical images makes the blurred header
                        // backdrop reload and flash (e.g. on triage tab switches).
                        if images != self.images {
                            self.images = images
                        }
                        if count != self.playlistEpisodesCount {
                            self.playlistEpisodesCount = count
                        }
                        block?()
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    block?()
                }
            }
        }
    }

    func update(playlist: EpisodeFilter) {
        self.playlist = playlist
    }

    func reloadPlaylistAndEpisodes() {
        if isSearching, !searchTerm.isEmpty {
            searchEpisodes(for: searchTerm)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            if let reloadedPlaylist = DataManager.shared.findPlaylist(uuid: playlist.uuid) {
                playlist = reloadedPlaylist

                DispatchQueue.main.async { [weak self] in
                    self?.playlistName = reloadedPlaylist.playlistName
                }
            }
            reloadEpisodeList(animated: true)
        }
    }

    func reloadEpisodeList(animated: Bool = true) {
        if isSearching, !searchTerm.isEmpty {
            searchEpisodes(for: searchTerm)
            return
        }
        operationQueue.cancelAllOperations()

        let refreshOperation = PlaylistDetailFetchOperation(
            dataManager: dataManager,
            episodesDataManager: episodesDataManager,
            playlist: playlist,
            preset: fetchPreset,
            thisSessionStoreUuid: thisSessionStoreUuid,
            context: makeFetchContext()
        ) { [weak self] result in
            self?.handleFetchCompletion(result, animated: animated)
        }
        operationQueue.addOperation(refreshOperation)
    }

    private func handleFetchCompletion(_ result: PlaylistDetailFetchResult, animated: Bool) {
        let newData = result.episodes
        archivedEpisodesCount = result.archivedEpisodesCount
        let isFirstReload = firstTimeLoading
        firstTimeLoading = false
        // Compare with the last FETCH, not with what's on screen: the visible `.episodes` section is
        // absent on the Episodes tab and a subset under a narrowing preset or a group limit, so it
        // read as "changed" on every reload — a database write and an animated diff each time.
        let previousFetch = lastFetchedEpisodes
        // Fork: keep the last fetched set so a live session/store change can rebuild the changeset.
        lastFetchedEpisodes = newData
        lastFetch = result
        let changeSetTuple = buildChangeSet(source: previousFetch, newData: newData, fetched: result)
        let contentHasChanged = changeSetTuple.0
        if contentHasChanged {
            dataManager.updatePlaylistUpdateDate(for: playlist)
        }
        onChange(changeSetTuple.1, animated && !isFirstReload, contentHasChanged)
    }

    func totalDuration() -> String? {
        let totalDuration = episodes.map { $0.episode.duration - $0.episode.playedUpTo }.reduce(0, +)
        if totalDuration <= 0 {
            return nil
        }
        let formattedDuration = TimeFormatter.shared.multipleUnitFormattedShortTime(time: totalDuration)
        return formattedDuration.isEmpty ? nil : formattedDuration
    }

    func delete(episodes uuids: [String]) {
        if let session = session ?? lensSession {
            // Store pages remove from their own session; lens pages from the fed one
            // (removing from the lens playlist itself would be a lineup no-op).
            SessionManager.shared.removeFromLineup(episodeUuids: uuids, session: session)
        } else {
            dataManager.deleteEpisodes(uuids, from: playlist)
        }
    }

    func remove(episode uuid: String, at index: Int) {
        var newData = episodes
        newData.remove(at: index)
        let changeSetTuple = buildChangeSet(source: episodes, newData: newData)
        onChange(changeSetTuple.1, true, changeSetTuple.0)
        // The row is gone from the playlist's own fetch too (a lens page's fetch is its Episodes
        // list, which a removal from the session doesn't touch) — so the reload that follows
        // compares like with like.
        if currentPage != .lens(storeUuid: lensSession?.storePlaylistUuid) {
            lastFetchedEpisodes.removeAll { $0.episode.uuid == uuid }
        }

        delete(episodes: [uuid])
    }

    func updatePlaylist(sortType type: PlaylistSort) {
        if playlist.sortType == type.rawValue { return }
        // Fork: seed the lineup from the currently displayed order when a smart playlist
        // first switches to custom order, so the switch is a visual no-op. Existing rows
        // are kept when switching away, so switching back restores the hand-made order.
        if !isManualPlaylist, type == .dragAndDrop, dataManager.positionedEpisodeUuids(for: playlist).isEmpty {
            playlist.customOrderLastInsertedUuid = ""
            dataManager.setCustomOrder(episodeUuids: episodes.map { $0.episode.uuid }, for: playlist)
        }
        playlist.syncStatus = SyncStatus.notSynced.rawValue
        playlist.sortType = type.rawValue
        dataManager.save(playlist: playlist)
    }

    // MARK: - Fork: custom-order overlay actions

    /// Places episodes into the lineup at the insert marker ("Add to lineup").
    /// Fork: the user-facing Add to Session verb — routes per Settings → Inbox
    /// (all matching sessions / this one / ask), with this page's session preferred.
    func addToSessionsPerSetting(episodeUuids: [String], presenting: UIViewController?) {
        guard !episodeUuids.isEmpty else { return }
        let preferred: Session
        if let session {
            preferred = session
        } else if isLensPage, let lens = SessionManager.shared.findOrCreateSession(forSmartPlaylist: playlist) {
            preferred = lens
        } else {
            addToLineup(episodeUuids: episodeUuids)
            return
        }
        SessionManager.shared.addToSessions(episodeUuids: episodeUuids, preferred: preferred, presenting: presenting) { [weak self] _ in
            self?.reloadEpisodeList(animated: true)
        }
    }

    func addToLineup(episodeUuids: [String]) {
        guard !episodeUuids.isEmpty else { return }
        if let session {
            // Explicit USER add — pinned, so the feeder's prune never removes it.
            SessionManager.shared.addToLineup(episodeUuids: episodeUuids, session: session, pinning: true)
        } else if isLensPage, let session = SessionManager.shared.findOrCreateSession(forSmartPlaylist: playlist) {
            SessionManager.shared.addToLineup(episodeUuids: episodeUuids, session: session, pinning: true)
        } else {
            dataManager.insertIntoCustomOrder(episodeUuids: episodeUuids, for: playlist)
            // Linked adds: one mirrored hop into the queue when enabled.
        SessionLinking.mirrorSessionAdd(episodeUuids: episodeUuids)
    }
        reloadEpisodeList()
    }

    /// The session whose insert mode this page controls — the store's own on a
    /// session page, or the lens's fed session on a smart-playlist page.
    var insertModeSession: Session? {
        session ?? lensSession
    }

    func updatePlaylist(insertMode: PlaylistInsertMode) {
        if var session = insertModeSession {
            guard session.insertMode != insertMode.rawValue else { return }
            session.insertMode = insertMode.rawValue
            SessionStore.shared.upsert(session)
        } else if isLensPage, var session = SessionManager.shared.findOrCreateSession(forSmartPlaylist: playlist) {
            // No fed session yet — create it so the choice sticks (same lazy
            // creation the Session tab does).
            session.insertMode = insertMode.rawValue
            SessionStore.shared.upsert(session)
        } else {
            guard playlist.insertMode != insertMode else { return }
            playlist.insertMode = insertMode
            dataManager.save(playlist: playlist)
        }
        reloadEpisodeList()
    }

    func updatePlaylist(newEpisodesAutoAdd: Bool) {
        guard var session, session.autoAdd != newEpisodesAutoAdd else { return }
        session.autoAdd = newEpisodesAutoAdd
        SessionStore.shared.upsert(session)
        reloadEpisodeList()
    }

    /// `fetched` is the fetch `newData` came from, when it did: its lists are used as they are.
    private func buildChangeSet(
        source: [ListEpisode],
        newData: [ListEpisode],
        fetched: PlaylistDetailFetchResult? = nil
    ) -> (Bool, StagedChangeset<DataSourceValue>) {
        let oldSections = dataSource
        let contentChanged = !source.isContentEqual(to: newData)
        let effectiveEpisodes = (contentChanged || fetched != nil) ? newData : episodes
        let newSections = makeSections(episodes: effectiveEpisodes, fetched: fetched)

        let changeset = StagedChangeset(
            source: oldSections,
            target: newSections
        )

        let contentHasChanged = !newSections.isContentEqual(to: oldSections) || contentChanged
        return (contentHasChanged, changeset)
    }

    /// The derived content (`PlaylistDetailFetchResult`) the triage branches of `makeSections`
    /// assemble from, and whether its lineup rows were built from `episodes`.
    ///
    /// Normally that is the fetch being applied, or the last one. Nil only before the first fetch
    /// lands. If the page changed shape since the last fetch (a session appeared or left), nothing
    /// in hand fits and it is derived here, synchronously — rare, and a reload follows.
    private func derivedContent(for page: PlaylistDetailFetchContext.Page, episodes: [ListEpisode], fetched: PlaylistDetailFetchResult?) -> (content: PlaylistDetailFetchResult, lineupRowsMatchEpisodes: Bool)? {
        if let fetched, fetched.page == page { return (fetched, true) }
        if let lastFetch, lastFetch.page == page { return (lastFetch, false) }
        if firstTimeLoading { return nil }
        let derived = PlaylistDetailFetchOperation.derive(episodes: episodes, archivedEpisodesCount: archivedEpisodesCount, context: makeFetchContext())
        return (derived, true)
    }

    private static func remainingDuration(of episodes: [ListEpisode]) -> TimeInterval {
        episodes.reduce(0.0) { $0 + max(0, $1.episode.duration - $1.episode.playedUpTo) }
    }

    /// Assembles the page's sections. The lists themselves — the browsed domain, the lens lineup,
    /// the unseen set, sorting, preset narrowing and grouping — come ready-made from the background
    /// fetch (`fetched`, or the last one); nothing here queries or sorts on the normal paths.
    private func makeSections(episodes: [ListEpisode], fetched: PlaylistDetailFetchResult? = nil) -> DataSourceValue {
        var sections: DataSourceValue = [
            ArraySection(model: .header, elements: [PlaylistHeaderViewCellPlaceholder()])
        ]

        if isManualPlaylist, session == nil {
            // The .archive section survives only to anchor the search bar (rendered as its header
            // view). The Show Archived toggle is gone — archived visibility is a Filter Preset rule
            // now, and "All Episodes" includes archived by default.
            sections.append(ArraySection(model: .archive, elements: []))
        }

        let page = currentPage

        // Fork: a session's store splits by tab — Session (the store itself) and Episodes
        // (the feeder's full domain). The fetched episodes ARE the session lineup. Unseen
        // episodes are NOT partitioned out of Episodes: they carry the unread dot instead.
        if case .sessionStore = page, !isSearching {
            let lineup = episodes
            allOverlayEpisodes = episodes
            // This page IS a session store; its members are "in this session" (full brightness).
            thisSessionMemberUuids = Set(lineup.map { $0.episode.uuid })

            triageLineupCount = lineup.count
            triageLineupDuration = Self.remainingDuration(of: lineup)

            let derived = derivedContent(for: page, episodes: episodes, fetched: fetched)
            if let derived {
                unseenUuidsForDisplay = derived.content.unseenUuids
                triageBrowseCount = derived.content.browse.count
                triageBrowseDuration = Self.remainingDuration(of: derived.content.browse)
            }

            let elements: [ListItem]
            let model: Section
            switch selectedTriageTab {
            case .lineup:
                model = .episodes
                // The Session tab's own preset narrows what it shows; the session still plays in
                // full. Group By only labels the runs — the lineup keeps its one saved order.
                let rows: [ListItem]
                if let derived, derived.lineupRowsMatchEpisodes {
                    rows = derived.content.lineupElements
                } else if lineup.isEmpty {
                    rows = []
                } else {
                    // Not a fetch's lineup (a row was just removed): narrow and label it here.
                    rows = PlaylistDetailFetchOperation.lineupElements(lineup, context: makeFetchContext())
                }
                elements = rows.isEmpty ? [PlaylistTabEmptyPlaceholder()] : rows
            case .browse:
                model = .browse
                if let derived {
                    // Group By shapes the Episodes view; it arrives sorted and grouped.
                    elements = derived.content.browse.isEmpty ? [PlaylistTabEmptyPlaceholder()] : derived.content.browseElements
                } else {
                    // Before the first fetch: the feeder's domain is loaded in the background, so
                    // the tab waits rather than claiming to be empty.
                    elements = [PlaylistLoadingPlaceholder()]
                }
            }
            sections.append(ArraySection(model: model, elements: elements))
            return sections
        }

        // Fork: smart playlist (lens) pages carry the same two tabs — the lens is the
        // feeder, its session's store (if any) is the Session lineup, and Episodes is the
        // query itself. Unseen episodes carry the dot; they are not partitioned off.
        if case .lens = page, !isSearching {
            guard let derived = derivedContent(for: page, episodes: episodes, fetched: fetched)?.content else {
                // Before the first fetch. The lineup (the fed session's store) is loaded in the
                // background, so the Session tab waits; Episodes has nothing to show yet.
                allOverlayEpisodes = episodes
                thisSessionMemberUuids = []
                triageLineupCount = 0
                triageLineupDuration = 0
                triageBrowseCount = episodes.count
                triageBrowseDuration = Self.remainingDuration(of: episodes)
                switch selectedTriageTab {
                case .lineup:
                    sections.append(ArraySection(model: .episodes, elements: [PlaylistLoadingPlaceholder()]))
                case .browse:
                    sections.append(ArraySection(model: .browse, elements: [PlaylistTabEmptyPlaceholder()]))
                }
                return sections
            }

            let lineup = derived.lineup
            allOverlayEpisodes = derived.episodes
            // This lens's own session (if any) is "this session"; everything else in a session shows
            // dimmed. A lens with no/empty session (e.g. All) simply has no "this session" members,
            // so its in-session episodes all render as "other session".
            thisSessionMemberUuids = Set(lineup.map { $0.episode.uuid })
            unseenUuidsForDisplay = derived.unseenUuids

            triageLineupCount = lineup.count
            triageLineupDuration = Self.remainingDuration(of: lineup)
            triageBrowseCount = derived.browse.count
            triageBrowseDuration = Self.remainingDuration(of: derived.browse)

            let rows: [ListItem]
            let model: Section
            switch selectedTriageTab {
            case .lineup:
                // Same rule as the session-store page: the Session tab's preset narrows the display.
                rows = derived.lineupElements
                model = .episodes
            case .browse:
                rows = derived.browse.isEmpty ? [] : derived.browseElements
                model = .browse
            }
            sections.append(ArraySection(model: model, elements: rows.isEmpty ? [PlaylistTabEmptyPlaceholder()] : rows))
            return sections
        }

        // Plain playlists have no session of their own — in-session episodes all render dimmed.
        thisSessionMemberUuids = []

        let episodeElements: [ListItem]
        if episodes.isEmpty {
            // One placeholder, context-aware in the cell: "no episodes match this filter" when a
            // preset or search is narrowing, plain "no episodes" when the list is genuinely empty.
            if hasCachedHeader, firstTimeLoading {
                episodeElements = [PlaylistLoadingPlaceholder()]
            } else {
                episodeElements = [PlaylistTabEmptyPlaceholder()]
            }
        } else if let fetched, fetched.page == .plain, page == .plain {
            // Grouped by the fetch, off the main thread.
            episodeElements = fetched.browseElements
        } else {
            episodeElements = groupedElements(episodes)
        }

        sections.append(ArraySection(model: .episodes, elements: episodeElements))
        return sections
    }

    private func loadImagesURLs(episodes: [ListEpisode], includingEpisodeArtwork: Bool = false) async throws -> [PlaylistArtworkView.ImageItem] {
        try await withThrowingTaskGroup(of: PlaylistArtworkView.ImageItem.self) { group in
            for episode in episodes {
                group.addTask {
                    if includingEpisodeArtwork,
                       let url = try await ShowInfoCoordinator.shared.loadEpisodeArtworkUrl(podcastUuid: episode.episode.podcastUuid, episodeUuid: episode.episode.uuid) {
                        return PlaylistArtworkView.ImageItem(id: episode.episode.uuid, url: url)
                    }
                    let url = self.imageManager.podcastUrl(imageSize: .detail, uuid: episode.episode.podcastUuid)
                    return PlaylistArtworkView.ImageItem(id: episode.episode.podcastUuid, url: url)
                }
            }
            var results: [PlaylistArtworkView.ImageItem] = []
            for try await item in group {
                results.append(item)
            }

            // First position wins: a list can hold the same episode (or podcast) twice, and
            // `uniqueKeysWithValues` traps on a duplicate key.
            let mapEpisodes = Dictionary(episodes.enumerated().map { ($1.episode.uuid, $0) }, uniquingKeysWith: { first, _ in first })
            let mapPodcasts = Dictionary(episodes.enumerated().map { ($1.episode.podcastUuid, $0) }, uniquingKeysWith: { first, _ in first })

            return results.sorted { lhs, rhs in
                let lhsIndex = (mapEpisodes[lhs.id] ?? mapPodcasts[lhs.id]) ?? Int.max
                let rhsIndex = (mapEpisodes[rhs.id] ?? mapPodcasts[rhs.id]) ?? Int.max
                return lhsIndex < rhsIndex
            }
        }
    }

    /// Artwork tiles straight from the podcast rule, in its stored order. Matches the
    /// episode-derived grid's shape: four tiles, or a single one when fewer exist.
    private func imageItems(forPodcastUuids uuids: [String]) -> [PlaylistArtworkView.ImageItem] {
        var tiles = Array(uuids.prefix(artworkImagesLimit))
        if tiles.count < artworkImagesLimit {
            tiles = Array(tiles.prefix(1))
        }
        return tiles.map { PlaylistArtworkView.ImageItem(id: $0, url: imageManager.podcastUrl(imageSize: .detail, uuid: $0)) }
    }

    private func firstDistinctPodcasts(from episodes: [ListEpisode], limit: Int) -> [ListEpisode] {
        var seen = Set<String>()
        var list: [ListEpisode] = []

        for episode in episodes {
            if seen.insert(episode.episode.podcastUuid).inserted {
                list.append(episode)
                if list.count == limit {
                    break
                }
            }
        }

        if !list.isEmpty, list.count < limit {
            return Array(list.prefix(1))
        }
        return list
    }
}

/// Fork: the insert-marker row rendered inside the Lineup section — the visible line where
/// "Add to lineup" places episodes. Its position in the section expresses the marker state.
extension PlaylistDetailViewModel {
    func clearSearch() {
        searchTerm = ""
        replaceEpisodesSection(with: tempEpisodes)
        reloadEpisodeList()
    }

    func endSearch() {
        isSearching = false
        searchTerm = ""
        replaceEpisodesSection(with: tempEpisodes)
        tempEpisodes.removeAll()

        reloadPlaylistAndEpisodes()
    }

    private func replaceEpisodesSection(with episodes: [ListEpisode]) {
        guard let index = dataSource.firstIndex(where: { $0.model == .episodes }) else { return }
        dataSource[index] = ArraySection(model: .episodes, elements: episodes)
    }

    func startSearch() {
        if isSearching {
            return
        }
        isSearching = true
        tempEpisodes = episodes

        let changeSetTuple = buildChangeSet(source: episodes, newData: episodes)
        DispatchQueue.main.async { [weak self] in
            self?.onChange(changeSetTuple.1, false, changeSetTuple.0)
        }
    }

    func searchEpisodes(for searchTerm: String) {
        if searchTerm.isEmpty {
            return
        }
        self.searchTerm = searchTerm
        let escapedSearch = searchTerm.escapeLike(escapeChar: "\\")
        // Session store pages: no preset on the store query (see `fetchPreset`).
        let newData = episodesDataManager.playlistEpisodes(for: playlist, limit: 0, search: escapedSearch, preset: fetchPreset, thisSessionStoreUuid: thisSessionStoreUuid)
        let changeSetTuple = buildChangeSet(source: episodes, newData: newData)
        DispatchQueue.main.async { [weak self] in
            // Avoid animation as long we use the current diffable framework
            self?.onChange(changeSetTuple.1, false, changeSetTuple.0)
        }
    }
}

class PlaylistLoadingPlaceholder: ListItem {
    override var differenceIdentifier: String {
        "playlistLoading"
    }

    override func handleIsEqual(_ otherItem: ListItem) -> Bool {
        otherItem is PlaylistLoadingPlaceholder
    }
}
