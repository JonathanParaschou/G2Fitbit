import AirHUDCore
import Combine
import Foundation

private struct WorkoutArchive: Codable {
    var current: WorkoutSession?
    var history: [WorkoutSession]
    var manualWorkouts: [WorkoutLog]?
    var hiddenGoogleHealth: Set<String>?
}

@MainActor
final class WorkoutStore: ObservableObject {
    let heartRate = HeartRateCentral()
    let glasses = G2Connection()
    let sensors = WorkoutSensors()
    private let fitbit = FitbitHealthReader()
    @Published private(set) var session: WorkoutSession?
    private var history: [WorkoutSession] = [] { didSet { rebuildHistory() } }
    private var manualWorkouts: [WorkoutLog] = [] { didSet { rebuildHistory() } }
    private var googleWorkouts: [WorkoutLog] = [] { didSet { rebuildHistory() } }
    private var hiddenGoogleHealth: Set<String> = [] { didSet { rebuildHistory() } }
    @Published private(set) var historyEntries: [WorkoutHistoryEntry] = []
    @Published private(set) var historySyncError: String?
    @Published private(set) var syncingHistory = false
    @Published private(set) var bpm: Int?
    @Published private(set) var lastReadingAt: Date?
    @Published private(set) var samples: [ChartSample] = []
    @Published private(set) var now = Date()
    @Published private(set) var storageError: String?
    @Published private(set) var recoveredWorkout = false
    @Published private(set) var fitbitStepAccessRequested = UserDefaults.standard.bool(forKey: "fitbitStepsAccessRequested")
    @Published private(set) var fitbitWorkoutAccessRequested = UserDefaults.standard.bool(forKey: "fitbitWorkoutAccessRequested")
    @Published private(set) var fitbitStatus = "Enable step access to read Fitbit data from Apple Health."
    @Published private(set) var fitbitToday: Int?
    @Published private(set) var nowPlaying: HUDNowPlaying?
    @Published var stepSource: WorkoutStepSource =
        UserDefaults.standard.string(forKey: "stepSource") == WorkoutStepSource.phone.rawValue ? .phone : .fitbit {
        didSet {
            UserDefaults.standard.set(stepSource.rawValue, forKey: "stepSource")
            refreshDisplay()
        }
    }
    @Published private(set) var page: HUDPage = .live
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
    private var pendingHUD: (layout: HUDLayout, nowPlaying: HUDNowPlaying?)?
    private var retryHUDArtwork = false
    private var rendering = false
    private var hudEnabled = true
    private var fitbitRefresh: Task<Void, Never>?
    private var requestingStepAccess = false
    private var historyRefresh: Task<Void, Never>?
    private var historyRefreshPending = false
    private var nextStepRefresh = Date.distantPast
    private var earliestStepChangeRefresh = Date.distantPast
    private var stepsChanged = false
    private let archiveURL: URL

    var fresh: Bool { lastReadingAt.map { now.timeIntervalSince($0) <= 5 } ?? false }
    var active: Bool { HUDMode(workoutState: session?.state) == .workout }
    var usingOutdoorGPS: Bool {
        if active, let environment = session?.environment { return environment == .outdoor }
        return outdoor
    }
    var activeTreadmill: Bool { active && !usingOutdoorGPS }
    var elapsed: TimeInterval { session?.elapsed(at: now) ?? 0 }
    var effectiveMaximum: Int { session?.maximumHeartRate ?? maximumHeartRate }
    var zone: HeartRateZone? { fresh ? bpm.map { HeartRateZone.zone(bpm: $0, maximum: effectiveMaximum) } : nil }
    var distance: String { String(format: "%.2f", (session?.recordedDistanceMeters ?? 0) / (miles ? 1609.344 : 1000)) }
    var distanceUnit: String { miles ? "mi" : "km" }
    var averagePace: String {
        guard usingOutdoorGPS, let session, session.environment != .treadmill else { return "--:--" }
        return HUDFormatter.pace(seconds: elapsed, meters: session.distanceMeters, miles: miles)
    }
    var hudLayout: HUDLayout {
        let trend = active && page == .live
            ? HUDHeartTrend(samples: samples.map { ($0.time, $0.bpm) }, now: now) : nil
        return HUDFormatter.layout(session: session, bpm: bpm, fresh: fresh, elapsed: elapsed,
                                   maximum: effectiveMaximum, page: page, miles: miles,
                                   preferredSteps: displayedStepSource, fitbitToday: fitbitToday, now: now,
                                   heartTrend: trend, outdoorGPS: usingOutdoorGPS)
    }
    var displayedStepSource: WorkoutStepSource {
        if active, let session { return session.stepsSource }
        return outdoor ? stepSource : .fitbit
    }

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        archiveURL = documents.appendingPathComponent("airhud-workouts.json")
        restore()
        heartRate.onReading = { [weak self] value, date in
            guard let self else { return }
            if value.sensorContact == false { self.signalLost(); return }
            self.receive(value.bpm, at: date)
        }
        heartRate.onSignalLost = { [weak self] in self?.signalLost() }
        sensors.onDistance = { [weak self] meters, date in
            self?.session?.addDistance(meters, at: date); self?.refreshDisplay()
        }
        sensors.onSteps = { [weak self] count, date in
            self?.session?.addSteps(count, at: date)
            self?.refreshDisplay()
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
        glasses.objectWillChange.sink { [weak self] in
            // @Published emits before the property changes; defer the read to the next main turn.
            DispatchQueue.main.async { self?.objectWillChange.send() }
        }.store(in: &cancellables)
        glasses.$status.removeDuplicates().dropFirst().sink { [weak self] status in
            guard status == .ready else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                self.showHUD()
            }
        }.store(in: &cancellables)
        Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] date in
            self?.tick(date)
        }.store(in: &cancellables)
        if fitbitStepAccessRequested { observeFitbitSteps() }
        if fitbitWorkoutAccessRequested { observeFitbitHistory() }
    }
    func start() {
        guard !active else { return }
        now = Date(); recoveredWorkout = false
        page = .live
        session = WorkoutSession(now: now, maximumHeartRate: maximumHeartRate,
                                 stepSource: stepSource, environment: outdoor ? .outdoor : .treadmill)
        samples = []
        startSensors()
        refreshFitbitSteps()
        persist(); refreshDisplay(retry: true)
    }
    func togglePause() {
        guard active else { return }
        now = Date()
        if session?.state == .running { session?.pause(at: now); sensors.stop() }
        else if session?.state == .paused {
            session?.resume(at: now)
            startSensors()
        }
        refreshFitbitSteps()
        persist(); refreshDisplay()
    }
    private func startSensors() {
        guard let session else { return }
        let gps = session.environment.map { $0 == .outdoor } ?? outdoor
        sensors.start(gps: gps, phoneSteps: session.stepsSource == .phone, from: now)
    }
    func finish() {
        guard active else { return }
        now = Date(); session?.finish(at: now); sensors.stop()
        page = .live
        if let session {
            history.removeAll { $0.id == session.id }
            history.insert(session, at: 0)
        }
        refreshFitbitSteps()
        persist(); refreshDisplay(retry: true)
    }
    func togglePage() {
        guard active else { return }
        page = page == .live ? .summary : .live
        refreshDisplay()
    }
    func addManualWorkout(_ workout: WorkoutLog) -> Bool {
        guard workout.googleHealthKey == nil else { return false }
        manualWorkouts.append(workout)
        if persist() { return true }
        manualWorkouts.removeAll { $0.id == workout.id }
        return false
    }

    private func rebuildHistory() {
        historyEntries = WorkoutHistoryEntry.merge(monitoring: history, manual: manualWorkouts,
                                                   googleHealth: googleWorkouts, hiddenGoogleHealth: hiddenGoogleHealth)
    }

    func logTreadmillDistance(for id: UUID, distance: Double) {
        guard let index = history.firstIndex(where: { $0.id == id }), history[index].canLogTreadmillDistance else { return }
        let meters = distance * (miles ? 1609.344 : 1000)
        guard meters.isFinite, meters > 0 else { return }
        history[index].setTreadmillDistance(meters)
        if session?.id == id { session?.setTreadmillDistance(meters) }
        persist()
    }

    func deleteHistory(_ entries: [WorkoutHistoryEntry]) {
        let previousHistory = history
        let previousManual = manualWorkouts
        let previousHidden = hiddenGoogleHealth
        let previousSession = session
        let monitoredIDs = Set(entries.compactMap { $0.monitoring?.id })
        let logIDs = Set(entries.compactMap { $0.workout?.id })
        history.removeAll { monitoredIDs.contains($0.id) }
        manualWorkouts.removeAll { logIDs.contains($0.id) }
        hiddenGoogleHealth.formUnion(entries.compactMap { $0.workout?.googleHealthKey })
        if let session, session.state == .finished, monitoredIDs.contains(session.id) { self.session = nil }
        if !persist() {
            history = previousHistory
            manualWorkouts = previousManual
            hiddenGoogleHealth = previousHidden
            session = previousSession
        }
        refreshDisplay()
    }

    func showHUD() {
        hudEnabled = true
        refreshDisplay(retry: true)
    }
    func setNowPlaying(_ track: HUDNowPlaying?) {
        guard nowPlaying != track else { return }
        nowPlaying = track
        refreshDisplay()
    }
    private func receive(_ value: Int, at date: Date) {
        now = date; bpm = value; lastReadingAt = date
        session?.ingest(bpm: value, at: date)
        samples.append(.init(time: date, bpm: value))
        samples = Array(samples.filter { date.timeIntervalSince($0.time) <= 60 }.suffix(120))
        refreshDisplay()
        if active, date.timeIntervalSince(lastSave) >= 5 { persist() }
    }
    private func signalLost() {
        bpm = nil; lastReadingAt = nil; session?.resetSampleContinuity()
        refreshDisplay()
    }
    private func tick(_ date: Date) {
        now = date
        refreshDisplay()
        if date >= nextStepRefresh || (stepsChanged && date >= earliestStepChangeRefresh) { refreshFitbitSteps() }
        if active, date.timeIntervalSince(lastSave) >= 5 { persist() }
    }
    /// Latest snapshot wins; never queue seconds of obsolete heart rates behind BLE acknowledgements.
    func refreshDisplay(retry: Bool = false) {
        now = Date()
        guard glasses.status == .ready, hudEnabled, retry || glasses.lastDisplayError == nil else { return }
        pendingHUD = (hudLayout, nowPlaying)
        if retry { retryHUDArtwork = true }
        guard !rendering else { return }
        rendering = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.rendering = false }
            while let snapshot = self.pendingHUD, self.glasses.status == .ready, self.hudEnabled {
                self.pendingHUD = nil
                let retryArtwork = self.retryHUDArtwork
                self.retryHUDArtwork = false
                await self.glasses.updateHUD(snapshot.layout, nowPlaying: snapshot.nowPlaying, retryArtwork: retryArtwork)
                if self.glasses.lastDisplayError != nil, !self.retryHUDArtwork {
                    self.pendingHUD = nil; break
                }
            }
        }
    }
    func enableFitbitSteps() async {
        guard fitbit.available else { fitbitStatus = "Apple Health is unavailable on this device."; return }
        guard !requestingStepAccess else { return }
        requestingStepAccess = true
        defer { requestingStepAccess = false }
        do {
            try await fitbit.authorize(.steps)
            UserDefaults.standard.set(true, forKey: "fitbitStepsAccessRequested")
            fitbitStepAccessRequested = true
            observeFitbitSteps()
            fitbitStatus = "Waiting for Fitbit steps from Google Health."
            refreshFitbitSteps(checkSource: true)
        } catch {
            fitbitStatus = "Apple Health couldn't open step access."
        }
    }
    private func observeFitbitSteps() {
        fitbit.observeChanges(to: .steps) { [weak self] in
            DispatchQueue.main.async { self?.stepsChanged = true }
        }
    }
    func refreshFitbitSteps(checkSource: Bool = false) {
        let end = Date()
        nextStepRefresh = end.addingTimeInterval(60)
        earliestStepChangeRefresh = end.addingTimeInterval(5)
        guard fitbitRefresh == nil, fitbit.available, fitbitStepAccessRequested else { return }
        stepsChanged = false
        let recent = end.addingTimeInterval(-24 * 60 * 60)
        let sessions = (session.map { [$0] } ?? []) + history.filter {
            $0.id != session?.id && ($0.endedAt ?? $0.startedAt) >= recent
        }
        let targets = sessions.filter { $0.stepsSource == .fitbit }
        guard checkSource || displayedStepSource == .fitbit || !targets.isEmpty,
              let day = Calendar.current.dateInterval(of: .day, for: end) else { return }
        let start = targets.map(\.startedAt).min() ?? end
        fitbitRefresh = Task { [weak self] in
            guard let self else { return }
            defer { self.fitbitRefresh = nil }
            do {
                async let daily = self.fitbit.todayTotal(in: day)
                let samples = targets.isEmpty ? [] : try await self.fitbit.samples(from: start, through: end)
                self.fitbitToday = try await daily
                if self.fitbitToday != nil {
                    self.fitbitStatus = "Fitbit steps are synced today. Workout steps appear when timed samples arrive."
                } else {
                    self.fitbitStatus = "No Fitbit step data today. Check that Google Health can write Steps and Air HUD Dev can read them in Apple Health."
                }
                var changed = false
                for target in targets {
                    let count = WorkoutStepSample.total(samples, during: target.stepIntervals(at: end))
                    if self.session?.id == target.id, self.session?.fitbitSteps != count {
                        self.session?.setFitbitSteps(count)
                        changed = true
                    }
                    if let index = self.history.firstIndex(where: { $0.id == target.id }),
                       self.history[index].fitbitSteps != count {
                        self.history[index].setFitbitSteps(count)
                        changed = true
                    }
                }
                if changed { self.persist() }
                self.refreshDisplay()
            } catch {
                self.fitbitStatus = "Fitbit step sync is unavailable. Try again with your iPhone unlocked."
            }
        }
    }
    func enableFitbitHistory() async {
        guard fitbit.available else { historySyncError = "Apple Health is unavailable on this device."; return }
        guard !syncingHistory else { return }
        syncingHistory = true
        historySyncError = nil
        do {
            try await fitbit.authorize(.workouts)
            UserDefaults.standard.set(true, forKey: "fitbitWorkoutAccessRequested")
            fitbitWorkoutAccessRequested = true
            observeFitbitHistory()
        } catch {
            historySyncError = "Apple Health couldn’t open workout access."
        }
        syncingHistory = false
        await refreshFitbitHistory()
    }

    private func observeFitbitHistory() {
        fitbit.observeChanges(to: .workouts) { [weak self] in
            Task { @MainActor in await self?.refreshFitbitHistory() }
        }
    }

    func refreshFitbitHistory() async {
        guard fitbitWorkoutAccessRequested, fitbit.available else { return }
        if let historyRefresh {
            historyRefreshPending = true
            await historyRefresh.value
            return
        }
        syncingHistory = true
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.historyRefresh = nil
                self.syncingHistory = false
            }
            repeat {
                self.historyRefreshPending = false
                do {
                    self.googleWorkouts = try await self.fitbit.workouts()
                    self.historySyncError = nil
                } catch {
                    self.historySyncError = "Couldn’t read Google Health workouts. Try again with your iPhone unlocked."
                }
            } while self.historyRefreshPending
        }
        historyRefresh = task
        await task.value
    }

    @discardableResult
    func persist() -> Bool {
        let date = Date(); session?.checkpoint(at: date)
        do {
            let archive = WorkoutArchive(current: session, history: history, manualWorkouts: manualWorkouts,
                                         hiddenGoogleHealth: hiddenGoogleHealth)
            let data = try JSONEncoder().encode(archive)
            try data.write(to: archiveURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            lastSave = date; storageError = nil
            return true
        } catch {
            storageError = "Could not save workout history: \(error.localizedDescription)"
            return false
        }
    }
    private func restore() {
        guard FileManager.default.fileExists(atPath: archiveURL.path) else { return }
        do {
            let archive = try JSONDecoder().decode(WorkoutArchive.self, from: Data(contentsOf: archiveURL))
            session = archive.current; history = archive.history
            manualWorkouts = archive.manualWorkouts ?? []
            hiddenGoogleHealth = archive.hiddenGoogleHealth ?? []
            if var oldSession = session, oldSession.isDemo {
                if !history.contains(where: { $0.id == oldSession.id }) {
                    oldSession.recoverAfterRelaunch()
                    oldSession.finish(at: oldSession.lastUpdatedAt)
                    history.append(oldSession)
                }
                session = nil
                persist()
            } else if session?.state == .running || session?.state == .paused {
                session?.recoverAfterRelaunch(); recoveredWorkout = true
            }
        } catch {
            let backup = archiveURL.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
            do { try FileManager.default.copyItem(at: archiveURL, to: backup) }
            catch { storageError = "Workout archive could not be read or backed up. Check device storage."; return }
            storageError = "Previous workout archive could not be read. A backup was kept on this iPhone."
        }
    }
}
