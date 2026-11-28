import Foundation

public enum HUDPage: String, CaseIterable { case live = "Live", summary = "Summary" }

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
    public static func text(session: WorkoutSession?, bpm: Int?, fresh: Bool, elapsed: TimeInterval,
                            maximum: Int, page: HUDPage, miles: Bool) -> String {
        let demo = session?.isDemo == true ? "DEMO | " : ""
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
        if page == .summary {
            return "\(demo)\(state)  \(duration(elapsed))\nAVG \(session?.averageHeartRate.map(String.init) ?? "--")  MAX \(session?.peakHeartRate.map(String.init) ?? "--") BPM\nDIST \(String(format: "%.2f", distance)) \(unit)\nPHONE STEPS \(session?.phoneSteps ?? 0)\nSWIPE: LIVE"
        }
        return "\(demo)\(state)  \(duration(elapsed))\n\(heart) BPM    \(zone)\n\(String(format: "%.2f", distance)) \(unit)   AVG \(pace(seconds: elapsed, meters: session?.distanceMeters ?? 0, miles: miles))/\(unit)\nTAP: PAUSE / RESUME\nSWIPE: SUMMARY"
    }
}
