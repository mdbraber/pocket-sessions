import PocketCastsDataModel
import XCTest

@testable import podcasts

/// Fork: your own adds and automatic adds land by different rules. Your adds follow Position in
/// Session (`insertMode`, including the After/Before Last Added chain, whose anchor they move);
/// automatic adds (auto-add, gathers, mirrors) land on top or at the bottom (`autoAddInsertMode`)
/// and never move the anchor, so they can't break a chain you're building.
final class SessionAutoAddPositionTests: DBTestCase {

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

    private func makeEpisodes(_ uuids: [String]) {
        let podcast = Podcast()
        podcast.uuid = UUID().uuidString
        podcast.subscribed = 1
        podcast.addedDate = Date()
        dataManager.save(podcast: podcast)
        for (index, uuid) in uuids.enumerated() {
            let episode = Episode()
            episode.uuid = uuid
            episode.podcastUuid = podcast.uuid
            episode.podcast_id = podcast.id
            episode.publishedDate = Date(timeIntervalSince1970: 1_700_000_000 + TimeInterval(index))
            episode.addedDate = Date()
            episode.playingStatus = PlayingStatus.notPlayed.rawValue
            dataManager.save(episode: episode)
        }
    }

    private func makeSession(insertMode: PlaylistInsertMode, autoAdd: PlaylistInsertMode) -> Session {
        makeEpisodes(["a", "b", "c", "x", "y", "z"])
        var session = SessionManager.shared.createSession(name: "Position test", feeder: .allPodcasts, seedEpisodeUuids: ["a", "b", "c"])
        session.insertMode = insertMode.rawValue
        session.autoAddInsertMode = autoAdd.rawValue
        SessionStore.shared.upsert(session)
        return session
    }

    private func order(_ session: Session) -> [String] {
        guard let store = SessionManager.shared.store(for: session) else { return [] }
        return DataManager.shared.positionedEpisodeUuids(for: store)
    }

    private func anchor(_ session: Session) -> String? {
        SessionStore.shared.session(uuid: session.uuid)?.lastInsertedUuid
    }

    func testAutomaticAddsDoNotBreakYourLastAddedChain() {
        let session = makeSession(insertMode: .afterLastInserted, autoAdd: .bottom)

        SessionManager.shared.addToLineup(episodeUuids: ["x"], session: session, pinning: true)
        XCTAssertEqual(order(session), ["x", "a", "b", "c"], "with no anchor yet, After Last Added starts at the top")
        XCTAssertEqual(anchor(session), "x")

        SessionManager.shared.addToLineup(episodeUuids: ["y"], session: session)
        XCTAssertEqual(order(session), ["x", "a", "b", "c", "y"], "an automatic add goes to the auto-add position")
        XCTAssertEqual(anchor(session), "x", "an automatic add leaves the anchor alone")

        SessionManager.shared.addToLineup(episodeUuids: ["z"], session: session, pinning: true)
        XCTAssertEqual(order(session), ["x", "z", "a", "b", "c", "y"], "your next add continues the chain after x")
        XCTAssertEqual(anchor(session), "z")
    }

    func testAutomaticAddsOnTopIgnoreTheAnchor() {
        let session = makeSession(insertMode: .beforeLastInserted, autoAdd: .top)

        SessionManager.shared.addToLineup(episodeUuids: ["x"], session: session, pinning: true)
        XCTAssertEqual(order(session), ["a", "b", "c", "x"], "with no anchor yet, Before Last Added starts at the bottom")

        SessionManager.shared.addToLineup(episodeUuids: ["y"], session: session)
        XCTAssertEqual(order(session), ["y", "a", "b", "c", "x"], "an automatic add goes on top, not before x")
        XCTAssertEqual(anchor(session), "x")
    }
}
