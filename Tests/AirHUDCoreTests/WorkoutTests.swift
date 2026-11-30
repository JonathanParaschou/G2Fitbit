import Foundation
import XCTest
@testable import AirHUDCore

final class WorkoutTests: XCTestCase {
    func testSyncedStepsUseActiveIntervalsAndIgnoreCoarseTotals() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let at: (TimeInterval) -> Date = { start.addingTimeInterval($0) }
        var workout = WorkoutSession(now: start, stepSource: .fitbit)
        workout.addSteps(100, at: at(5))
        workout.pause(at: at(40))
        workout.resume(at: at(60))
        workout.finish(at: at(90))
        let samples = [
            WorkoutStepSample(start: at(20), end: at(80), count: 60),
            WorkoutStepSample(start: at(40), end: at(60), count: 20),
            WorkoutStepSample(start: at(-300), end: at(300), count: 600),
        ]
        let intervals = workout.stepIntervals(at: at(180))
        XCTAssertEqual(intervals.map(\.duration), [40, 30])
        XCTAssertEqual(WorkoutStepSample.total(samples, during: intervals), 40)
        XCTAssertNil(WorkoutStepSample.total(Array(samples.dropFirst()), during: intervals))
        XCTAssertEqual(workout.phoneSteps, 0)
        workout.setFitbitSteps(40)
        let restored = try JSONDecoder().decode(WorkoutSession.self, from: JSONEncoder().encode(workout))
        XCTAssertEqual(restored.stepsSource, .fitbit)
        XCTAssertEqual(restored.steps, 40)
        XCTAssertEqual(restored.stepIntervals(at: at(180)), intervals)
    }

    func testSideHUDPreservesLegacyStepsAndCurrentZone() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        var workout = WorkoutSession(now: start, maximumHeartRate: 180)
        workout.ingest(bpm: 130, at: start)
        workout.ingest(bpm: 130, at: start.addingTimeInterval(4))
        workout.addSteps(12, at: start.addingTimeInterval(5))
        let encoded = try JSONEncoder().encode(workout)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy["stepSource"] = nil
        let restored = try JSONDecoder().decode(WorkoutSession.self, from: JSONSerialization.data(withJSONObject: legacy))
        let layout = HUDFormatter.layout(session: restored, bpm: 130, fresh: true, elapsed: 10,
                                         maximum: 180, page: .live, miles: false)
        XCTAssertEqual(restored.stepsSource, .phone)
        XCTAssertEqual(layout.upperLeft, HUDMetric("130", "BPM / Z3"))
        XCTAssertEqual(layout.lowerRight, HUDMetric("12", "LIVE STEPS"))
    }

    func testHUDLabelsDailyFitbitFallbackSeparatelyFromWorkoutSteps() {
        let start = Date(timeIntervalSince1970: 1_000)
        var workout = WorkoutSession(now: start, stepSource: .fitbit)
        func steps() -> HUDMetric? {
            HUDFormatter.layout(session: workout, bpm: nil, fresh: false, elapsed: 5, maximum: 185,
                                page: .live, miles: false, preferredSteps: .fitbit, fitbitToday: 2_000).lowerRight
        }
        XCTAssertEqual(steps(), HUDMetric("2000", "FITBIT TODAY"))
        workout.setFitbitSteps(22)
        XCTAssertEqual(steps(), HUDMetric("22", "SYNCED STEPS"))
        workout.finish(at: start.addingTimeInterval(5))
        XCTAssertEqual(steps(), HUDMetric("2000", "FITBIT TODAY"))
    }

    func testHUDReturnsToIdleAfterFinishingAndStaysInWorkoutWhenPaused() {
        let now = Date(timeIntervalSince1970: 1_000)
        func layout(_ workout: WorkoutSession?, page: HUDPage = .live) -> HUDLayout {
            HUDFormatter.layout(session: workout, bpm: 135, fresh: true, elapsed: 12, maximum: 185,
                                page: page, miles: false, preferredSteps: .fitbit, fitbitToday: 900, now: now)
        }
        let idle = layout(nil)
        XCTAssertEqual(idle.mode, .idle)
        XCTAssertNil(idle.upperLeft)
        XCTAssertNil(idle.upperRight)
        XCTAssertEqual(idle.lowerLeft, HUDMetric(now.formatted(.dateTime.hour().minute()), ""))
        XCTAssertEqual(idle.lowerRight, HUDMetric("900", "FITBIT TODAY"))
        var workout = WorkoutSession(now: now)
        XCTAssertEqual(layout(workout).mode, .workout)
        workout.pause(at: now.addingTimeInterval(12))
        XCTAssertEqual(layout(workout).lowerLeft, HUDMetric("00:12", "PAUSED"))
        XCTAssertEqual(layout(workout, page: .summary).mode, .workout)
        workout.finish(at: now.addingTimeInterval(17))
        XCTAssertEqual(layout(workout, page: .summary), idle)
    }

    func testGlassesHeartTrendUsesTheLastMinuteAndBreaksAcrossLostSignal() throws {
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        let trend = try XCTUnwrap(HUDHeartTrend(samples: [
            (now.addingTimeInterval(-61), 80),
            (now.addingTimeInterval(-14), 120),
            (now.addingTimeInterval(-12), 128),
            (now.addingTimeInterval(-1), 140),
            (now, 145),
        ], now: now))
        XCTAssertEqual(trend.segments.map(\.count), [2, 2])
        let first = try XCTUnwrap(trend.segments.first?.first)
        let last = try XCTUnwrap(trend.segments.last?.last)
        XCTAssertEqual(first.x, 46.0 / 60, accuracy: 0.001)
        XCTAssertEqual(last.x, 1)
        XCTAssertGreaterThan(last.y, first.y)
        let workout = WorkoutSession(now: now)
        func layout(_ page: HUDPage, _ workout: WorkoutSession?) -> HUDLayout {
            HUDFormatter.layout(session: workout, bpm: 145, fresh: true, elapsed: 0, maximum: 185,
                                page: page, miles: false, now: now, heartTrend: trend)
        }
        XCTAssertEqual(layout(.live, workout).upperLeft?.trend, trend)
        XCTAssertNil(layout(.summary, workout).upperLeft?.trend)
        XCTAssertNil(layout(.live, nil).upperLeft)
    }
    func testFinishedTreadmillDistancePersists() throws {
        var workout = WorkoutSession(now: base)
        workout.setTreadmillDistance(4_000)
        XCTAssertNil(workout.treadmillDistanceMeters)
        workout.addDistance(35, at: base.addingTimeInterval(10))
        workout.finish(at: base.addingTimeInterval(1_500))
        workout.setTreadmillDistance(.infinity)
        XCTAssertEqual(workout.recordedDistanceMeters, 35)
        workout.setTreadmillDistance(5_000)
        let restored = try JSONDecoder().decode(WorkoutSession.self, from: JSONEncoder().encode(workout))
        XCTAssertEqual(restored.distanceMeters, 35)
        XCTAssertEqual(restored.recordedDistanceMeters, 5_000)
    }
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
        var workout = WorkoutSession(now: base)
        workout.checkpoint(at: base.addingTimeInterval(10))
        let data = try JSONEncoder().encode(workout)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy["isDemo"] = true
        legacy["stepSource"] = "demo"
        var recovered = try JSONDecoder().decode(WorkoutSession.self, from: JSONSerialization.data(withJSONObject: legacy))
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
    func testTreadmillUsesSyncedStepsWithNoPaceOrDistance() {
        var workout = WorkoutSession(now: base, stepSource: .phone, environment: .treadmill)
        XCTAssertEqual(workout.stepsSource, .fitbit)
        workout.addSteps(40, at: base.addingTimeInterval(20))
        XCTAssertNil(workout.steps)
        workout.setFitbitSteps(32)
        for page in HUDPage.allCases {
            let layout = HUDFormatter.layout(session: workout, bpm: nil, fresh: false, elapsed: 30, maximum: 185,
                                             page: page, miles: true)
            XCTAssertNil(layout.upperRight)
            XCTAssertEqual(layout.lowerRight, HUDMetric("32", "SYNCED STEPS"))
            let text = HUDFormatter.text(session: workout, bpm: nil, fresh: false, elapsed: 30, maximum: 185,
                                         page: page, miles: true)
            XCTAssertFalse(text.contains("/mi"))
            XCTAssertFalse(text.contains("DIST"))
            XCTAssertTrue(text.contains("SYNCED STEPS 32"))
        }
    }

    func testGoogleHealthHistoryMergesMonitoringAndRespectsLocalDeletion() throws {
        var monitoring = WorkoutSession(now: base, environment: .treadmill)
        monitoring.ingest(bpm: 125, at: base.addingTimeInterval(5))
        monitoring.finish(at: base.addingTimeInterval(615))
        let synced = try XCTUnwrap(WorkoutLog(title: "Treadmill run", start: base.addingTimeInterval(8),
                                             end: base.addingTimeInterval(608), activeSeconds: 600,
                                             distanceMeters: 1609.344, googleHealthKey: "run"))
        let strength = try XCTUnwrap(WorkoutLog(title: "Strength training", start: base.addingTimeInterval(700),
                                                end: base.addingTimeInterval(1200), activeSeconds: 500,
                                                googleHealthKey: "strength"))
        let manual = try XCTUnwrap(WorkoutLog(title: "  Swim  ", start: base.addingTimeInterval(1400),
                                              end: base.addingTimeInterval(1800), activeSeconds: 400))
        let restored = try JSONDecoder().decode(WorkoutLog.self, from: JSONEncoder().encode(manual))
        let feed = [synced, strength, synced]
        let entries = WorkoutHistoryEntry.merge(monitoring: [monitoring], manual: [restored],
                                               googleHealth: feed, hiddenGoogleHealth: [])
        XCTAssertEqual(entries.map(\.title), ["Swim", "Strength training", "Treadmill run"])
        XCTAssertEqual(entries.last?.activeSeconds, 600)
        XCTAssertEqual(entries.last?.monitoring?.averageHeartRate, 125)
        XCTAssertNil(entries[1].monitoring)

        let remaining = WorkoutHistoryEntry.merge(monitoring: [], manual: [restored],
                                                  googleHealth: feed, hiddenGoogleHealth: ["run"])
        XCTAssertEqual(remaining.map(\.title), ["Swim", "Strength training"])
    }

    func testStaleHUDHidesOldBPM() {
        let workout = WorkoutSession(now: base)
        let text = HUDFormatter.text(session: workout, bpm: 150, fresh: false, elapsed: 30, maximum: 185, page: .live, miles: false)
        XCTAssertTrue(text.contains("HR SIGNAL LOST"))
        XCTAssertFalse(text.contains("150 BPM"))
        XCTAssertEqual(HUDFormatter.pace(seconds: 300, meters: 1000), "05:00")
        XCTAssertEqual(HUDFormatter.pace(seconds: 300, meters: 0), "--:--")
    }
}
