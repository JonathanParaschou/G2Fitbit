import Foundation
import XCTest
@testable import AirHUDCore

final class WorkoutTests: XCTestCase {
    let base = Date(timeIntervalSince1970: 1_000)
    func testPauseResumeAndFinishExcludePausedTime() {
        var workout = WorkoutSession(now: base)
        workout.pause(at: base.addingTimeInterval(10))
        XCTAssertEqual(workout.elapsed(at: base.addingTimeInterval(100)), 10)
        workout.resume(at: base.addingTimeInterval(100))
        workout.finish(at: base.addingTimeInterval(120))
        XCTAssertEqual(workout.activeSeconds, 30)
        XCTAssertEqual(workout.state, .finished)
        workout.resume(at: base.addingTimeInterval(200))
        XCTAssertEqual(workout.elapsed(at: base.addingTimeInterval(300)), 30)
    }
    func testZoneTimingDoesNotFillDisconnectedGapOrPause() {
        var workout = WorkoutSession(now: base, maximumHeartRate: 200)
        workout.ingest(bpm: 130, at: base)
        workout.ingest(bpm: 150, at: base.addingTimeInterval(1))
        workout.ingest(bpm: 160, at: base.addingTimeInterval(20))
        XCTAssertEqual(workout.zoneSeconds[2], 1)
        XCTAssertEqual(workout.zoneSeconds.reduce(0, +), 1)
        workout.pause(at: base.addingTimeInterval(21))
        workout.ingest(bpm: 200, at: base.addingTimeInterval(25))
        workout.resume(at: base.addingTimeInterval(30))
        workout.ingest(bpm: 120, at: base.addingTimeInterval(31))
        XCTAssertEqual(workout.sampleCount, 4)
        XCTAssertEqual(workout.peakHeartRate, 160)
        XCTAssertEqual(workout.averageHeartRate, 140)
        XCTAssertEqual(workout.zoneSeconds.reduce(0, +), 1)
    }
    func testCheckpointAndRecoveryNeverCountTimeWhileTerminated() throws {
        var workout = WorkoutSession(now: base, isDemo: true)
        workout.checkpoint(at: base.addingTimeInterval(10))
        let data = try JSONEncoder().encode(workout)
        var recovered = try JSONDecoder().decode(WorkoutSession.self, from: data)
        recovered.recoverAfterRelaunch()
        XCTAssertEqual(recovered.state, .paused)
        XCTAssertEqual(recovered.elapsed(at: base.addingTimeInterval(1000)), 10)
        XCTAssertTrue(recovered.isDemo)
    }
    func testDuplicateAndOutOfOrderSamplesAreIgnored() {
        var workout = WorkoutSession(now: base)
        workout.ingest(bpm: 100, at: base)
        workout.ingest(bpm: 200, at: base)
        workout.ingest(bpm: 250, at: base.addingTimeInterval(-1))
        XCTAssertEqual(workout.sampleCount, 1)
        XCTAssertEqual(workout.peakHeartRate, 100)
    }
    func testPausedDistanceAndStepsAreIgnored() {
        var workout = WorkoutSession(now: base)
        workout.addDistance(10, at: base)
        workout.addDistance(.nan, at: base)
        workout.addSteps(10, at: base)
        workout.pause(at: base)
        workout.addDistance(100, at: base)
        workout.addSteps(100, at: base)
        XCTAssertEqual(workout.distanceMeters, 10)
        XCTAssertEqual(workout.phoneSteps, 10)
    }
    func testGPSRejectsBadFixesAndTeleports() {
        var tracker = DistanceTracker()
        func fix(_ latitude: Double, accuracy: Double = 5, seconds: Double) -> GPSFix {
            GPSFix(latitude: latitude, longitude: 0, accuracy: accuracy, timestamp: base.addingTimeInterval(seconds))
        }
        XCTAssertEqual(tracker.ingest(fix(0, seconds: 0), now: base), 0)
        XCTAssertEqual(tracker.ingest(fix(10, seconds: 1), now: base.addingTimeInterval(1)), 0)
        let valid = tracker.ingest(fix(0.0001, seconds: 2), now: base.addingTimeInterval(2))
        XCTAssertEqual(valid, 11.1195, accuracy: 0.1)
        XCTAssertEqual(tracker.ingest(fix(0.0002, accuracy: 100, seconds: 3), now: base.addingTimeInterval(3)), 0)
        XCTAssertEqual(tracker.ingest(fix(0.0002, seconds: 4), now: base.addingTimeInterval(100)), 0)
    }
    func testGPSSuspensionGapDoesNotAddStraightLineDistance() {
        var tracker = DistanceTracker()
        _ = tracker.ingest(GPSFix(latitude: 0, longitude: 0, accuracy: 5, timestamp: base), now: base)
        let later = base.addingTimeInterval(60)
        XCTAssertEqual(tracker.ingest(GPSFix(latitude: 0.001, longitude: 0, accuracy: 5, timestamp: later), now: later), 0)
    }
    func testStaleHUDHidesOldBPMAndDemoIsLabeled() {
        let workout = WorkoutSession(now: base, isDemo: true)
        let text = HUDFormatter.text(session: workout, bpm: 150, fresh: false, elapsed: 30, maximum: 185, page: .live, miles: false)
        XCTAssertTrue(text.contains("DEMO"))
        XCTAssertTrue(text.contains("HR SIGNAL LOST"))
        XCTAssertFalse(text.contains("150 BPM"))
        XCTAssertEqual(HUDFormatter.pace(seconds: 300, meters: 1000), "05:00")
        XCTAssertEqual(HUDFormatter.pace(seconds: 300, meters: 0), "--:--")
    }
}
