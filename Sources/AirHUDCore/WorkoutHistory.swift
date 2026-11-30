import Foundation

public struct WorkoutLog: Identifiable, Codable, Equatable {
    public let id: UUID
    public let title: String
    public let interval: DateInterval
    public let activeSeconds: TimeInterval
    public let distanceMeters: Double?
    public let googleHealthKey: String?

    public init?(id: UUID = UUID(), title: String, start: Date, end: Date, activeSeconds: TimeInterval,
                 distanceMeters: Double? = nil, googleHealthKey: String? = nil) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, end > start, activeSeconds.isFinite, activeSeconds > 0,
              activeSeconds < Double(Int.max) else { return nil }
        if let distanceMeters, !distanceMeters.isFinite || distanceMeters <= 0 { return nil }
        self.id = id
        self.title = title
        self.interval = DateInterval(start: start, end: end)
        self.activeSeconds = activeSeconds
        self.distanceMeters = distanceMeters
        self.googleHealthKey = googleHealthKey
    }
}

public struct WorkoutHistoryEntry: Identifiable {
    public let id: UUID
    public let workout: WorkoutLog?
    public let monitoring: WorkoutSession?
    public let startedAt: Date
    public let activeSeconds: TimeInterval

    public var title: String {
        if let workout { return workout.title }
        if monitoring?.isDemo == true { return "Simulated workout" }
        switch monitoring?.environment {
        case .treadmill: return "Treadmill"
        case .outdoor: return "Outdoor workout"
        case nil: return "Workout"
        }
    }

    private init(workout: WorkoutLog, monitoring: WorkoutSession? = nil) {
        id = monitoring?.id ?? workout.id
        self.workout = workout
        self.monitoring = monitoring
        startedAt = workout.interval.start
        activeSeconds = workout.activeSeconds
    }

    private init(monitoring: WorkoutSession) {
        id = monitoring.id
        workout = nil
        self.monitoring = monitoring
        startedAt = monitoring.startedAt
        activeSeconds = monitoring.activeSeconds
    }

    public static func merge(monitoring: [WorkoutSession], manual: [WorkoutLog], googleHealth: [WorkoutLog],
                             hiddenGoogleHealth: Set<String>) -> [Self] {
        var entries = manual.map { Self(workout: $0) }
        var unmatched = monitoring
        var seenKeys = Set<String>()
        for workout in googleHealth {
            guard let key = workout.googleHealthKey, !hiddenGoogleHealth.contains(key),
                  seenKeys.insert(key).inserted else { continue }
            let best = unmatched.enumerated().compactMap { index, session -> (Int, Double)? in
                guard !session.isDemo, let end = session.endedAt, end > session.startedAt else { return nil }
                let interval = DateInterval(start: session.startedAt, end: end)
                let overlap = workout.interval.intersection(with: interval)?.duration ?? 0
                let ratio = overlap / max(interval.duration, workout.interval.duration)
                return ratio >= 0.8 ? (index, ratio) : nil
            }.max { $0.1 < $1.1 }
            let session = best.map { unmatched.remove(at: $0.0) }
            entries.append(Self(workout: workout, monitoring: session))
        }
        entries.append(contentsOf: unmatched.map { Self(monitoring: $0) })
        return entries.sorted { $0.startedAt > $1.startedAt }
    }
}
