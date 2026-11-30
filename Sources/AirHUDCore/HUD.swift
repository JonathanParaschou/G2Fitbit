import Foundation

public enum HUDPage: String, CaseIterable { case live = "Live", summary = "Summary" }

public enum HUDMode: String, Equatable {
    case idle = "Idle"
    case workout = "Workout"

    public init(workoutState: WorkoutState?) {
        self = workoutState == .running || workoutState == .paused ? .workout : .idle
    }
}

public struct HUDMetric: Equatable {
    public let value: String
    public let label: String
    public let trend: HUDHeartTrend?

    public init(_ value: String, _ label: String, trend: HUDHeartTrend? = nil) {
        self.value = value
        self.label = label
        self.trend = trend
    }
}

public struct HUDHeartTrend: Equatable {
    public struct Point: Equatable {
        public let x: Double
        public let y: Double
    }

    public let segments: [[Point]]

    public init?(samples: [(time: Date, bpm: Int)], now: Date) {
        // Batch chart changes to limit graphics traffic while BPM updates live.
        let end = Date(timeIntervalSinceReferenceDate: floor(now.timeIntervalSinceReferenceDate / 2) * 2)
        let start = end.addingTimeInterval(-60)
        let visible = samples.filter { $0.time >= start && $0.time <= end && (1...300).contains($0.bpm) }
            .sorted { $0.time < $1.time }
        guard visible.count >= 2, let minimum = visible.map(\.bpm).min(),
              let maximum = visible.map(\.bpm).max() else { return nil }
        let low = max(0, floor(Double(minimum) / 10) * 10 - 5)
        let high = max(low + 20, ceil(Double(maximum) / 10) * 10 + 5)
        var segments: [[Point]] = []
        var previous: Date?
        for sample in visible {
            if previous.map({ sample.time.timeIntervalSince($0) > 5 }) ?? true {
                segments.append([])
            }
            segments[segments.count - 1].append(Point(x: sample.time.timeIntervalSince(start) / 60,
                                                      y: (Double(sample.bpm) - low) / (high - low)))
            previous = sample.time
        }
        self.segments = segments
    }
}

public struct HUDLayout: Equatable {
    public let mode: HUDMode
    public let upperLeft: HUDMetric?
    public let lowerLeft: HUDMetric
    public let upperRight: HUDMetric?
    public let lowerRight: HUDMetric?
}

public enum HUDFormatter {
    public static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
            : String(format: "%02d:%02d", s / 60, s % 60)
    }
    public static func pace(seconds: TimeInterval, meters: Double, miles: Bool = false) -> String {
        guard meters >= 20, seconds > 0 else { return "--:--" }
        let pace = seconds / meters * (miles ? 1609.344 : 1000)
        guard pace.isFinite, pace < 3600 else { return "--:--" }
        return duration(pace)
    }
    public static func layout(session: WorkoutSession?, bpm: Int?, fresh: Bool, elapsed: TimeInterval,
                              maximum: Int, page: HUDPage, miles: Bool,
                              preferredSteps: WorkoutStepSource = .phone, fitbitToday: Int? = nil,
                              now: Date = Date(), heartTrend: HUDHeartTrend? = nil, outdoorGPS: Bool? = nil) -> HUDLayout {
        let today = fitbitToday.map { HUDMetric(String($0), "FITBIT TODAY") }
        guard let session, HUDMode(workoutState: session.state) == .workout else {
            let clock = now.formatted(.dateTime.hour().minute())
            return HUDLayout(mode: .idle, upperLeft: nil, lowerLeft: HUDMetric(clock, ""),
                             upperRight: nil, lowerRight: preferredSteps == .fitbit ? today : nil)
        }

        let reading = fresh ? bpm : nil
        let zone = reading.map { HeartRateZone.zone(bpm: $0, maximum: maximum) }
        let totalDistance = session.distanceMeters
        let unit = miles ? "mi" : "km"
        let distance = String(format: "%.2f %@", totalDistance / (miles ? 1609.344 : 1000), unit.uppercased())
        let source = session.stepsSource
        let treadmill = session.environment.map { $0 == .treadmill } ?? (outdoorGPS == false)
        let steps: HUDMetric
        if source == .fitbit {
            steps = session.fitbitSteps.map { HUDMetric(String($0), "SYNCED STEPS") }
                ?? (treadmill ? nil : today) ?? HUDMetric("--", "SYNCED STEPS")
        } else {
            steps = HUDMetric(session.steps.map(String.init) ?? "--", "LIVE STEPS")
        }
        let state = session.state == .paused ? "PAUSED" : "ACTIVE"
        if page == .summary {
            let average = session.averageHeartRate.map(String.init) ?? "--"
            let maximum = session.peakHeartRate.map(String.init) ?? "--"
            return HUDLayout(mode: .workout, upperLeft: HUDMetric(average, "AVG BPM"),
                             lowerLeft: HUDMetric(maximum, "PEAK BPM"),
                             upperRight: treadmill ? nil : HUDMetric(distance, "DISTANCE"), lowerRight: steps)
        }
        let bpmText = reading.map(String.init) ?? "--"
        let heartLabel = zone.map { $0 == .recovery ? "BPM / Z0" : "BPM / Z\($0.rawValue)" } ?? "BPM"
        return HUDLayout(mode: .workout, upperLeft: HUDMetric(bpmText, heartLabel, trend: heartTrend),
                         lowerLeft: HUDMetric(duration(elapsed), state),
                         upperRight: treadmill ? nil : HUDMetric(pace(seconds: elapsed, meters: totalDistance, miles: miles),
                                                                  "AVG PACE / " + unit.uppercased()),
                         lowerRight: steps)
    }
    public static func text(session: WorkoutSession?, bpm: Int?, fresh: Bool, elapsed: TimeInterval,
                            maximum: Int, page: HUDPage, miles: Bool) -> String {
        let state: String
        switch session?.state {
        case .running: state = "WORKOUT"
        case .paused: state = "PAUSED"
        case .finished: state = "FINISHED"
        case nil: state = "READY"
        }
        let heart = fresh ? bpm.map(String.init) ?? "--" : "--"
        let zone = fresh ? bpm.map { HeartRateZone.zone(bpm: $0, maximum: maximum).label } ?? "WAITING FOR HR" : "HR SIGNAL LOST"
        let distance = (session?.distanceMeters ?? 0) / (miles ? 1609.344 : 1000)
        let unit = miles ? "mi" : "km"
        let treadmill = session?.environment == .treadmill
        let distanceLine = treadmill ? "" : "\nDIST \(String(format: "%.2f", distance)) \(unit)"
        let steps = session?.steps.map(String.init) ?? "--"
        let stepLabel = session?.stepsSource == .fitbit ? "SYNCED STEPS" : "PHONE STEPS"
        if page == .summary {
            return "\(state)  \(duration(elapsed))\nAVG \(session?.averageHeartRate.map(String.init) ?? "--")  MAX \(session?.peakHeartRate.map(String.init) ?? "--") BPM\(distanceLine)\n\(stepLabel) \(steps)\nSWIPE: LIVE"
        }
        let paceLine = treadmill ? "" : "\(distanceLine)   AVG \(pace(seconds: elapsed, meters: session?.distanceMeters ?? 0, miles: miles))/\(unit)"
        return "\(state)  \(duration(elapsed))\n\(heart) BPM    \(zone)\(paceLine)\n\(stepLabel) \(steps)\nTAP: PAUSE / RESUME\nSWIPE: SUMMARY"
    }
}
