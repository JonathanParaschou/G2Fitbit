import Foundation

public enum WorkoutState: String, Codable { case running, paused, finished }
public enum WorkoutEnvironment: String, Codable { case treadmill, outdoor }
public enum WorkoutStepSource: String, Codable, CaseIterable {
    case fitbit, phone, demo

    public var label: String {
        switch self {
        case .fitbit: return "Fitbit sync"
        case .phone: return "iPhone"
        case .demo: return "Simulated"
        }
    }
}

public struct WorkoutStepSample {
    public let start: Date
    public let end: Date
    public let count: Double

    public init(start: Date, end: Date, count: Double) {
        self.start = start
        self.end = end
        self.count = count
    }

    public static func total(_ samples: [Self], during intervals: [DateInterval]) -> Int? {
        var total: Double?
        for sample in samples where sample.count.isFinite && sample.count >= 0 {
            let duration = sample.end.timeIntervalSince(sample.start)
            guard duration >= 0 else { continue }
            if duration == 0 {
                if intervals.contains(where: { $0.start <= sample.start && sample.start < $0.end }) {
                    total = (total ?? 0) + sample.count
                }
                continue
            }
            let overlap = intervals.reduce(0.0) { seconds, interval in
                seconds + max(0, min(sample.end, interval.end).timeIntervalSince(max(sample.start, interval.start)))
            }
            guard overlap > 0 else { continue }
            // Estimate a boundary minute from its overlap. Coarse totals can't
            // be attributed to a workout unless their entire window is inside it.
            guard duration <= 300 || overlap >= duration else { continue }
            total = (total ?? 0) + sample.count * min(1, overlap / duration)
        }
        return total.flatMap { Int(exactly: $0.rounded()) }
    }
}

public struct WorkoutSession: Codable, Identifiable {
    public let id: UUID
    public let startedAt: Date
    public let isDemo: Bool // Retained for workouts saved by earlier builds.
    public let maximumHeartRate: Int
    public let environment: WorkoutEnvironment?
    public private(set) var state: WorkoutState = .running
    public private(set) var endedAt: Date?
    public private(set) var activeSeconds: TimeInterval = 0
    public private(set) var sampleCount = 0
    public private(set) var heartRateSum: Int = 0
    public private(set) var minimumHeartRate: Int?
    public private(set) var peakHeartRate: Int?
    public private(set) var zoneSeconds = Array(repeating: 0.0, count: 6)
    public private(set) var distanceMeters: Double = 0
    public private(set) var treadmillDistanceMeters: Double?
    public private(set) var syncedTreadmill: FitbitRun?
    public private(set) var phoneSteps = 0
    public private(set) var lastUpdatedAt: Date
    public private(set) var fitbitSteps: Int?
    private var stepSource: WorkoutStepSource?
    private var completedStepIntervals: [DateInterval]?
    private var stepIntervalStart: Date?
    private var runningSince: Date?
    private var previousSampleAt: Date?
    private var previousZone: HeartRateZone?

    public init(now: Date = Date(), maximumHeartRate: Int = 185,
                stepSource: WorkoutStepSource = .phone, environment: WorkoutEnvironment? = nil) {
        id = UUID(); startedAt = now; lastUpdatedAt = now; runningSince = now
        isDemo = false
        self.maximumHeartRate = min(240, max(100, maximumHeartRate))
        self.environment = environment
        self.stepSource = environment == .treadmill ? .fitbit : stepSource == .demo ? .phone : stepSource
        if self.stepSource == .fitbit { stepIntervalStart = now }
    }

    public var stepsSource: WorkoutStepSource { stepSource ?? (isDemo ? .demo : .phone) }
    public var steps: Int? { stepsSource == .fitbit ? fitbitSteps : phoneSteps }
    public func stepIntervals(at now: Date) -> [DateInterval] {
        var intervals = completedStepIntervals ?? []
        if let start = stepIntervalStart, now > start { intervals.append(DateInterval(start: start, end: now)) }
        return intervals
    }
    private mutating func closeStepInterval(at end: Date) {
        completedStepIntervals = stepIntervals(at: end)
        stepIntervalStart = nil
    }
    public mutating func setFitbitSteps(_ count: Int?) {
        guard stepsSource == .fitbit else { return }
        fitbitSteps = count
    }
    public var averageHeartRate: Int? {
        sampleCount == 0 ? nil : Int((Double(heartRateSum) / Double(sampleCount)).rounded())
    }
    public func elapsed(at now: Date) -> TimeInterval {
        activeSeconds + (runningSince.map { max(0, now.timeIntervalSince($0)) } ?? 0)
    }
    public mutating func ingest(bpm: Int, at now: Date) {
        guard state == .running, (1...300).contains(bpm), now >= lastUpdatedAt else { return }
        if let last = previousSampleAt {
            let delta = now.timeIntervalSince(last)
            guard delta > 0 else { return }
            // Do not invent zone time during a disconnected/stale period.
            if delta <= 5, let zone = previousZone { zoneSeconds[zone.rawValue] += delta }
        }
        sampleCount += 1; heartRateSum += bpm
        minimumHeartRate = min(minimumHeartRate ?? bpm, bpm)
        peakHeartRate = max(peakHeartRate ?? bpm, bpm)
        previousSampleAt = now
        previousZone = HeartRateZone.zone(bpm: bpm, maximum: maximumHeartRate)
        lastUpdatedAt = now
    }
    public mutating func pause(at now: Date) {
        guard state == .running else { return }
        if stepsSource == .fitbit { closeStepInterval(at: now) }
        activeSeconds = elapsed(at: now); runningSince = nil
        state = .paused; lastUpdatedAt = now; resetSampleContinuity()
    }
    public mutating func resume(at now: Date) {
        guard state == .paused else { return }
        if stepsSource == .fitbit { stepIntervalStart = now }
        runningSince = now; state = .running; lastUpdatedAt = now
        resetSampleContinuity()
    }
    public mutating func finish(at now: Date) {
        guard state != .finished else { return }
        if state == .running { pause(at: now) }
        state = .finished; endedAt = now; lastUpdatedAt = now
    }
    public mutating func addDistance(_ meters: Double, at now: Date) {
        guard state == .running, meters.isFinite, meters > 0 else { return }
        distanceMeters += meters; lastUpdatedAt = max(lastUpdatedAt, now)
    }
    public var canLogTreadmillDistance: Bool { state == .finished && !isDemo }
    public var recordedDistanceMeters: Double { treadmillDistanceMeters ?? syncedTreadmill?.meters ?? distanceMeters }
    public mutating func setTreadmillDistance(_ meters: Double) {
        guard canLogTreadmillDistance, meters.isFinite, meters > 0 else { return }
        treadmillDistanceMeters = meters
    }
    public mutating func addSteps(_ count: Int, at now: Date) {
        guard state == .running, stepsSource != .fitbit, count > 0 else { return }
        phoneSteps += count; lastUpdatedAt = max(lastUpdatedAt, now)
    }
    /// Checkpoint clock time before writing to disk, so a relaunch never counts downtime.
    public mutating func checkpoint(at now: Date) {
        guard state == .running else { return }
        activeSeconds = elapsed(at: now); runningSince = now; lastUpdatedAt = now
    }
    public mutating func recoverAfterRelaunch() {
        if state == .running {
            if stepsSource == .fitbit { closeStepInterval(at: lastUpdatedAt) }
            state = .paused; runningSince = nil
        }
        resetSampleContinuity()
    }
    public mutating func resetSampleContinuity() { previousSampleAt = nil; previousZone = nil }
}

/// The distance field from older Google Health imports is still readable.
public struct FitbitRun: Codable {
    public let meters: Double
}

public struct GPSFix {
    public let latitude: Double, longitude: Double, accuracy: Double
    public let timestamp: Date
    public init(latitude: Double, longitude: Double, accuracy: Double, timestamp: Date) {
        self.latitude = latitude; self.longitude = longitude; self.accuracy = accuracy; self.timestamp = timestamp
    }
    public var isValid: Bool {
        latitude.isFinite && longitude.isFinite && accuracy.isFinite &&
        (-90...90).contains(latitude) && (-180...180).contains(longitude) && (0...30).contains(accuracy)
    }
    public func distance(to other: GPSFix) -> Double {
        let rad = Double.pi / 180
        let dLat = (other.latitude - latitude) * rad
        let dLon = (other.longitude - longitude) * rad
        let a = pow(sin(dLat / 2), 2) + cos(latitude * rad) * cos(other.latitude * rad) * pow(sin(dLon / 2), 2)
        return 6_371_000 * 2 * asin(sqrt(min(1, max(0, a))))
    }
}

/// Outdoor running/walking filter. Rejects old fixes, teleports and stationary drift.
public struct DistanceTracker {
    private var anchor: GPSFix?
    public init() {}
    public mutating func reset() { anchor = nil }
    public mutating func ingest(_ fix: GPSFix, now: Date) -> Double {
        guard fix.isValid, (-2...10).contains(now.timeIntervalSince(fix.timestamp)) else { return 0 }
        guard let previous = anchor else { anchor = fix; return 0 }
        let dt = fix.timestamp.timeIntervalSince(previous.timestamp)
        guard dt > 0 else { return 0 }
        if dt > 30 { anchor = fix; return 0 }
        let distance = previous.distance(to: fix)
        guard distance / dt <= 12 else { return 0 }
        guard distance >= max(3, min(previous.accuracy, fix.accuracy) * 0.5) else { return 0 }
        anchor = fix
        return distance
    }
}
