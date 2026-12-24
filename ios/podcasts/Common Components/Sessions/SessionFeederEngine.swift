import Foundation
import PocketCastsDataModel

/// Fork: what a session's feeder speaks for, and the badge numbers derived from it.
///
/// **Unseen is Inbox playlist membership.** There is no seen flag, no watermark, no dismissal
/// set, and no precedence chain — a session's "inbox" is simply its domain intersected with the
/// one global Inbox playlist. Everything that used to make an episode disappear from an inbox
/// (played, archived, added to a session, dismissed) now removes it from that playlist instead,
/// which is a single source of truth that also syncs.
///
/// That also deletes the fork's worst hot path. `inboxEpisodes` used to run a full playlist query
/// *per session* and then filter every unarchived episode of every subscribed podcast in Swift.
/// The per-podcast badge version of it "made the whole app sluggish" (its own comment). Both are
/// now indexed set lookups.
enum SessionFeederEngine {
    private static let optOutKey = "SJGlobalInboxOptOutPodcasts"

    // MARK: - Per-podcast opt-out (global Inbox)

    static func optOutPodcastUuids() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: optOutKey) ?? [])
    }

    static func setOptedOut(_ optedOut: Bool, podcastUuid: String) {
        var uuids = optOutPodcastUuids()
        if optedOut { uuids.insert(podcastUuid) } else { uuids.remove(podcastUuid) }
        UserDefaults.standard.set(Array(uuids), forKey: optOutKey)
        NotificationCenter.postOnMainThread(notification: SessionStore.changed)
    }

    // MARK: - Per-podcast Add-to-Inbox policy (tri-state)

    /// When a podcast's new episodes enter the global Inbox. `never` is the legacy opt-out set;
    /// `whenNotInSessionOrUpNext` skips episodes already shelved in a session or queued; `always`
    /// is the default.
    enum InboxAddPolicy: Int, CaseIterable {
        case never = 0
        case whenNotInSessionOrUpNext = 1
        case always = 2
    }

    static let conditionalInboxKey = "SJInboxConditionalPodcasts"

    static func conditionalInboxPodcastUuids() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: conditionalInboxKey) ?? [])
    }

    static func inboxAddPolicy(forPodcast uuid: String) -> InboxAddPolicy {
        if optOutPodcastUuids().contains(uuid) { return .never }
        if conditionalInboxPodcastUuids().contains(uuid) { return .whenNotInSessionOrUpNext }
        return .always
    }

    static func setInboxAddPolicy(_ policy: InboxAddPolicy, forPodcast uuid: String) {
        var optOut = optOutPodcastUuids()
        var conditional = conditionalInboxPodcastUuids()
        optOut.remove(uuid)
        conditional.remove(uuid)
        switch policy {
        case .never: optOut.insert(uuid)
        case .whenNotInSessionOrUpNext: conditional.insert(uuid)
        case .always: break
        }
        UserDefaults.standard.set(Array(optOut), forKey: optOutKey)
        UserDefaults.standard.set(Array(conditional), forKey: conditionalInboxKey)
        NotificationCenter.postOnMainThread(notification: SessionStore.changed)
    }

    // MARK: - Feeder volatility

    /// A signal whose firing can shift a smart-playlist feeder's membership. Every axis is handled
    /// uniformly — there is no bespoke path per signal. Each case carries its cadence (how eagerly a
    /// sensitive feeder mirrors), how to tell whether a filter is sensitive to it, and, for eager
    /// signals, the notification that announces the change. Add a new axis by adding a case.
    enum FeederSignal: CaseIterable {
        case star
        case playStatus

        /// Eager: mirror the moment the signal fires (deliberate, low-frequency changes).
        /// Lazy: mirror only when the session is viewed/played (volatile changes we don't chase live).
        enum Cadence { case eager, lazy }

        var cadence: Cadence {
            switch self {
            case .star: return .eager
            case .playStatus: return .lazy
            }
        }

        /// The notification whose firing means this signal changed. Nil for lazy signals — those are
        /// driven by session view/play, not an episode event.
        var eagerNotification: Notification.Name? {
            switch self {
            case .star: return Constants.Notifications.episodeStarredChanged
            case .playStatus: return nil
            }
        }

        /// Does this filter's ruleset shift when this signal fires?
        func affects(_ filter: EpisodeFilter) -> Bool {
            switch self {
            case .star:
                return filter.filterStarred
            case .playStatus:
                // Sensitive unless it admits all three play states (then it imposes no restriction).
                return !(filter.filterUnplayed && filter.filterPartiallyPlayed && filter.filterFinished)
            }
        }
    }

    /// The set of signals a feeder's filter is sensitive to.
    static func signals(of filter: EpisodeFilter) -> Set<FeederSignal> {
        Set(FeederSignal.allCases.filter { $0.affects(filter) })
    }

    // MARK: - Domains

    /// Every episode the feeder could ever speak for, narrowed by a Filter Preset. Newest first.
    /// A contextual preset ("Not in Session") resolves against this session's own store.
    ///
    /// The preset owns archived visibility now (it is an ordinary rule), so there is no separate
    /// archived flag: pass nil to get the whole domain.
    static func domainEpisodes(for session: Session, preset: FilterPreset? = nil) -> [Episode] {
        // A .podcast feeder is a single podcast's own list, so it ignores the preset's
        // podcast/folder scope — scoping a one-podcast list only empties it. Every other feeder is
        // multi-podcast and applies scope.
        let applyScope: Bool = { if case .podcast = session.feeder { return false } else { return true } }()
        let predicate = preset.flatMap {
            FilterPresetQuery.predicate(
                for: $0,
                sessionStoreUuids: SessionStore.shared.sessions.compactMap(\.storePlaylistUuid),
                thisSessionStoreUuid: session.storePlaylistUuid,
                upNextEpisodeUuids: FilterPresets.upNextEpisodeUuids(for: $0),
                scopePodcastUuids: applyScope ? FilterPresets.scopePodcastUuids(for: $0) : nil
            )
        }
        let archivedClause = predicate.map { " AND \($0.sql)" } ?? ""
        let presetArgs = predicate?.arguments ?? []
        switch session.feeder {
        case .none:
            return []
        case .podcast(let uuid):
            return DataManager.shared.findEpisodesWhere(
                customWhere: "podcastUuid = ?\(archivedClause) ORDER BY publishedDate DESC",
                arguments: [uuid] + presetArgs
            )
        case .smartPlaylist(let uuid):
            guard let playlist = DataManager.shared.findPlaylist(uuid: uuid) else { return [] }
            return EpisodesDataManager().playlistEpisodes(for: playlist, limit: 0, preset: preset, thisSessionStoreUuid: session.storePlaylistUuid)
                .compactMap { $0.episode as? Episode }
        case .allPodcasts:
            let optedOut = optOutPodcastUuids()
            return DataManager.shared.findEpisodesWhere(
                customWhere: "podcastUuid IN (SELECT uuid FROM \(DataManager.podcastTableName) WHERE subscribed = 1)\(archivedClause) ORDER BY publishedDate DESC",
                arguments: presetArgs
            )
            .filter { !optedOut.contains($0.podcastUuid) }
        }
    }

    /// Rows of the episode table that are in the Inbox playlist and not archived — the bounded side
    /// of every "feeder ∩ Inbox" question (the Inbox holds a few hundred episodes; a feeder's domain
    /// can be every episode of every podcast).
    private static func inInboxClause(column prefix: String = "") -> String {
        "\(prefix)uuid IN (SELECT episodeUuid FROM \(DataManager.playlistEpisodeTableName) WHERE playlist_uuid = '\(DataManager.inboxPlaylistUuid)') AND \(prefix)archived = 0"
    }

    /// This feeder's unseen episodes: its domain ∩ the Inbox playlist, newest first.
    ///
    /// Driven from the Inbox side: the query only ever touches Inbox members, instead of loading the
    /// feeder's whole domain and intersecting in Swift.
    static func inboxEpisodes(for session: Session) -> [Episode] {
        switch session.feeder {
        case .none:
            return []
        case .podcast(let uuid):
            return DataManager.shared.findEpisodesWhere(
                customWhere: "podcastUuid = ? AND \(inInboxClause()) ORDER BY publishedDate DESC",
                arguments: [uuid]
            )
        case .smartPlaylist(let uuid):
            guard let playlist = DataManager.shared.findPlaylist(uuid: uuid) else { return [] }
            let query = PlaylistQueryBuilder.query(
                clause: .episode,
                for: playlist,
                episodeUuidToAdd: playlist.episodeUuidToAddToQueries(),
                limit: 0,
                shouldShowArchived: true,
                extraWhere: inInboxClause(column: "episode.")
            )
            return DataManager.shared.findPlaylistEpisodesWhere(query: query, arguments: nil)
        case .allPodcasts:
            let optedOut = optOutPodcastUuids()
            return DataManager.shared.findEpisodesWhere(
                customWhere: "podcastUuid IN (SELECT uuid FROM \(DataManager.podcastTableName) WHERE subscribed = 1) AND \(inInboxClause()) ORDER BY publishedDate DESC",
                arguments: nil
            )
            .filter { !optedOut.contains($0.podcastUuid) }
        }
    }

    /// The uuids of a feeder's whole domain, newest first — for callers that only test membership
    /// (the reconciler). A podcast or all-podcasts domain reads one column instead of whole rows.
    static func domainEpisodeUuids(for session: Session) -> [String] {
        switch session.feeder {
        case .none:
            return []
        case .podcast(let uuid):
            return DataManager.shared.episodeUuids(where: "podcastUuid = ? ORDER BY publishedDate DESC", arguments: [uuid])
        case .smartPlaylist(let uuid):
            guard let playlist = DataManager.shared.findPlaylist(uuid: uuid) else { return [] }
            let query = PlaylistQueryBuilder.query(
                clause: .episode,
                for: playlist,
                episodeUuidToAdd: playlist.episodeUuidToAddToQueries(),
                limit: 0,
                shouldShowArchived: true
            )
            return DataManager.shared.episodeUuids(fromEpisodeQuery: query)
        case .allPodcasts:
            let optedOut = optOutPodcastUuids()
            let optOutClause = optedOut.isEmpty ? "" : " AND podcastUuid NOT IN (\(optedOut.map { _ in "?" }.joined(separator: ",")))"
            return DataManager.shared.episodeUuids(
                where: "podcastUuid IN (SELECT uuid FROM \(DataManager.podcastTableName) WHERE subscribed = 1)\(optOutClause) ORDER BY publishedDate DESC",
                arguments: Array(optedOut)
            )
        }
    }

    // MARK: - Session membership

    /// The union of every session's lineup — one query, not one per session. A playlist that has
    /// opted OUT of being a session playlist ("Session Playlist" unchecked) is frozen and must not
    /// contribute membership, so the mini in-session icon doesn't mark its episodes.
    static func allStoreMemberUuids() -> Set<String> {
        let storeUuids = SessionStore.shared.sessions
            .filter { !SessionManager.isOptedOut(feeder: $0.feeder) }
            .compactMap(\.storePlaylistUuid)
        return DataManager.shared.playlistEpisodeUuids(forPlaylistUuids: storeUuids)
    }

    static func storeMemberUuids(for session: Session) -> [String] {
        guard let storeUuid = session.storePlaylistUuid,
              let store = DataManager.shared.findPlaylist(uuid: storeUuid) else { return [] }
        return DataManager.shared.positionedEpisodeUuids(for: store)
    }

    // MARK: - Grid badges

    /// The unseen count for every podcast at once, from ONE grouped query.
    static func inboxBadgeCounts(forPodcasts podcasts: [Podcast]) -> [String: Int] {
        guard !podcasts.isEmpty else { return [:] }
        let counts = DataManager.shared.playlistEpisodeCountsByPodcast(for: DataManager.inboxPlaylistUuid)
        let wanted = Set(podcasts.map(\.uuid))
        return counts.filter { wanted.contains($0.key) }
    }

    /// Bulk session-lineup counts — the podcast page's Session tab number.
    static func sessionBadgeCounts(forPodcasts podcasts: [Podcast]) -> [String: Int] {
        var storeByPodcast = [String: String]()
        for podcast in podcasts {
            guard let store = SessionStore.shared.session(forPodcast: podcast.uuid)?.storePlaylistUuid else { continue }
            storeByPodcast[podcast.uuid] = store
        }
        guard !storeByPodcast.isEmpty else { return [:] }
        // One grouped count for every store, not two queries per podcast.
        let countsByStore = DataManager.shared.playlistRowCounts(forPlaylistUuids: Array(Set(storeByPodcast.values)))
        return storeByPodcast.mapValues { countsByStore[$0] ?? 0 }
    }

    /// A smart playlist's unseen count: |Inbox ∩ that playlist's results|.
    static func inboxBadgeCount(forPlaylist playlist: EpisodeFilter) -> Int {
        let unseen = InboxManager.shared.unseenUuids()
        guard !unseen.isEmpty else { return 0 }

        if playlist.manual {
            return DataManager.shared.playlistEpisodeUuids(for: playlist.uuid).intersection(unseen).count
        }
        // The playlist's own query, narrowed to Inbox members and read as uuids — not every matching
        // episode loaded whole and intersected in Swift.
        let query = PlaylistQueryBuilder.query(
            clause: .episode,
            for: playlist,
            episodeUuidToAdd: playlist.episodeUuidToAddToQueries(),
            limit: 0,
            shouldShowArchived: true,
            extraWhere: "episode.uuid IN (SELECT episodeUuid FROM \(DataManager.playlistEpisodeTableName) WHERE playlist_uuid = '\(DataManager.inboxPlaylistUuid)')"
        )
        return DataManager.shared.episodeUuids(fromEpisodeQuery: query).count
    }

    /// The playlist page's Session count — its session's lineup size. A MANUAL playlist IS its own
    /// lineup, so its session count is simply its episode count (whether or not it's ever been played
    /// as a session).
    static func sessionBadgeCount(forPlaylist playlist: EpisodeFilter) -> Int {
        if playlist.manual {
            return DataManager.shared.episodeCount(for: playlist, episodeUuidToAdd: nil)
        }
        let session = SessionStore.shared.session(forStore: playlist.uuid)
            ?? SessionStore.shared.session(forSmartPlaylistFeeder: playlist.uuid)
        guard let session else { return 0 }
        return storeMemberUuids(for: session).count
    }

    /// One badge number for a playlist row, aligned with the podcast badge types
    /// (dot types return 0/1).
    static func badgeCount(forPlaylist playlist: EpisodeFilter, badgeType: BadgeType) -> Int {
        switch badgeType {
        case .off:
            return 0
        case .latestEpisode:
            let latest = EpisodesDataManager().playlistEpisodes(for: playlist, limit: 0)
                .compactMap { $0.episode as? Episode }
                .max { ($0.publishedDate ?? .distantPast) < ($1.publishedDate ?? .distantPast) }
            guard let latest else { return 0 }
            return latest.unplayed() && !latest.archived ? 1 : 0
        case .allUnplayed:
            let query = PlaylistQueryBuilder.query(
                clause: .episode,
                for: playlist,
                episodeUuidToAdd: playlist.episodeUuidToAddToQueries(),
                limit: 0,
                shouldShowArchived: true,
                extraWhere: "episode.playingStatus != \(PlayingStatus.completed.rawValue) AND episode.archived = 0"
            )
            return DataManager.shared.episodeUuids(fromEpisodeQuery: query).count
        case .anyInInbox:
            return min(inboxBadgeCount(forPlaylist: playlist), 1)
        case .inboxCount:
            return inboxBadgeCount(forPlaylist: playlist)
        case .sessionCount:
            return sessionBadgeCount(forPlaylist: playlist)
        }
    }
}
