import PocketCastsDataModel
import XCTest

@testable import podcasts

/// Fork: how a remote copy of a session lands on top of the local one. `lastUsed` is stamped on
/// every playback start, so a whole-record last-writer-wins let that stamp carry a stale copy of
/// the pins and settings over another device's newer edit; and a fetch could revert a local edit
/// still waiting to upload. The user-editable fields now travel as one group ordered by
/// `editedAt`, with `lastUsed` merged on its own.
final class SessionSyncMergeTests: XCTestCase {
    private var fileURL: URL!
    private var store: SessionStore!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("session-sync-merge-\(UUID().uuidString).json")
        store = SessionStore(fileURL: fileURL)
    }

    override func tearDown() {
        store = nil
        try? FileManager.default.removeItem(at: fileURL)
        fileURL = nil
        super.tearDown()
    }

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Session.merging

    func testLastUsedOnlyRemoteDoesNotRevertNewerLocalPins() {
        let local = Session(uuid: "s", feeder: .allPodcasts, lastUsed: t0, pinnedEpisodeUuids: ["new-pin"], editedAt: t0.addingTimeInterval(100))
        let remote = Session(uuid: "s", feeder: .allPodcasts, lastUsed: t0.addingTimeInterval(500), pinnedEpisodeUuids: [], editedAt: t0)

        let merged = Session.merging(local: local, remote: remote, localHasPendingChange: false)

        XCTAssertEqual(merged.pinnedEpisodeUuids, ["new-pin"], "a recency stamp must not carry stale pins over a newer edit")
        XCTAssertEqual(merged.lastUsed, t0.addingTimeInterval(500), "lastUsed takes the later of the two")
        XCTAssertEqual(merged.editedAt, t0.addingTimeInterval(100))
    }

    func testNewerRemoteEditWinsButKeepsLaterLocalLastUsed() {
        let local = Session(uuid: "s", feeder: .allPodcasts, lastUsed: t0.addingTimeInterval(900), lineupSort: nil, editedAt: t0)
        let remote = Session(uuid: "s", feeder: .allPodcasts, lastUsed: t0, lineupSort: EpisodeOrder.oldestToNewest.rawValue, editedAt: t0.addingTimeInterval(10))

        let merged = Session.merging(local: local, remote: remote, localHasPendingChange: true)

        XCTAssertEqual(merged.lineupSort, EpisodeOrder.oldestToNewest.rawValue)
        XCTAssertEqual(merged.lastUsed, t0.addingTimeInterval(900))
    }

    /// Records from builds without `editedAt` can't be ordered: the remote wins as before, unless a
    /// local change is waiting to upload (it is about to win on the server anyway).
    func testUnstampedRemoteWinsUnlessLocalChangeIsPending() {
        let local = Session(uuid: "s", feeder: .allPodcasts, autoFill: false, editedAt: t0)
        let remote = Session(uuid: "s", feeder: .allPodcasts, autoFill: true)

        XCTAssertTrue(Session.merging(local: local, remote: remote, localHasPendingChange: false).autoFill)
        XCTAssertFalse(Session.merging(local: local, remote: remote, localHasPendingChange: true).autoFill)
        XCTAssertEqual(Session.merging(local: nil, remote: remote, localHasPendingChange: true), remote)
    }

    // MARK: - editedAt stamping

    func testMarkUsedDoesNotBumpEditedAtButPinDoes() throws {
        store.upsert(Session(uuid: "s", storePlaylistUuid: "store-s", feeder: .podcast(uuid: "p")))
        let created = try XCTUnwrap(store.session(uuid: "s")?.editedAt, "a new local row is stamped")

        store.markUsed(playbackUuid: "store-s")
        let used = try XCTUnwrap(store.session(uuid: "s"))
        XCTAssertNotNil(used.lastUsed)
        XCTAssertEqual(used.editedAt, created, "a lastUsed-only change keeps the edit stamp")

        store.pin(episodeUuids: ["e1"], for: "s")
        let pinned = try XCTUnwrap(store.session(uuid: "s"))
        XCTAssertEqual(pinned.pinnedEpisodeUuids, ["e1"])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(pinned.editedAt), created)
        XCTAssertNotEqual(pinned.editedAt, created)
    }

    func testRemoteApplyNeverStampsAndMergesAgainstLiveRow() throws {
        store.upsert(Session(uuid: "s", feeder: .allPodcasts, pinnedEpisodeUuids: ["mine"]))
        let localEdit = try XCTUnwrap(store.session(uuid: "s")?.editedAt)

        let stale = Session(uuid: "s", feeder: .allPodcasts, lastUsed: t0, pinnedEpisodeUuids: [], editedAt: localEdit.addingTimeInterval(-60))
        let stored = try XCTUnwrap(store.applyRemoteMerge(stale, localHasPendingChange: false))

        XCTAssertEqual(stored.pinnedEpisodeUuids, ["mine"])
        XCTAssertEqual(stored.lastUsed, t0)
        XCTAssertEqual(stored.editedAt, localEdit, "remote applies don't stamp")
        XCTAssertNotEqual(stored, stale, "the caller sees it holds something the remote lacks")
        XCTAssertNil(store.applyRemoteMerge(Session(uuid: "gone", feeder: .allPodcasts), localHasPendingChange: true, onlyIfPresent: true))
        XCTAssertNil(store.session(uuid: "gone"))
    }

    func testUnpinAndSetAutoFillMutateTheLiveRow() throws {
        store.upsert(Session(uuid: "s", feeder: .allPodcasts, pinnedEpisodeUuids: ["a", "b"]))
        store.unpin(episodeUuids: ["a"], for: "s")
        store.setAutoFill(false, for: "s")
        store.setAutoFill(false, for: "missing")

        let session = try XCTUnwrap(store.session(uuid: "s"))
        XCTAssertEqual(session.pinnedEpisodeUuids, ["b"])
        XCTAssertFalse(session.autoFill)
        XCTAssertNil(store.session(uuid: "missing"), "per-field mutators never create a row")
    }

    // MARK: - Compatibility

    func testEditedAtAndTombstonesRoundTripAndDecodeWhenAbsent() throws {
        store.upsert(Session(uuid: "s", storePlaylistUuid: "store-s", feeder: .none))
        store.delete(sessionUuid: "s")
        store.upsert(Session(uuid: "t", feeder: .allPodcasts))
        store.flushPendingWrites() // saves are coalesced and written in the background

        let reloaded = SessionStore(fileURL: fileURL)
        XCTAssertTrue(reloaded.isStoreTombstoned("store-s"))
        XCTAssertNotNil(reloaded.session(uuid: "t")?.editedAt)

        // An older build's document: no editedAt, no tombstones.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(Session(uuid: "old", feeder: .allPodcasts))) as? [String: Any])
        json.removeValue(forKey: "editedAt")
        try JSONSerialization.data(withJSONObject: ["sessions": [json]]).write(to: fileURL)
        let old = SessionStore(fileURL: fileURL)
        XCTAssertEqual(old.sessions.map(\.uuid), ["old"])
        XCTAssertNil(old.session(uuid: "old")?.editedAt)
        XCTAssertFalse(old.isStoreTombstoned("store-s"))
    }

    // MARK: - Tombstoned stores

    func testDeletingASessionTombstonesItsStoreUntilOwnedAgain() {
        store.upsert(Session(uuid: "a", storePlaylistUuid: "shared", feeder: .podcast(uuid: "p")))
        store.upsert(Session(uuid: "b", storePlaylistUuid: "shared", feeder: .none))

        store.delete(sessionUuid: "b")
        XCTAssertFalse(store.isStoreTombstoned("shared"), "still owned by another session")

        store.applyRemoteDelete(sessionUuid: "a")
        XCTAssertTrue(store.isStoreTombstoned("shared"))

        store.applyRemoteUpsert(Session(uuid: "c", storePlaylistUuid: "shared", feeder: .none))
        XCTAssertFalse(store.isStoreTombstoned("shared"))
    }

    func testStoreLookupPrefersTheRealRecordOverAnAdoptedManualOne() {
        store.upsert(Session(uuid: "adopted", storePlaylistUuid: "S", feeder: .none))
        store.upsert(Session(uuid: "real", storePlaylistUuid: "S", feeder: .podcast(uuid: "p")))
        XCTAssertEqual(store.session(forStore: "S")?.uuid, "real")
    }
}

/// Fork: the merges that run against the real store and database.
final class SessionDedupeAndHealTests: DBTestCase {

    override func setUp() async throws {
        try await super.setUp()
        clearSessions()
    }

    override func tearDown() async throws {
        clearSessions()
        try await super.tearDown()
    }

    private func clearSessions() {
        for session in SessionStore.shared.sessions {
            SessionStore.shared.delete(sessionUuid: session.uuid)
        }
    }

    private func makeManualPlaylist() -> EpisodeFilter {
        let playlist = PlaylistManager.createNewPlaylist()
        playlist.playlistName = "Dedupe test"
        playlist.manual = true
        dataManager.save(playlist: playlist)
        return playlist
    }

    private func makeEpisode() -> Episode {
        let episode = Episode()
        episode.uuid = UUID().uuidString
        episode.podcastUuid = podcast.uuid
        episode.podcast_id = podcast.id
        episode.addedDate = Date()
        episode.playingStatus = PlayingStatus.notPlayed.rawValue
        dataManager.save(episode: episode)
        return episode
    }

    /// Another device's podcast session store arrived through playlist sync first and was adopted
    /// as a manual session; then the real record lands. They merge: the real record wins, pins
    /// union, and the shared playlist survives.
    func testAdoptedManualSessionMergesIntoTheRealRecordForTheSameStore() throws {
        let playlist = makeManualPlaylist()
        let episode = makeEpisode()
        XCTAssertTrue(dataManager.add(episodes: [episode], to: playlist))
        let adopted = try XCTUnwrap(SessionManager.shared.findOrCreateSession(forManualPlaylist: playlist))
        SessionStore.shared.pin(episodeUuids: [episode.uuid], for: adopted.uuid)
        let feeder = SessionFeeder.podcast(uuid: podcast.uuid)
        let real = Session(uuid: try XCTUnwrap(feeder.canonicalSessionUuid), storePlaylistUuid: playlist.uuid, feeder: feeder, pinnedEpisodeUuids: ["other-pin"])
        SessionStore.shared.applyRemoteUpsert(real)

        SessionManager.shared.dedupeSessionsByIdentity()

        let remaining = SessionStore.shared.sessions.filter { $0.storePlaylistUuid == playlist.uuid }
        XCTAssertEqual(remaining.map(\.uuid), [real.uuid])
        XCTAssertEqual(Set(remaining.first?.pinnedEpisodeUuids ?? []), ["other-pin", episode.uuid])
        let stored = try XCTUnwrap(dataManager.findPlaylist(uuid: playlist.uuid))
        XCTAssertFalse(stored.wasDeleted)
        XCTAssertEqual(dataManager.positionedEpisodeUuids(for: stored), [episode.uuid])
        XCTAssertFalse(SessionStore.shared.isStoreTombstoned(playlist.uuid))
    }

    /// The winner's store hasn't synced in yet: nothing can move, so the loser (and its lineup)
    /// must survive until a later run.
    func testDuplicateIsKeptWhileTheWinnersStoreIsMissing() throws {
        let loserStore = makeManualPlaylist()
        let episode = makeEpisode()
        XCTAssertTrue(dataManager.add(episodes: [episode], to: loserStore))
        let feeder = SessionFeeder.podcast(uuid: podcast.uuid)
        let canonical = try XCTUnwrap(feeder.canonicalSessionUuid)
        SessionStore.shared.upsert(Session(uuid: canonical, storePlaylistUuid: "not-synced-yet-\(UUID().uuidString)", feeder: feeder))
        let loser = Session(uuid: "0-older-random-uuid", storePlaylistUuid: loserStore.uuid, feeder: feeder)
        SessionStore.shared.upsert(loser)

        SessionManager.shared.dedupeSessionsByIdentity()

        XCTAssertNotNil(SessionStore.shared.session(uuid: loser.uuid), "the loser waits for the winner's store")
        let stored = try XCTUnwrap(dataManager.findPlaylist(uuid: loserStore.uuid))
        XCTAssertFalse(stored.wasDeleted)
        XCTAssertEqual(dataManager.positionedEpisodeUuids(for: stored), [episode.uuid])
    }

    func testAdoptionSkipsTheStoreOfADeletedSession() {
        let playlist = makeManualPlaylist()
        SessionManager.shared.adoptManualPlaylists()
        let adopted = SessionStore.shared.session(forStore: playlist.uuid)
        XCTAssertNotNil(adopted)

        SessionStore.shared.applyRemoteDelete(sessionUuid: adopted?.uuid ?? "")
        SessionManager.shared.adoptManualPlaylists()

        XCTAssertNil(SessionStore.shared.session(forStore: playlist.uuid), "a deleted session isn't resurrected from its surviving playlist")
    }

    /// A store that isn't found may just not have synced yet; a just-edited record's store certainly
    /// may still be on its way, so it is never healed away.
    func testHealKeepsARecentlyEditedSessionWhoseStoreIsNotFound() {
        let session = Session(uuid: UUID().uuidString, storePlaylistUuid: "not-synced-\(UUID().uuidString)", feeder: .none)
        SessionStore.shared.upsert(session)

        SessionManager.shared.healSessions()

        XCTAssertNotNil(SessionStore.shared.session(uuid: session.uuid))
    }

    func testHealRemovesASessionWhoseStoreIsMarkedDeleted() throws {
        let playlist = makeManualPlaylist()
        let session = try XCTUnwrap(SessionManager.shared.findOrCreateSession(forManualPlaylist: playlist))
        playlist.wasDeleted = true
        dataManager.save(playlist: playlist)

        SessionManager.shared.healSessions()

        XCTAssertNil(SessionStore.shared.session(uuid: session.uuid))
    }
}
