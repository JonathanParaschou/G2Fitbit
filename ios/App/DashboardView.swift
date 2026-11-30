import AirHUDCore
import Charts
import SwiftUI

private let lime = Color(red: 0.74, green: 0.98, blue: 0.36)
private let panel = Color(red: 0.08, green: 0.10, blue: 0.09)

@MainActor
struct DashboardView: View {
    @ObservedObject var store: WorkoutStore
    @ObservedObject var spotify: SpotifyNowPlaying
    private enum Tab: Hashable { case workout, devices, history, settings }
    @State private var tab = Tab.workout

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        Label(store.fresh ? "LIVE SENSOR" : "AWAITING SENSOR", systemImage: "waveform.path")
                            .font(.caption.bold()).tracking(1.5).foregroundStyle(lime)
                        if let error = store.storageError { notice(error, icon: "externaldrive.badge.exclamationmark") }
                        if store.recoveredWorkout { notice("Workout recovered and paused. Resume when you're ready.", icon: "arrow.counterclockwise") }
                        heartCard
                        HStack(spacing: 12) {
                            metric("TIME", value: HUDFormatter.duration(store.active ? store.elapsed : 0),
                                   unit: store.session?.state == .paused ? "paused" : "active", icon: "timer")
                            stepsCard
                        }
                        if store.active && store.usingOutdoorGPS {
                            HStack(spacing: 12) {
                                metric("DISTANCE", value: store.distance, unit: store.distanceUnit, icon: "location")
                                metric("AVG PACE", value: store.averagePace, unit: "/\(store.distanceUnit)", icon: "figure.run")
                            }
                        }
                        if store.displayedStepSource == .fitbit && !store.fitbitStepAccessRequested {
                            Button("Enable Fitbit steps") { Task { await store.enableFitbitSteps() } }
                                .font(.subheadline)
                        }
                        if !store.active {
                            Picker("Workout mode", selection: $store.outdoor) {
                                Text("Treadmill").tag(false)
                                Text("Outdoor").tag(true)
                            }.pickerStyle(.segmented)
                            if !store.outdoor {
                                Text("Treadmill steps update when Fitbit syncs.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        controls
                        if !store.heartRate.hasSelectedSensor {
                            Button("Connect a heart-rate sensor") { tab = .devices }.buttonStyle(.bordered)
                        }
                        SpotifyPlayingCard(spotify: spotify)
                    }
                    .padding(20)
                }
                .background(Color.black)
                .navigationTitle("Air HUD")
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Text("G2 + AIR").font(.caption2.monospaced()).foregroundStyle(.secondary) } }
            }.tabItem { Label("Workout", systemImage: "waveform.path.ecg") }.tag(Tab.workout)
            DevicesView(heart: store.heartRate, glasses: store.glasses, showHUD: store.showHUD)
                .tabItem { Label("Devices", systemImage: "dot.radiowaves.left.and.right") }.tag(Tab.devices)
            HistoryView(store: store).tabItem { Label("History", systemImage: "clock.arrow.circlepath") }.tag(Tab.history)
            SettingsView(store: store, spotify: spotify)
                .tabItem { Label("Settings", systemImage: "slider.horizontal.3") }.tag(Tab.settings)
        }
        .tint(lime)
    }
    private var heartCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "heart.fill").foregroundStyle(lime)
                Text("HEART RATE").font(.caption.bold()).tracking(1.5)
                Spacer()
                Text(store.zone?.label ?? "NO SIGNAL").font(.caption2.bold()).padding(8)
                    .background(lime.opacity(0.15), in: Capsule()).foregroundStyle(lime)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(store.fresh ? store.bpm.map(String.init) ?? "--" : "--")
                    .font(.system(size: 88, weight: .medium, design: .rounded)).monospacedDigit().contentTransition(.numericText())
                Text("BPM").font(.caption.bold()).foregroundStyle(.secondary)
            }
            if !store.fresh && store.heartRate.hasSelectedSensor {
                Button(store.heartRate.status) { tab = .devices }
                    .font(.caption)
                    .foregroundStyle(store.heartRate.needsRetry ? Color.orange : Color.secondary)
            }
            Chart(store.samples) { sample in
                LineMark(x: .value("Time", sample.time), y: .value("Heart rate", sample.bpm))
                    .foregroundStyle(lime).lineStyle(.init(lineWidth: 2))
                    .interpolationMethod(.linear)
            }
            .chartXAxis(.hidden).chartYAxis(.hidden)
            .chartYScale(domain: 40...max(200, (store.samples.map(\.bpm).max() ?? 180) + 10))
            .chartXScale(domain: store.now.addingTimeInterval(-60)...store.now)
            .frame(height: 66).accessibilityLabel("Heart rate over the last minute")
            HStack {
                Text("AVG  \(store.session?.averageHeartRate.map(String.init) ?? "--")")
                Spacer()
                Text("MAX  \(store.session?.peakHeartRate.map(String.init) ?? "--")")
            }.font(.caption.monospaced()).foregroundStyle(.secondary)
        }
        .padding(22).background(panel, in: RoundedRectangle(cornerRadius: 26))
    }
    private func metric(_ label: String, value: String, unit: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(label, systemImage: icon).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 29, weight: .medium, design: .rounded)).monospacedDigit().minimumScaleFactor(0.6).lineLimit(1)
            Text(unit).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(18).background(panel, in: RoundedRectangle(cornerRadius: 20))
    }
    private var stepsCard: some View {
        let dailySteps = store.displayedStepSource == .fitbit && !store.activeTreadmill ? store.fitbitToday : nil
        let workoutSteps = store.active ? store.session?.steps : nil
        let showsToday = workoutSteps == nil && dailySteps != nil
        let count = workoutSteps ?? dailySteps
        return metric(showsToday ? "STEPS TODAY" : "STEPS", value: count.map(String.init) ?? "—",
                      unit: store.displayedStepSource.label, icon: "shoeprints.fill")
    }
    private var controls: some View {
        HStack(spacing: 12) {
            if store.active {
                Button(store.session?.state == .paused ? "Resume workout" : "Pause workout") { store.togglePause() }
                    .buttonStyle(.borderedProminent).frame(maxWidth: .infinity)
                Button("Finish", role: .destructive) { store.finish() }.buttonStyle(.bordered)
            } else {
                Button("Start monitoring") { store.start() }
                    .buttonStyle(.borderedProminent).frame(maxWidth: .infinity)
            }
        }.controlSize(.large)
    }
    private func notice(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon).font(.caption).foregroundStyle(.orange).padding(12)
    }
}

@MainActor
private struct DevicesView: View {
    @ObservedObject var heart: HeartRateCentral
    @ObservedObject var glasses: G2Connection
    let showHUD: () -> Void
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Status", value: heart.status)
                    if !heart.connected || heart.needsRetry {
                        Text("Enable Share heart rate for your Fitbit Air in Google Health.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if heart.hasSelectedSensor {
                        if heart.needsRetry {
                            Button("Retry sensor") { heart.retrySensor() }
                        }
                        Button("Find another sensor") { heart.rescan() }
                        Button("Disconnect \(heart.selectedName)", role: .destructive) { heart.disconnect() }
                    } else {
                        if heart.hasSavedSensor && !heart.scanning {
                            Button("Reconnect saved sensor") { heart.reconnectSavedSensor() }
                        }
                        Button(heart.scanning ? "Stop searching" : "Find sensors") { heart.scanning ? heart.stopScan() : heart.scan() }
                        ForEach(heart.devices) { device in
                            Button { heart.connect(device) } label: {
                                HStack {
                                    Text(device.name)
                                    Spacer()
                                    Text(device.rssi.map { "\($0) dBm" } ?? "Connected to iPhone")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Label("Fitbit Air", systemImage: "heart.fill")
                } footer: {
                    Text(heart.hasSelectedSensor ? "Automatically reconnects to your saved sensor." : "Select a sensor once to reconnect automatically.")
                }
                Section {
                    LabeledContent("Status", value: glasses.status == .ready ? "Connected" : glasses.status.rawValue.capitalized)
                    if !glasses.detail.isEmpty { Text(glasses.detail).font(.caption).foregroundStyle(.secondary) }
                    if glasses.status == .disconnected || glasses.status == .error {
                        Button(glasses.hasSavedPair ? "Reconnect G2" : "Connect G2") { glasses.connect() }
                        if glasses.hasSavedPair {
                            Button("Find another pair") { glasses.findAnotherPair() }
                        }
                    }
                    if glasses.status == .ready {
                        if let error = glasses.lastDisplayError {
                            Text(error).font(.caption).foregroundStyle(.orange)
                        }
                        Button(glasses.lastDisplayError == nil ? "Show HUD" : "Retry HUD", action: showHUD)
                    }
                    if glasses.autoConnectEnabled {
                        Button("Disconnect G2", role: .destructive) { glasses.disconnect() }
                    }
                } header: {
                    Label("Even G2", systemImage: "eyeglasses")
                } footer: {
                    Text(glasses.hasSavedPair ? "Automatically reconnects to your saved G2 when enabled." : "Wake your glasses and connect them in the Even app before first setup.")
                }
            }
            .navigationTitle("Devices")
        }.tint(lime)
    }
}

@MainActor
private struct HistoryView: View {
    @ObservedObject var store: WorkoutStore
    @State private var addingWorkout = false
    @State private var showingDelete = false
    @State private var pendingDelete: [WorkoutHistoryEntry] = []

    var body: some View {
        let entries = store.historyEntries
        NavigationStack {
            List {
                Section {
                    if store.syncingHistory {
                        ProgressView("Reading Google Health workouts")
                    } else if !store.fitbitWorkoutAccessRequested {
                        Button("Connect Google Health") { Task { await store.enableFitbitHistory() } }
                    } else {
                        Button("Refresh Google Health workouts") { Task { await store.refreshFitbitHistory() } }
                    }
                    if let error = store.historySyncError {
                        Text(error).font(.caption).foregroundStyle(.orange)
                    }
                } footer: {
                    Text("Allow Google Health to write Exercise and Air HUD to read Workouts in Apple Health.")
                }

                if let error = store.storageError { Text(error).foregroundStyle(.orange) }
                if entries.isEmpty {
                    ContentUnavailableView("No workouts yet", systemImage: "figure.run",
                                           description: Text("Import from Google Health or add a workout manually."))
                }
                ForEach(entries) { entry in
                    NavigationLink {
                        WorkoutHistoryDetail(store: store, id: entry.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(entry.title).font(.headline).foregroundStyle(.primary)
                            Text(entry.startedAt, format: .dateTime.year().month().day().hour().minute())
                            Text("\(HUDFormatter.duration(entry.activeSeconds)) · \(source(for: entry))")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                    }
                }
                .onDelete { offsets in
                    pendingDelete = offsets.map { entries[$0] }
                    showingDelete = true
                }
            }
            .navigationTitle("History")
            .toolbar {
                if !entries.isEmpty {
                    ToolbarItem(placement: .topBarLeading) { EditButton() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { addingWorkout = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Add workout")
                }
            }
            .sheet(isPresented: $addingWorkout) { ManualWorkoutView(store: store) }
            .alert(pendingDelete.count == 1 ? "Delete workout?" : "Delete workouts?", isPresented: $showingDelete) {
                Button("Cancel", role: .cancel) { pendingDelete = [] }
                Button("Delete", role: .destructive) {
                    store.deleteHistory(pendingDelete)
                    pendingDelete = []
                }
            } message: {
                if pendingDelete.contains(where: { $0.workout?.googleHealthKey != nil }) {
                    Text("This removes the selected entries from Air HUD. Google Health keeps the original workouts.")
                } else {
                    Text("This removes the selected entries from Air HUD history.")
                }
            }
            .task { await store.refreshFitbitHistory() }
            .refreshable { await store.refreshFitbitHistory() }
        }
    }

    private func source(for entry: WorkoutHistoryEntry) -> String {
        if entry.workout?.googleHealthKey != nil { return "Google Health" }
        return entry.workout != nil ? "Manual entry" : "Air HUD"
    }
}

@MainActor
private struct ManualWorkoutView: View {
    @ObservedObject var store: WorkoutStore
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var start = Date().addingTimeInterval(-1800)
    @State private var minutes = "30"
    @State private var distance = ""

    private var workout: WorkoutLog? {
        guard let minutes = try? Double(minutes, format: .number), minutes.isFinite, minutes > 0 else { return nil }
        let seconds = minutes * 60
        let end = start.addingTimeInterval(seconds)
        guard end <= Date() else { return nil }
        let distance = distance.trimmingCharacters(in: .whitespacesAndNewlines)
        let meters = (try? Double(distance, format: .number)).map { $0 * (store.miles ? 1609.344 : 1000) }
        guard distance.isEmpty || meters != nil else { return nil }
        return WorkoutLog(title: title, start: start, end: end, activeSeconds: seconds, distanceMeters: meters)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Activity", text: $title)
                DatePicker("Started", selection: $start, in: ...Date())
                TextField("Duration in minutes", text: $minutes).keyboardType(.decimalPad)
                TextField("Distance in \(store.distanceUnit) (optional)", text: $distance).keyboardType(.decimalPad)
                if let error = store.storageError { Text(error).foregroundStyle(.orange) }
            }
            .navigationTitle("Add workout")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if let workout, store.addManualWorkout(workout) { dismiss() }
                    }
                    .disabled(workout == nil)
                }
            }
        }
    }
}

@MainActor
private struct WorkoutHistoryDetail: View {
    @ObservedObject var store: WorkoutStore
    let id: UUID
    @State private var consoleDistance = ""

    private var enteredDistance: Double? {
        guard let value = try? Double(consoleDistance, format: .number), value.isFinite, value > 0 else { return nil }
        return value
    }

    var body: some View {
        if let entry = store.historyEntries.first(where: { $0.id == id || $0.monitoring?.id == id || $0.workout?.id == id }) {
            Form {
                LabeledContent("Started") { Text(entry.startedAt, format: .dateTime.year().month().day().hour().minute()) }
                LabeledContent("Duration", value: HUDFormatter.duration(entry.activeSeconds))
                let meters = entry.monitoring?.treadmillDistanceMeters ?? entry.workout?.distanceMeters
                    ?? entry.monitoring?.recordedDistanceMeters ?? 0
                if meters > 0 {
                    LabeledContent("Distance", value: String(format: "%.2f %@", meters / (store.miles ? 1609.344 : 1000),
                                                             store.distanceUnit))
                }
                if let session = entry.monitoring {
                    if session.canLogTreadmillDistance && session.environment != .outdoor && entry.workout?.distanceMeters == nil {
                        DisclosureGroup(session.treadmillDistanceMeters == nil ? "Enter treadmill distance" : "Edit treadmill distance") {
                            TextField("Distance in \(store.distanceUnit)", text: $consoleDistance).keyboardType(.decimalPad)
                            Button("Save distance") {
                                if let enteredDistance {
                                    store.logTreadmillDistance(for: session.id, distance: enteredDistance)
                                    consoleDistance = ""
                                }
                            }
                            .disabled(enteredDistance == nil)
                        }
                    }
                    if entry.workout == nil, session.environment == .outdoor, session.distanceMeters >= 20 {
                        let pace = HUDFormatter.pace(seconds: session.activeSeconds, meters: session.distanceMeters, miles: store.miles)
                        LabeledContent("GPS average pace", value: "\(pace) /\(store.distanceUnit)")
                    }
                    Section("Air HUD monitoring") {
                        LabeledContent("Average HR", value: session.averageHeartRate.map { "\($0) BPM" } ?? "—")
                        LabeledContent("Maximum HR", value: session.peakHeartRate.map { "\($0) BPM" } ?? "—")
                        LabeledContent("Steps · \(session.stepsSource.label)", value: session.steps.map(String.init) ?? "Awaiting sync")
                    }
                    Section("Time in zone") {
                        ForEach(HeartRateZone.allCases, id: \.rawValue) { zone in
                            LabeledContent(zone.label, value: HUDFormatter.duration(session.zoneSeconds[zone.rawValue]))
                        }
                    }
                }
            }
            .navigationTitle(entry.title)
            .onAppear { store.refreshFitbitSteps() }
        }
    }
}

@MainActor
private struct SettingsView: View {
    @ObservedObject var store: WorkoutStore
    @ObservedObject var spotify: SpotifyNowPlaying
    var body: some View {
        NavigationStack {
            Form {
                Section("Workout") {
                    Toggle("Outdoor GPS", isOn: $store.outdoor).disabled(store.active)
                    Toggle("Use miles", isOn: $store.miles)
                    Stepper("Maximum heart rate: \(store.maximumHeartRate)", value: $store.maximumHeartRate, in: 100...240).disabled(store.active)
                    Text("Zones use 50, 60, 70, 80 and 90% of your configured maximum. Treadmill mode uses Fitbit sync. Outdoor mode uses GPS for pace and distance.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                SpotifySettingsSection(spotify: spotify)
                Section("Data sources") {
                    Picker("Outdoor step source", selection: $store.stepSource) {
                        Text("Fitbit sync").tag(WorkoutStepSource.fitbit)
                        Text("iPhone").tag(WorkoutStepSource.phone)
                    }.disabled(store.active)
                    if store.stepSource == .fitbit {
                        if store.fitbitStepAccessRequested {
                            Button("Refresh synced steps") { store.refreshFitbitSteps(checkSource: true) }
                        } else {
                            Button("Allow Fitbit step access") { Task { await store.enableFitbitSteps() } }
                        }
                        Text(store.fitbitStatus).font(.caption).foregroundStyle(.secondary)
                        Text("In Google Health, connect Apple Health and allow Steps and Exercise under Write. Treadmill workouts use Fitbit sync.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Heart rate: Fitbit Air Bluetooth")
                    SensorStatus(sensors: store.sensors)
                }
                Section("About") {
                    Text("Air HUD · 0.1.0")
                    Text("G2 connection uses OpenEvenSdk (MIT), an unofficial community implementation. Lock-screen streaming requires validation on your devices.").font(.caption).foregroundStyle(.secondary)
                    NavigationLink("Open-source notices") {
                        ScrollView {
                            Text(Bundle.main.url(forResource: "OpenEvenSDK-NOTICE", withExtension: "txt")
                                .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "See THIRD_PARTY_NOTICES.md in the project.")
                                .font(.caption).frame(maxWidth: .infinity, alignment: .leading).padding()
                        }.navigationTitle("Notices")
                    }
                }
            }.navigationTitle("Settings")
        }
    }
}

@MainActor
private struct SensorStatus: View {
    @ObservedObject var sensors: WorkoutSensors
    var body: some View {
        Text("\(sensors.gpsStatus)\n\(sensors.stepsStatus)").font(.caption).foregroundStyle(.secondary)
    }
}
