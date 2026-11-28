import AirHUDCore
import Charts
import SwiftUI

private let lime = Color(red: 0.74, green: 0.98, blue: 0.36)
private let panel = Color(red: 0.08, green: 0.10, blue: 0.09)

@MainActor
struct DashboardView: View {
    @ObservedObject var store: WorkoutStore
    @State private var connections = false

    var body: some View {
        TabView {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        HStack {
                            Label(store.demo ? "DEMO DATA" : store.fresh ? "LIVE SENSOR" : "AWAITING SENSOR", systemImage: "waveform.path")
                                .font(.caption.bold()).tracking(1.5).foregroundStyle(lime)
                            Spacer()
                            Button { connections = true } label: { Image(systemName: "antenna.radiowaves.left.and.right").font(.title3) }
                                .accessibilityLabel("Connect Fitbit and G2")
                        }
                        if let error = store.storageError { notice(error, icon: "externaldrive.badge.exclamationmark") }
                        if store.recoveredWorkout { notice("Workout recovered and paused. Resume when you're ready.", icon: "arrow.counterclockwise") }
                        heartCard
                        HStack(spacing: 12) {
                            metric("TIME", value: HUDFormatter.duration(store.elapsed), unit: store.session?.state == .paused ? "paused" : "active", icon: "timer")
                            metric("DISTANCE", value: store.distance, unit: store.distanceUnit, icon: "location")
                        }
                        HStack(spacing: 12) {
                            metric("AVG PACE", value: store.averagePace, unit: "/\(store.distanceUnit)", icon: "figure.run")
                            metric("PHONE STEPS", value: String(store.session?.phoneSteps ?? 0), unit: "iPhone", icon: "shoeprints.fill")
                        }
                        controls
                        if !store.demo && !store.heartRate.connected {
                            Button("Connect a heart-rate sensor") { connections = true }.buttonStyle(.bordered)
                            if !store.active { Button("Try demo mode") { store.setDemo(true) }.font(.subheadline) }
                        }
                        glassesPreview
                    }
                    .padding(20)
                }
                .background(Color.black)
                .navigationTitle("Air HUD")
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Text("G2 + AIR").font(.caption2.monospaced()).foregroundStyle(.secondary) } }
            }.tabItem { Label("Workout", systemImage: "waveform.path.ecg") }
            HistoryView(store: store).tabItem { Label("History", systemImage: "clock.arrow.circlepath") }
            SettingsView(store: store).tabItem { Label("Settings", systemImage: "slider.horizontal.3") }
        }
        .tint(lime)
        .sheet(isPresented: $connections) { ConnectionsView(heart: store.heartRate, glasses: store.glasses, demo: store.demo) }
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
    private var controls: some View {
        HStack(spacing: 12) {
            if store.active {
                Button(store.session?.state == .paused ? "Resume workout" : "Pause workout") { store.togglePause() }
                    .buttonStyle(.borderedProminent).frame(maxWidth: .infinity)
                Button("Finish", role: .destructive) { store.finish() }.buttonStyle(.bordered)
            } else {
                Button(store.demo ? "Start demo workout" : "Start workout") { store.start() }
                    .buttonStyle(.borderedProminent).frame(maxWidth: .infinity)
            }
        }.controlSize(.large)
    }
    private var glassesPreview: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("G2 DISPLAY", systemImage: "eyeglasses").font(.caption.bold()).tracking(1)
                Spacer()
                Button(store.page.rawValue) { store.togglePage() }.font(.caption)
            }
            Text(store.hudText).font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(lime).frame(maxWidth: .infinity, alignment: .leading)
                .padding(18).background(lime.opacity(0.04), in: RoundedRectangle(cornerRadius: 16))
            G2DisplayStatus(glasses: store.glasses)
            Button("Show on glasses") { store.showHUD() }.font(.caption)
        }.padding(18).background(panel, in: RoundedRectangle(cornerRadius: 22))
    }
    private func notice(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon).font(.caption).foregroundStyle(.orange).padding(12)
    }
}

@MainActor
private struct G2DisplayStatus: View {
    @ObservedObject var glasses: G2Connection
    private var message: String {
        if let error = glasses.lastDisplayError { return error }
        guard glasses.status == .ready else { return "Preview only · connect your G2" }
        if let updated = glasses.lastDisplayUpdate {
            return "Display acknowledged · " + updated.formatted(date: .omitted, time: .standard)
        }
        return "Connected · waiting for display acknowledgement"
    }
    var body: some View {
        Text(message)
            .font(.caption2).foregroundStyle(glasses.lastDisplayError == nil ? Color.secondary : Color.orange)
    }
}

@MainActor
private struct ConnectionsView: View {
    @ObservedObject var heart: HeartRateCentral
    @ObservedObject var glasses: G2Connection
    let demo: Bool
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section("Fitbit Air / Bluetooth heart-rate sensor") {
                    Text(heart.status)
                    Text("In Google Health: Connections → Fitbit Air → Share heart rate → Get started.")
                        .font(.caption).foregroundStyle(.secondary)
                    if demo { Text("Exit demo mode in Settings to pair a real sensor.").foregroundStyle(.orange) }
                    if heart.connected {
                        Button("Disconnect \(heart.selectedName)") { heart.disconnect() }
                    } else {
                        Button(heart.scanning ? "Stop searching" : "Find sensors") { heart.scanning ? heart.stopScan() : heart.scan() }
                            .disabled(demo)
                    }
                    ForEach(heart.devices) { device in
                        Button { heart.connect(device) } label: {
                            HStack { Text(device.name); Spacer(); Text(device.rssi == 0 ? "Available" : "\(device.rssi) dBm").font(.caption).foregroundStyle(.secondary) }
                        }.disabled(demo)
                    }
                }
                Section("Even G2") {
                    Text(glasses.status.rawValue.capitalized)
                    if !glasses.detail.isEmpty { Text(glasses.detail).font(.caption).foregroundStyle(.secondary) }
                    Button(glasses.status == .disconnected || glasses.status == .error ? "Connect G2" : "Disconnect G2") {
                        if glasses.status == .disconnected || glasses.status == .error { glasses.connect() } else { glasses.disconnect() }
                    }
                    Text("Uses an experimental community Bluetooth connection. If pairing fails, close the Even app and retry. Demo readings can also be sent to the glasses.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Connections")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.tint(lime)
    }
}

@MainActor
private struct HistoryView: View {
    @ObservedObject var store: WorkoutStore
    var body: some View {
        NavigationStack {
            List {
                if store.history.isEmpty {
                    ContentUnavailableView("Your next workout starts here", systemImage: "figure.run", description: Text("Finished workouts are stored on this iPhone."))
                }
                ForEach(store.history) { session in
                    NavigationLink {
                        Form {
                            LabeledContent("Duration", value: HUDFormatter.duration(session.activeSeconds))
                            LabeledContent("Average HR", value: session.averageHeartRate.map { "\($0) BPM" } ?? "--")
                            LabeledContent("Maximum HR", value: session.peakHeartRate.map { "\($0) BPM" } ?? "--")
                            LabeledContent("Distance", value: String(format: "%.2f km", session.distanceMeters / 1000))
                            LabeledContent("Phone steps", value: String(session.phoneSteps))
                            Section("Time in zone · measured intervals only") {
                                ForEach(HeartRateZone.allCases, id: \.rawValue) { zone in
                                    LabeledContent(zone.label, value: HUDFormatter.duration(session.zoneSeconds[zone.rawValue]))
                                }
                            }
                            if session.isDemo { Text("Simulated workout · demo data").foregroundStyle(lime) }
                        }.navigationTitle("Workout")
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(session.startedAt, format: .dateTime.month().day().hour().minute()).font(.headline)
                            Text("\(session.isDemo ? "DEMO · " : "")\(HUDFormatter.duration(session.activeSeconds)) · AVG \(session.averageHeartRate.map(String.init) ?? "--") BPM")
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                        }.padding(.vertical, 6)
                    }
                }
            }.navigationTitle("History")
        }
    }
}

@MainActor
private struct SettingsView: View {
    @ObservedObject var store: WorkoutStore
    var body: some View {
        NavigationStack {
            Form {
                Section("Workout") {
                    Toggle("Outdoor GPS · running / walking", isOn: $store.outdoor).disabled(store.active)
                    Toggle("Use miles", isOn: $store.miles)
                    Stepper("Maximum heart rate: \(store.maximumHeartRate)", value: $store.maximumHeartRate, in: 100...240).disabled(store.active)
                    Text("Zones use 50, 60, 70, 80 and 90% of your configured maximum. The maximum is saved with each workout. Pace is the active-time average from iPhone GPS.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Demo") {
                    Toggle("Simulate sensor and workout data", isOn: Binding(get: { store.demo }, set: { store.setDemo($0) })).disabled(store.active)
                    Text("Demo mode labels simulated readings and saved workouts. Finish the current workout before switching modes.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Data sources") {
                    Text("Heart rate: Fitbit Air Bluetooth\nPace and distance: iPhone GPS\nSteps: iPhone motion sensor\nHistory: this iPhone")
                    Text("Fitbit cloud steps, calories and workout history are not connected in this prototype.").font(.caption).foregroundStyle(.secondary)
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
