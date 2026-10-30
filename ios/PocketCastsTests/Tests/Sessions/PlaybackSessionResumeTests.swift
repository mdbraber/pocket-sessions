import PocketCastsDataModel
import XCTest

@testable import podcasts

/// Fork: the session advance/resume anchors playback relies on — `nextEpisode(after:excluding:)`,
/// used to pick the follow-up episode BEFORE the playing one is removed from its lineup, and
/// `resumeEpisode(excluding:)`, the shared "where does this session pick up" helper.
final class PlaybackSessionResumeTests: XCTestCase {
    private struct StubSource: PlaybackSessionEpisodeSource {
        let episodes: [BaseEpisode]
        func orderedEpisodes(for session: PlaybackSession) -> [BaseEpisode] { episodes }
    }

    private let session = PlaybackSession(type: .playlist, uuid: "resume-tests-store")
    private var a: Episode!, b: Episode!, c: Episode!, d: Episode!

    override func setUp() {
        super.setUp()
        a = makeEpisode("a")
        b = makeEpisode("b")
        c = makeEpisode("c")
        d = makeEpisode("d")
        PlaybackSession.episodeSource = StubSource(episodes: [a, b, c, d])
        clearPointer()
    }

    override func tearDown() {
        PlaybackSession.episodeSource = nil
        clearPointer()
        super.tearDown()
    }

    private func clearPointer() {
        Settings.playbackSession = nil
        Settings.playbackSessionPaused = false
        Settings.playbackSessionLastEpisodeUuid = nil
    }

    private func makeEpisode(_ uuid: String, played: Bool = false) -> Episode {
        let episode = Episode()
        episode.uuid = uuid
        episode.playingStatus = (played ? PlayingStatus.completed : .notPlayed).rawValue
        return episode
    }

    // MARK: - nextEpisode(after:excluding:)

    func testNextEpisodeSkipsExcludedEpisodes() {
        XCTAssertEqual(session.nextEpisode(after: "b", excluding: ["c"])?.uuid, "d")
    }

    func testNextEpisodeExcludingEverythingAfterWrapsToEarlierEpisodes() {
        XCTAssertEqual(session.nextEpisode(after: "c", excluding: ["d"])?.uuid, "a")
    }

    func testNextEpisodeIsNilWhenOnlyExcludedEpisodesRemain() {
        PlaybackSession.episodeSource = StubSource(episodes: [a, b])
        XCTAssertNil(session.nextEpisode(after: "a", excluding: ["b"]))
    }

    func testRemovedAnchorRestartsFromTopWhichIsWhyNextIsPickedBeforeRemoval() {
        // The lineup no longer holds "b": the anchor is lost and the search starts over.
        PlaybackSession.episodeSource = StubSource(episodes: [a, c, d])
        XCTAssertEqual(session.nextEpisode(after: "b")?.uuid, "a")
    }

    // MARK: - resumeEpisode(excluding:)

    func testResumeHonoursStoredResumePointOfActiveSession() {
        Settings.playbackSession = session
        Settings.playbackSessionPaused = true
        Settings.playbackSessionLastEpisodeUuid = "c"
        XCTAssertEqual(session.resumeEpisode()?.uuid, "c")
    }

    func testResumeIgnoresResumePointOfAnotherSession() {
        Settings.playbackSession = PlaybackSession(type: .playlist, uuid: "other")
        Settings.playbackSessionLastEpisodeUuid = "c"
        XCTAssertEqual(session.resumeEpisode()?.uuid, "a")
    }

    func testResumeAfterFinishedResumePointMovesToTheNextOne() {
        c.playingStatus = PlayingStatus.completed.rawValue
        Settings.playbackSession = session
        Settings.playbackSessionLastEpisodeUuid = "c"
        XCTAssertEqual(session.resumeEpisode()?.uuid, "d")
    }

    func testResumeExcludingTheResumePointMovesToTheNextOne() {
        Settings.playbackSession = session
        Settings.playbackSessionLastEpisodeUuid = "c"
        XCTAssertEqual(session.resumeEpisode(excluding: "c")?.uuid, "d")
    }

    func testResumeWithoutResumePointStartsAtFirstUnfinished() {
        a.playingStatus = PlayingStatus.completed.rawValue
        Settings.playbackSession = session
        XCTAssertEqual(session.resumeEpisode()?.uuid, "b")
    }

    // MARK: - Framing settings

    func testClearingFramingAlsoResetsQueuedFlag() {
        Settings.playbackSessionFramedEpisode = (session.uuid, "a")
        Settings.playbackSessionFramedEpisodeQueued = true
        XCTAssertEqual(Settings.playbackSessionFramedEpisode?.episodeUuid, "a")
        XCTAssertTrue(Settings.playbackSessionFramedEpisodeQueued)

        Settings.playbackSessionFramedEpisode = nil
        XCTAssertNil(Settings.playbackSessionFramedEpisode)
        XCTAssertFalse(Settings.playbackSessionFramedEpisodeQueued)
    }
}
