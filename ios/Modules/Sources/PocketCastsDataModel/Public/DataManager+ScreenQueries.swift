import Foundation
import PocketCastsUtils

/// Fork: queries behind list screens that used to answer the same question with one lookup per row.
public extension DataManager {
    /// The podcasts of a playlist's members, each once, in the order the playlist first reaches
    /// them (by position) — one grouped query. `limit` caps how many come back. Replaces walking
    /// the members with a `findEpisode(uuid:)` each until enough distinct podcasts turned up.
    func distinctPodcastUuids(inPlaylistUuid playlistUuid: String, limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        var uuids = [String]()
        dbQueue.read { db in
            do {
                let query = """
                SELECT e.podcastUuid AS podcastUuid, MIN(pe.episodePosition) AS firstPosition
                FROM \(DataManager.playlistEpisodeTableName) pe
                JOIN \(DataManager.episodeTableName) e ON e.uuid = pe.episodeUuid
                WHERE pe.playlist_uuid = ?
                GROUP BY e.podcastUuid
                ORDER BY firstPosition ASC
                LIMIT \(limit)
                """
                let rs = try db.executeQuery(query, values: [playlistUuid])
                while rs.next() {
                    uuids.append(DBUtils.nonNilStringFromColumn(resultSet: rs, columnName: "podcastUuid"))
                }
            } catch {
                FileLog.shared.addMessage("DataManager.distinctPodcastUuids(inPlaylistUuid:) error: \(error)")
            }
        }
        return uuids
    }
}
