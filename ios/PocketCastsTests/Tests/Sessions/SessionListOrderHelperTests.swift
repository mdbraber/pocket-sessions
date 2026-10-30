import PocketCastsDataModel
import XCTest

@testable import podcasts

/// Fork: the pure order helpers behind the Queue tab and CarPlay — where a session resumes, the
/// order its lineup actually plays in, and merging a searched (partial) session-list drag into
/// the full manual order.
final class SessionListOrderHelperTests: XCTestCase {

    private func episodes(_ uuids: [String]) -> [BaseEpisode] {
        uuids.map { uuid in
            let episode = Episode()
            episode.uuid = uuid
            return episode
        }
    }

    // MARK: - resumeEpisode

    func testResumeEpisodeIsLastPlayedWhenStillRemaining() {
        let remaining = episodes(["a", "b", "c"])
        XCTAssertEqual(SessionListRows.resumeEpisode(in: remaining, lastPlayedUuid: "b")?.uuid, "b")
    }

    func testResumeEpisodeFallsBackToFirstUnfinished() {
        let remaining = episodes(["a", "b"])
        XCTAssertEqual(SessionListRows.resumeEpisode(in: remaining, lastPlayedUuid: "gone")?.uuid, "a")
        XCTAssertEqual(SessionListRows.resumeEpisode(in: remaining, lastPlayedUuid: nil)?.uuid, "a")
    }

    func testResumeEpisodeOfEmptyLineupIsNil() {
        XCTAssertNil(SessionListRows.resumeEpisode(in: [], lastPlayedUuid: "a"))
    }

    // MARK: - playOrder

    func testPlayOrderStartsAtResumeAndWraps() {
        let order = SessionListRows.playOrder(of: episodes(["a", "b", "c", "d"]), startingAt: "c")
        XCTAssertEqual(order.map(\.uuid), ["c", "d", "a", "b"])
    }

    func testPlayOrderWithoutStartKeepsLineupOrder() {
        let lineup = episodes(["a", "b", "c"])
        XCTAssertEqual(SessionListRows.playOrder(of: lineup, startingAt: nil).map(\.uuid), ["a", "b", "c"])
        XCTAssertEqual(SessionListRows.playOrder(of: lineup, startingAt: "missing").map(\.uuid), ["a", "b", "c"])
    }

    // MARK: - mergingVisibleOrder

    func testMergeKeepsHiddenSessionsInTheirSlots() {
        // Full manual order a b c d e; a search shows b, d, e and the user drags e above b.
        let merged = SessionListRows.mergingVisibleOrder(["e", "b", "d"], into: ["a", "b", "c", "d", "e"])
        XCTAssertEqual(merged, ["a", "e", "c", "b", "d"])
    }

    func testMergeDropsUuidsNotInTheFullOrder() {
        // The pinned Up Next row isn't a session.
        let merged = SessionListRows.mergingVisibleOrder(["up-next", "c", "a", "b"], into: ["a", "b", "c"])
        XCTAssertEqual(merged, ["c", "a", "b"])
    }

    func testMergeWithEverythingVisibleIsTheVisibleOrder() {
        XCTAssertEqual(SessionListRows.mergingVisibleOrder(["b", "a"], into: ["a", "b"]), ["b", "a"])
    }
}
