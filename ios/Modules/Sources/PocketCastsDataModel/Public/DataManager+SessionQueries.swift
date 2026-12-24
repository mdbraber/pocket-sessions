import Foundation
import PocketCastsUtils

/// Fork: small, indexed questions about a playlist's members. Each replaces a place that loaded a
/// whole lineup of full `Episode` rows to get a number, a yes/no, or a handful of episodes.
public extension DataManager {
    /// Whether `episodeUuid` is a member of the playlist. One index probe on (playlist_uuid, episodeUuid).
    func playlistContains(episodeUuid: String, playlistUuid: String) -> Bool {
        var found = false
        dbQueue.read { db in
            do {
                let rs = try db.executeQuery("SELECT 1 FROM \(DataManager.playlistEpisodeTableName) WHERE playlist_uuid = ? AND episodeUuid = ? LIMIT 1", values: [playlistUuid, episodeUuid])
                found = rs.next()
            } catch {
                FileLog.shared.addMessage("DataManager.playlistContains error: \(error)")
            }
        }
        return found
    }

    /// How many members of the playlist are still to be played: not finished and not archived
    /// (the rule `PlaybackSession.isPlayable` applies to loaded episodes).
    func unfinishedEpisodeCount(inPlaylistUuid playlistUuid: String) -> Int {
        var count = 0
        dbQueue.read { db in
            do {
                let query = """
                SELECT COUNT(DISTINCT pe.episodeUuid) AS total
                FROM \(DataManager.playlistEpisodeTableName) pe
                JOIN \(DataManager.episodeTableName) e ON e.uuid = pe.episodeUuid
                WHERE pe.playlist_uuid = ? AND e.playingStatus != \(PlayingStatus.completed.rawValue) AND e.archived = 0
                """
                let rs = try db.executeQuery(query, values: [playlistUuid])
                if rs.next() { count = rs.long(forColumn: "total") }
            } catch {
                FileLog.shared.addMessage("DataManager.unfinishedEpisodeCount error: \(error)")
            }
        }
        return count
    }

    /// The playlist's members in position order, as full episodes — one joined query. With
    /// `unfinishedOnly`, played and archived members are left out.
    func playlistMemberEpisodes(playlistUuid: String, unfinishedOnly: Bool = false) -> [Episode] {
        let filter = unfinishedOnly ? "AND uuid IN (SELECT uuid FROM \(DataManager.episodeTableName) WHERE playingStatus != \(PlayingStatus.completed.rawValue) AND archived = 0)" : ""
        let customWhere = "uuid IN (SELECT episodeUuid FROM \(DataManager.playlistEpisodeTableName) WHERE playlist_uuid = ?) \(filter)"
        let episodes = findEpisodesWhere(customWhere: customWhere, arguments: [playlistUuid])
        let order = positionedEpisodeUuids(forPlaylistUuid: playlistUuid)
        var position = [String: Int](minimumCapacity: order.count)
        for (index, uuid) in order.enumerated() where position[uuid] == nil { position[uuid] = index }
        var seen = Set<String>()
        return episodes
            .filter { seen.insert($0.uuid).inserted }
            .sorted { (position[$0.uuid] ?? .max) < (position[$1.uuid] ?? .max) }
    }

    /// Member uuids in position order, by playlist uuid (no `EpisodeFilter` needed).
    func positionedEpisodeUuids(forPlaylistUuid playlistUuid: String) -> [String] {
        var uuids = [String]()
        dbQueue.read { db in
            do {
                let rs = try db.executeQuery("SELECT episodeUuid FROM \(DataManager.playlistEpisodeTableName) WHERE playlist_uuid = ? ORDER BY episodePosition ASC", values: [playlistUuid])
                while rs.next() {
                    uuids.append(DBUtils.nonNilStringFromColumn(resultSet: rs, columnName: "episodeUuid"))
                }
            } catch {
                FileLog.shared.addMessage("DataManager.positionedEpisodeUuids(forPlaylistUuid:) error: \(error)")
            }
        }
        return uuids
    }

    /// Several episodes in one query (chunked), keyed by uuid. Replaces `findEpisode(uuid:)` in a loop.
    func findEpisodes(uuids: [String]) -> [String: Episode] {
        guard !uuids.isEmpty else { return [:] }
        var result = [String: Episode](minimumCapacity: uuids.count)
        var start = 0
        while start < uuids.count {
            let chunk = Array(uuids[start ..< min(start + 500, uuids.count)])
            start += 500
            let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
            for episode in findEpisodesWhere(customWhere: "uuid IN (\(placeholders))", arguments: chunk) where result[episode.uuid] == nil {
                result[episode.uuid] = episode
            }
        }
        return result
    }

    /// The episodes for `uuids`, in that order (missing ones dropped) — one query.
    func findEpisodes(inOrder uuids: [String]) -> [Episode] {
        let found = findEpisodes(uuids: uuids)
        return uuids.compactMap { found[$0] }
    }

    /// How many unarchived, unfinished members each of the given playlists holds — one grouped query.
    func unfinishedEpisodeCounts(inPlaylistUuids playlistUuids: [String]) -> [String: Int] {
        guard !playlistUuids.isEmpty else { return [:] }
        var counts = [String: Int]()
        dbQueue.read { db in
            do {
                let placeholders = playlistUuids.map { _ in "?" }.joined(separator: ",")
                let query = """
                SELECT pe.playlist_uuid AS playlistUuid, COUNT(DISTINCT pe.episodeUuid) AS total
                FROM \(DataManager.playlistEpisodeTableName) pe
                JOIN \(DataManager.episodeTableName) e ON e.uuid = pe.episodeUuid
                WHERE pe.playlist_uuid IN (\(placeholders)) AND e.playingStatus != \(PlayingStatus.completed.rawValue) AND e.archived = 0
                GROUP BY pe.playlist_uuid
                """
                let rs = try db.executeQuery(query, values: playlistUuids)
                while rs.next() {
                    counts[DBUtils.nonNilStringFromColumn(resultSet: rs, columnName: "playlistUuid")] = rs.long(forColumn: "total")
                }
            } catch {
                FileLog.shared.addMessage("DataManager.unfinishedEpisodeCounts error: \(error)")
            }
        }
        return counts
    }

    /// Episode uuids matching a WHERE clause (which may end in ORDER BY) — one column, no row hydration.
    func episodeUuids(where customWhere: String, arguments: [Any]?) -> [String] {
        var uuids = [String]()
        dbQueue.read { db in
            do {
                let rs = try db.executeQuery("SELECT uuid FROM \(DataManager.episodeTableName) WHERE \(customWhere)", values: arguments)
                while rs.next() {
                    uuids.append(DBUtils.nonNilStringFromColumn(resultSet: rs, columnName: "uuid"))
                }
            } catch {
                FileLog.shared.addMessage("DataManager.episodeUuids(where:) error: \(error)")
            }
        }
        return uuids
    }

    /// How many position rows each of the given playlists holds — one grouped query.
    func playlistRowCounts(forPlaylistUuids playlistUuids: [String]) -> [String: Int] {
        guard !playlistUuids.isEmpty else { return [:] }
        var counts = [String: Int]()
        dbQueue.read { db in
            do {
                let placeholders = playlistUuids.map { _ in "?" }.joined(separator: ",")
                let rs = try db.executeQuery("SELECT playlist_uuid AS playlistUuid, COUNT(*) AS total FROM \(DataManager.playlistEpisodeTableName) WHERE playlist_uuid IN (\(placeholders)) GROUP BY playlist_uuid", values: playlistUuids)
                while rs.next() {
                    counts[DBUtils.nonNilStringFromColumn(resultSet: rs, columnName: "playlistUuid")] = rs.long(forColumn: "total")
                }
            } catch {
                FileLog.shared.addMessage("DataManager.playlistRowCounts error: \(error)")
            }
        }
        return counts
    }

    /// The uuids a full-row episode query (e.g. one built by `PlaylistQueryBuilder`) would return,
    /// in the same order, without hydrating the rows.
    func episodeUuids(fromEpisodeQuery query: String, arguments: [Any]? = nil) -> [String] {
        var uuids = [String]()
        dbQueue.read { db in
            do {
                let rs = try db.executeQuery("SELECT uuid FROM (\(query))", values: arguments)
                while rs.next() {
                    uuids.append(DBUtils.nonNilStringFromColumn(resultSet: rs, columnName: "uuid"))
                }
            } catch {
                FileLog.shared.addMessage("DataManager.episodeUuids(fromEpisodeQuery:) error: \(error)")
            }
        }
        return uuids
    }
}
