import AirHUDCore
import Combine
import Foundation

private struct WorkoutArchive: Codable {
    var current: WorkoutSession?
    var history: [WorkoutSession]
}

@MainActor
final class WorkoutStore: ObservableObject {
    let heartRate = HeartRateCentral()
    let glasses = G2Connection()
    let sensors = WorkoutSensors()
    @Published private(set) var session: WorkoutSession?
    @Published private(set) var history: [WorkoutSession] = []
    @Published private(set) var bpm: Int?
    @Published private(set) var lastReadingAt: Date?
    @Published private(set) var samples: [ChartSample] = []
    @Published private(set) var demo = false
    @Published private(set) var now = Date()
    @Published private(set) var storageError: String?
    @Published private(set) var recoveredWorkout = false
    @Published var page: HUDPage = .live
    @Published var maximumHeartRate: Int = UserDefaults.standard.object(forKey: "maxHR") as? Int ?? 185 {
        didSet { UserDefaults.standard.set(maximumHeartRate, forKey: "maxHR") }
    }
    @Published var miles: Bool = UserDefaults.standard.bool(forKey: "miles") {
        didSet { UserDefaults.standard.set(miles, forKey: "miles"); refreshDisplay() }
    }
    @Published var outdoor: Bool = UserDefaults.standard.bool(forKey: "outdoor") {
        didSet { UserDefaults.standard.set(outdoor, forKey: "outdoor") }
    }

    struct ChartSample: Identifiable {
        let id = UUID()
        let time: Date
        let bpm: Int
    }
    private var cancellables: Set<AnyCancellable> = []
    private var lastSave = Date.distantPast
    private var pendingHUD: String?
    private var rendering = false
    private var hudEnabled = true
    private var demoPhase = 0.0
    private let archiveURL: URL

    var fresh: Bool { lastReadingAt.map { now.timeIntervalSince($0) <= 5 } ?? false }
    var active: Bool { session?.state == .running || session?.state == .paused }
    var elapsed: TimeInterval { session?.elapsed(at: now) ?? 0 }
    var effectiveMaximum: Int { session?.maximumHeartRate ?? maximumHeartRate }
    var zone: HeartRateZone? { fresh ? bpm.map { HeartRateZone.zone(bpm: $0, maximum: effectiveMaximum) } : nil }
    var distance: String { String(format: "%.2f", (session?.distanceMeters ?? 0) / (miles ? 1609.344 : 1000)) }
    var distanceUnit: String { miles ? "mi" : "km" }
    var averagePace: String { HUDFormatter.pace(seconds: elapsed, meters: session?.distanceMeters ?? 0, miles: miles) }
    var hudText: String {
        let text = HUDFormatter.text(session: session, bpm: bpm, fresh: fresh, elapsed: elapsed,
                                     maximum: effectiveMaximum, page: page, miles: miles)
        return demo && session == nil ? "DEMO | " + text : text
    }

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        archiveURL = documents.appendingPathComponent("airhud-workouts.json")
        restore()
        heartRate.onReading = { [weak self] value, date in
            guard let self, !self.demo else { return }
            if value.sensorContact == false { self.signalLost(); return }
            self.receive(value.bpm, at: date)
        }
        heartRate.onSignalLost = { [weak self] in self?.signalLost() }
        sensors.onDistance = { [weak self] meters, date in
            self?.session?.addDistance(meters, at: date); self?.refreshDisplay()
        }
        sensors.onSteps = { [weak self] count, date in
            self?.session?.addSteps(count, at: date)
        }
        glasses.onPageEvent = { [weak self] _, type in
            guard let self else { return }
            if type == 1 || type == 2 { self.togglePage() }
            if type == 5 || type == 6 || type == 7 { self.hudEnabled = false; self.pendingHUD = nil }
            if type == 4 { self.hudEnabled = true; self.refreshDisplay() }
        }
        glasses.onTextTap = { [weak self] _ in self?.togglePause() }
        // Double tap stays available to leave the page through the glasses OS.
        heartRate.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { self?.objectWillChange.send() }
        }.store(in: &cancellables)
        glasses.$status.dropFirst().sink { [weak self] status in
            // @Published emits before the property changes; defer the read to the next main turn.
            DispatchQueue.main.async {
                guard let self else { return }
                if status == .ready { self.hudEnabled = true; self.refreshDisplay() }
                self.objectWillChange.send()
            }
        }.store(in: &cancellables)
        Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] date in
            self?.tick(date)
        }.store(in: &cancellables)
    }
    func setDemo(_ enabled: Bool) {
        guard !active else { return }
        heartRate.disconnect(); sensors.stop()
        demo = enabled; bpm = nil; lastReadingAt = nil; samples = []; session = nil
        if enabled { receive(118, at: Date()) }
        persist(); refreshDisplay()
    }
    func start() {
        guard !active else { return }
        now = Date(); recoveredWorkout = false
        session = WorkoutSession(now: now, isDemo: demo, maximumHeartRate: maximumHeartRate)
        samples = []
        if !demo { sensors.start(gps: outdoor) }
        persist(); refreshDisplay()
    }
    func togglePause() {
        now = Date()
        if session?.state == .running { session?.pause(at: now); sensors.stop() }
        else if session?.state == .paused {
            session?.resume(at: now)
            if !demo { sensors.start(gps: outdoor) }
        }
        persist(); refreshDisplay()
    }
    func finish() {
        guard active else { return }
        now = Date(); session?.finish(at: now); sensors.stop()
        if let session {
            history.removeAll { $0.id == session.id }
            history.insert(session, at: 0)
            history = Array(history.prefix(50))
        }
        persist(); refreshDisplay()
    }
    func togglePage() {
        page = page == .live ? .summary : .live
        refreshDisplay()
    }
    func showHUD() { hudEnabled = true; refreshDisplay() }
    private func receive(_ value: Int, at date: Date) {
        now = date; bpm = value; lastReadingAt = date
        session?.ingest(bpm: value, at: date)
        samples.append(.init(time: date, bpm: value))
        samples = Array(samples.filter { date.timeIntervalSince($0.time) <= 60 }.suffix(120))
        refreshDisplay()
        if date.timeIntervalSince(lastSave) >= 5 { persist() }
    }
    private func signalLost() {
        bpm = nil; lastReadingAt = nil; session?.resetSampleContinuity()
        refreshDisplay()
    }
    private func tick(_ date: Date) {
        now = date
        if demo {
            demoPhase += 0.09
            let value = Int(132 + 18 * sin(demoPhase) + 4 * sin(demoPhase * 2.7))
            if session?.state == .running {
                session?.addDistance(2.7, at: date); session?.addSteps(3, at: date)
            }
            receive(value, at: date)
        } else { refreshDisplay() }
        if active, date.timeIntervalSince(lastSave) >= 5 { persist() }
    }
    /// Latest snapshot wins; never queue seconds of obsolete heart rates behind BLE acknowledgements.
    func refreshDisplay() {
        now = Date()
        guard glasses.status == .ready, hudEnabled else { return }
        pendingHUD = hudText
        guard !rendering else { return }
        rendering = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.rendering = false }
            while let text = self.pendingHUD, self.glasses.status == .ready, self.hudEnabled {
                self.pendingHUD = nil
                await self.glasses.updateText(name: "hud", content: text)
                if self.glasses.lastDisplayError != nil {
                    // Retry on the next reading/tick, rather than spinning on a failed ack.
                    self.pendingHUD = nil; break
                }
            }
        }
    }
    func persist() {
        let date = Date(); session?.checkpoint(at: date)
        do {
            let data = try JSONEncoder().encode(WorkoutArchive(current: session, history: history))
            try data.write(to: archiveURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            lastSave = date; storageError = nil
        } catch { storageError = "Could not save workout: \(error.localizedDescription)" }
    }
    private func restore() {
        guard FileManager.default.fileExists(atPath: archiveURL.path) else { return }
        do {
            let archive = try JSONDecoder().decode(WorkoutArchive.self, from: Data(contentsOf: archiveURL))
            session = archive.current; history = archive.history
            if session?.state == .running || session?.state == .paused {
                session?.recoverAfterRelaunch(); recoveredWorkout = true
            }
            demo = session?.isDemo ?? false
        } catch {
            let backup = archiveURL.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
            do { try FileManager.default.copyItem(at: archiveURL, to: backup) }
            catch { storageError = "Workout archive could not be read or backed up. Check device storage."; return }
            storageError = "Previous workout archive could not be read. A backup was kept on this iPhone."
        }
    }
}
