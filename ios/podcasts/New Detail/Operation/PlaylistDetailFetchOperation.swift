import Foundation
import PocketCastsDataModel
import UIKit

/// Fork: everything the page's sections need that isn't the playlist's own fetch, captured when the
/// fetch is created so the operation can derive it off the main thread.
struct PlaylistDetailFetchContext {
    /// Which of the page's three shapes the derived data was built for. `makeSections` only uses
    /// derived data whose page still matches the live one.
    enum Page: Equatable {
        /// The playlist is a session's store: the fetch is the lineup, Episodes is the feeder's domain.
        case sessionStore(sessionUuid: String, feeder: SessionFeeder)
        /// A smart playlist page: the fetch is Episodes, the fed session's store is the lineup.
        case lens(storeUuid: String?)
        case plain
    }

    let page: Page
    /// The page's own session (`.sessionStore`) or the lens's fed one (`.lens`, when it exists).
    let session: Session?
    let pageUuid: String
    /// Narrows a session store page's Episodes list (the feeder's domain).
    let browsePreset: FilterPreset
    /// The Session tab's preset when it narrows; nil shows the lineup in full.
    let lineupPreset: FilterPreset?
    let thisSessionStoreUuid: String?
    let singlePodcast: Bool
    let lineupGroupBy: EpisodeGroupBy
    let groupBy: EpisodeGroupBy
    let groupLimit: Int
    let reverseGroup: Bool
    let tintColor: UIColor
}

/// Fork: one fetch's worth of page content — the playlist's episodes plus the lists, sets and
/// grouped rows derived from them, so `makeSections` only assembles.
struct PlaylistDetailFetchResult {
    let page: PlaylistDetailFetchContext.Page
    /// The playlist's own fetch (a session store's lineup; a smart playlist's results).
    let episodes: [ListEpisode]
    let archivedEpisodesCount: Int
    /// Inbox membership (the unread dot). Empty on plain pages, which never show it.
    let unseenUuids: Set<String>
    /// The Session lineup: `episodes` on a store page, the fed store's unfinished members on a lens page.
    let lineup: [ListEpisode]
    /// The lineup as the Session tab shows it: narrowed by its preset, with group headings.
    let lineupElements: [ListItem]
    /// The browsed list in its display order: the feeder's domain on a store page, else `episodes`.
    let browse: [ListEpisode]
    /// `browse` with Group By headings and the group limit applied.
    let browseElements: [ListItem]
}

class PlaylistDetailFetchOperation: Operation, @unchecked Sendable {
    typealias CompletionHandler = (PlaylistDetailFetchResult) -> Void

    private let episodesDataManager: EpisodesDataManager
    private let dataManager: DataManager
    private let playlist: EpisodeFilter
    private let preset: FilterPreset?
    private let thisSessionStoreUuid: String?
    private let context: PlaylistDetailFetchContext
    private let completion: CompletionHandler

    /// `preset` is the page's to choose (see `PlaylistDetailViewModel.fetchPreset`): nil on a session
    /// store, whose fetch IS the lineup. `thisSessionStoreUuid` is the page's own session, for a
    /// contextual preset to resolve against.
    init(
        dataManager: DataManager = .shared,
        episodesDataManager: EpisodesDataManager = .init(),
        playlist: EpisodeFilter,
        preset: FilterPreset?,
        thisSessionStoreUuid: String?,
        context: PlaylistDetailFetchContext,
        completion: @escaping CompletionHandler
    ) {
        self.dataManager = dataManager
        self.episodesDataManager = episodesDataManager
        self.playlist = playlist
        self.preset = preset
        self.thisSessionStoreUuid = thisSessionStoreUuid
        self.context = context
        self.completion = completion

        super.init()
    }

    override func main() {
        autoreleasepool {
            if self.isCancelled { return }

            let newData = episodesDataManager.playlistEpisodes(for: playlist, preset: preset, thisSessionStoreUuid: thisSessionStoreUuid)

            let archivedEpisodesCount = loadArchivedEpisodesCount(hasEpisodes: !newData.isEmpty)

            if self.isCancelled { return }

            let result = Self.derive(episodes: newData, archivedEpisodesCount: archivedEpisodesCount, context: context)

            if self.isCancelled { return }

            DispatchQueue.main.sync { [weak self] in
                guard let strongSelf = self else { return }
                if strongSelf.isCancelled { return }

                strongSelf.completion(result)
            }
        }
    }

    private func loadArchivedEpisodesCount(hasEpisodes: Bool) -> Int {
        guard playlist.manual || !hasEpisodes else { return 0 }

        return dataManager.playlistArchivedEpisodeCount(
            for: playlist,
            episodeUuidToAdd: playlist.episodeUuidToAddToQueries()
        )
    }

    // MARK: - Derived page content

    /// Builds everything the sections need beyond the fetch itself. Queries the database and sorts
    /// and groups whole lists, so it belongs off the main thread (the operation runs it there).
    static func derive(episodes: [ListEpisode], archivedEpisodesCount: Int, context: PlaylistDetailFetchContext) -> PlaylistDetailFetchResult {
        let unseen: Set<String>
        let lineup: [ListEpisode]
        var browse: [ListEpisode]

        switch context.page {
        case .sessionStore:
            unseen = InboxManager.shared.unseenUuids()
            lineup = episodes
            if let session = context.session {
                browse = SessionFeederEngine.domainEpisodes(for: session, preset: context.browsePreset)
                    .map { ListEpisode(episode: $0, tintColor: context.tintColor) }
            } else {
                browse = []
            }
            // Only the browsed list carries a display sort — the lineup renders in its saved order.
            browse = TriageTabSort.arrange(browse, pageUuid: context.pageUuid)
        case .lens(let storeUuid):
            unseen = InboxManager.shared.unseenUuids()
            lineup = lensLineup(storeUuid: storeUuid, tintColor: context.tintColor)
            browse = TriageTabSort.arrange(episodes, pageUuid: context.pageUuid)
        case .plain:
            unseen = []
            lineup = []
            browse = episodes
        }

        let lineupRows: [ListItem] = context.page == .plain ? [] : lineupElements(lineup, context: context)
        let browseRows = groupedElements(browse, groupBy: context.groupBy, limit: context.groupLimit, reversed: context.reverseGroup)

        return PlaylistDetailFetchResult(
            page: context.page,
            episodes: episodes,
            archivedEpisodesCount: archivedEpisodesCount,
            unseenUuids: unseen,
            lineup: lineup,
            lineupElements: lineupRows,
            browse: browse,
            browseElements: browseRows
        )
    }

    /// A lens page's Session lineup: its fed session's store, in position order — one joined query.
    ///
    /// Finished episodes have left the session as far as playback and the session chooser are
    /// concerned ("N episodes · time left" counts what's still to play), so the tab must not count
    /// or list them either — a store that accumulated members historically would otherwise read in
    /// the thousands.
    private static func lensLineup(storeUuid: String?, tintColor: UIColor) -> [ListEpisode] {
        guard let storeUuid, DataManager.shared.findPlaylist(uuid: storeUuid) != nil else { return [] }
        return DataManager.shared.playlistMemberEpisodes(playlistUuid: storeUuid)
            .filter { !$0.played() }
            .map { ListEpisode(episode: $0, tintColor: tintColor) }
    }

    /// The lineup as the Session tab shows it: narrowed by its preset (display only — the session
    /// still plays in full), in its saved order, with its Group By headings.
    static func lineupElements(_ lineup: [ListEpisode], context: PlaylistDetailFetchContext) -> [ListItem] {
        var shown = lineup
        if let preset = context.lineupPreset {
            shown = FilterPresets.filter(shown, by: preset, thisSessionStoreUuid: context.thisSessionStoreUuid, singlePodcast: context.singlePodcast) { $0.episode }
        }
        guard !shown.isEmpty else { return [] }
        guard context.lineupGroupBy != .none else { return shown }
        // The lineup is already in group order (`LineupSort` keeps the positions arranged), so this
        // only labels the runs.
        return EpisodeGrouper.runs(shown, by: context.lineupGroupBy) { $0.episode }
            .flatMap { run -> [ListItem] in [PlaylistGroupHeaderPlaceholder(title: run.title)] + run.items }
    }

    /// Interleaves Group By heading rows (and applies the group limit) in display order.
    static func groupedElements(_ episodes: [ListEpisode], groupBy: EpisodeGroupBy, limit: Int, reversed: Bool) -> [ListItem] {
        guard groupBy != .none || limit > 0 else { return episodes }
        return EpisodeGrouper.group(episodes, by: groupBy, limit: limit, reversed: reversed) { $0.episode }
            .flatMap { group -> [ListItem] in
                guard let title = group.title else { return group.items }
                let header = PlaylistGroupHeaderPlaceholder(title: title, target: groupNavTarget(groupBy: groupBy, in: group.items))
                return [header] + group.items
            }
    }

    /// Fork: the destination behind a Group By header's chevron — resolved from the group's own
    /// episodes. Only Podcast and Folder groupings have a single place to go; a "No Folder" group
    /// (no folder on its podcasts) and every other grouping have none.
    private static func groupNavTarget(groupBy: EpisodeGroupBy, in items: [ListEpisode]) -> PlaylistGroupHeaderPlaceholder.GroupNavTarget? {
        // Only these two groupings navigate; don't look the podcast up for the others.
        guard groupBy == .podcast || groupBy == .folder else { return nil }
        guard let podcast = items.first?.episode.parentPodcast() else { return nil }
        switch groupBy {
        case .podcast:
            return .podcast(uuid: podcast.uuid)
        case .folder:
            guard let folderUuid = podcast.folderUuid, !folderUuid.isEmpty else { return nil }
            return .folder(uuid: folderUuid)
        default:
            return nil
        }
    }
}
