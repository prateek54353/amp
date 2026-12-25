import XCTest
@testable import Amp

final class LastFMScrobblerTests: XCTestCase {
    func testThirtySecondTrackIsBelowMinimumLength() {
        XCTAssertFalse(LastFMScrobbler.shouldScrobble(durationMs: 30_000, listenedMs: 60_000))
        XCTAssertFalse(LastFMScrobbler.shouldScrobble(durationMs: 29_999, listenedMs: 60_000))
    }

    func testTrackLongerThanThirtySecondsUsesHalfDuration() {
        XCTAssertFalse(LastFMScrobbler.shouldScrobble(durationMs: 30_001, listenedMs: 14_999))
        XCTAssertTrue(LastFMScrobbler.shouldScrobble(durationMs: 30_001, listenedMs: 15_000))
    }

    func testLongTrackCapsThresholdAtFourMinutes() {
        XCTAssertFalse(LastFMScrobbler.shouldScrobble(durationMs: 900_000, listenedMs: 239_999))
        XCTAssertTrue(LastFMScrobbler.shouldScrobble(durationMs: 900_000, listenedMs: 240_000))
    }

    func testShortTracksAreNotScrobbled() {
        XCTAssertFalse(LastFMScrobbler.shouldScrobble(durationMs: 29_999, listenedMs: 60_000))
    }

    func testMediumTrackUsesHalfDuration() {
        XCTAssertEqual(LastFMScrobbler.scrobbleThreshold(durationMs: 120_000), 60_000)
        XCTAssertTrue(LastFMScrobbler.shouldScrobble(durationMs: 120_000, listenedMs: 60_000))
    }
}
