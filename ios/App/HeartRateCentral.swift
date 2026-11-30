import AirHUDCore
import Combine
import CoreBluetooth
import Foundation

struct HeartRateDevice: Identifiable {
    let id: UUID
    let name: String
    let rssi: Int?
    let peripheral: CBPeripheral
}

/// Independent Bluetooth central: never takes over the Google Health sync protocol.
final class HeartRateCentral: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published private(set) var devices: [HeartRateDevice] = []
    @Published private(set) var status = "Not connected"
    @Published private(set) var scanning = false
    @Published private(set) var connected = false
    @Published private(set) var selectedName = "Fitbit Air"
    @Published private(set) var needsRetry = false
    @Published private(set) var wantsConnection = UserDefaults.standard.bool(forKey: "airhud.hr.wanted")
    var onReading: ((HeartRateMeasurement, Date) -> Void)?
    var onSignalLost: (() -> Void)?

    private var central: CBCentralManager?
    private var selected: CBPeripheral?
    private var restoredConnection = false
    private var measurementCharacteristic: CBCharacteristic?
    private var refreshingSubscription = false
    private var pendingScan = false
    private var timeout: DispatchWorkItem?
    private var readingTimeout: DispatchWorkItem?
    private var retryConnection: DispatchWorkItem?
    private var retryDelay: TimeInterval = 5
    private let service = CBUUID(string: "180D")
    private let measurement = CBUUID(string: "2A37")
    private let defaults = UserDefaults.standard
    private var savedIdentifier: UUID? {
        defaults.string(forKey: "airhud.hr.device").flatMap(UUID.init(uuidString:))
    }
    var hasSelectedSensor: Bool { wantsConnection && savedIdentifier != nil }
    var hasSavedSensor: Bool { savedIdentifier != nil }

    override init() {
        super.init()
        // Recreate the central early when iOS relaunches us for a restored link.
        if hasSelectedSensor { makeCentral() }
    }

    private func makeCentral() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: nil, options: [
            CBCentralManagerOptionRestoreIdentifierKey: "dev.airhud.heartrate"
        ])
    }
    func scan() {
        guard !hasSelectedSensor else { return }
        pendingScan = true
        if central == nil { makeCentral() }
        else if central?.state == .poweredOn { beginScan() }
        else { status = "Enable Bluetooth and allow access in Settings" }
    }
    private func beginScan() {
        pendingScan = false; devices = []; scanning = true
        status = wantsConnection ? "Looking for \(selectedName)" : "Searching for heart-rate sensors"
        central?.scanForPeripherals(withServices: [service], options: nil)
        for peripheral in central?.retrieveConnectedPeripherals(withServices: [service]) ?? [] {
            consider(peripheral, name: peripheral.name ?? "Heart-rate sensor", rssi: nil)
        }
        guard scanning else { return }
        armTimeout { [weak self] in
            guard let self else { return }
            self.stopScan()
            if self.wantsConnection {
                self.fail("Sensor not found. Enable Share heart rate in Google Health.")
                return
            }
            self.status = self.devices.isEmpty ? "No sensors found. Enable Share heart rate in Google Health." : "Choose your sensor"
        }
    }
    func stopScan() {
        pendingScan = false; scanning = false
        central?.stopScan(); timeout?.cancel(); timeout = nil
    }
    func connect(_ device: HeartRateDevice) {
        guard device.id != selected?.identifier else { return }
        disconnect()
        selected = device.peripheral; selectedName = device.name
        wantsConnection = true; defaults.set(true, forKey: "airhud.hr.wanted")
        defaults.set(device.id.uuidString, forKey: "airhud.hr.device")
        retryDelay = 5
        selected?.delegate = self
        establishLink()
    }

    func reconnectSavedSensor() {
        guard !wantsConnection, hasSavedSensor else { return }
        stopScan()
        wantsConnection = true
        defaults.set(true, forKey: "airhud.hr.wanted")
        retryDelay = 5
        if let central { centralManagerDidUpdateState(central) }
        else { makeCentral() }
    }

    private func resumeConnection() {
        guard let central, central.state == .poweredOn, wantsConnection, let savedIdentifier else { return }
        retryConnection?.cancel(); retryConnection = nil
        if selected == nil, let peripheral = central.retrievePeripherals(withIdentifiers: [savedIdentifier]).first {
            selected = peripheral
            selectedName = peripheral.name ?? "Fitbit Air"
            peripheral.delegate = self
        }
        let restored = restoredConnection
        restoredConnection = false
        if selected != nil { establishLink(restored: restored) }
        else { beginScan() }
    }
    private func establishLink(restored: Bool = false) {
        guard wantsConnection, let selected, let central, central.state == .poweredOn else { return }
        status = "Connecting to \(selectedName)"
        armTimeout { [weak self] in
            guard let self, !self.connected else { return }
            self.fail("Heart-rate setup timed out. Start Share heart rate and try again.")
        }
        // A device found through retrieveConnectedPeripherals may belong to
        // another app's connection. Only a restored Air HUD link can skip connect.
        if restored, selected.state == .connected { discoverHeartRate(on: selected) }
        else { central.connect(selected, options: nil) }
    }
    func retrySensor() {
        guard needsRetry, connected, let selected, let measurementCharacteristic else { return }
        clearReadingState()
        refreshingSubscription = true
        status = "Refreshing heart-rate subscription"
        armTimeout { [weak self] in self?.reconnectSelectedSensor() }
        selected.setNotifyValue(false, for: measurementCharacteristic)
    }
    private func reconnectSelectedSensor() {
        guard let selected else { return }
        refreshingSubscription = false
        measurementCharacteristic = nil
        status = "Reconnecting to \(selectedName)"
        central?.cancelPeripheralConnection(selected)
        armTimeout { [weak self] in self?.fail("Could not reconnect. Find and select your sensor again.") }
    }
    func rescan() {
        disconnect()
        scan()
    }
    func disconnect() {
        wantsConnection = false; defaults.set(false, forKey: "airhud.hr.wanted")
        clearConnection()
        devices = []
        status = "Not connected"
    }
    private func clearConnection() {
        retryConnection?.cancel(); retryConnection = nil
        pendingScan = false
        restoredConnection = false
        refreshingSubscription = false
        measurementCharacteristic = nil
        stopScan()
        let old = selected; selected = nil
        if let old { central?.cancelPeripheralConnection(old) }
        clearReadingState()
    }
    private func armTimeout(_ action: @escaping () -> Void) {
        timeout?.cancel()
        let item = DispatchWorkItem(block: action); timeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: item)
    }
    private func watchForReading(first: Bool) {
        readingTimeout?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.connected else { return }
            self.status = first ? "Connected · no heart-rate data received" : "Heart-rate stream stopped"
            self.needsRetry = true
            self.onSignalLost?()
        }
        readingTimeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (first ? 15 : 5), execute: item)
    }
    private func clearReadingState() {
        readingTimeout?.cancel()
        readingTimeout = nil
        connected = false
        needsRetry = false
        onSignalLost?()
    }
    private func add(_ peripheral: CBPeripheral, name: String, rssi: Int?) {
        devices.removeAll { $0.id == peripheral.identifier }
        devices.append(.init(id: peripheral.identifier, name: name, rssi: rssi, peripheral: peripheral))
        devices.sort {
            if ($0.rssi != nil) != ($1.rssi != nil) { return $0.rssi != nil }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
    private func consider(_ peripheral: CBPeripheral, name: String, rssi: Int?) {
        guard scanning else { return }
        if wantsConnection {
            guard peripheral.identifier == savedIdentifier else { return }
            stopScan()
            selected = peripheral; selectedName = name
            peripheral.delegate = self
            establishLink()
        } else {
            add(peripheral, name: name, rssi: rssi)
        }
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if pendingScan { beginScan() }
            else { resumeConnection() }
        case .poweredOff: fail("Bluetooth is off")
        case .resetting: fail("Bluetooth is restarting")
        case .unauthorized: fail("Bluetooth access denied. Enable it in Settings.")
        case .unsupported: fail("Bluetooth is unavailable on this device")
        default: break
        }
    }
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        guard wantsConnection else {
            for peripheral in restored { central.cancelPeripheralConnection(peripheral) }
            return
        }
        selected = restored.first { $0.identifier == savedIdentifier }
        for peripheral in restored where peripheral != selected { central.cancelPeripheralConnection(peripheral) }
        restoredConnection = selected != nil
        selected?.delegate = self
        selectedName = selected?.name ?? "Fitbit Air"
    }
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "Heart-rate sensor"
        consider(peripheral, name: name, rssi: RSSI.intValue)
    }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral == selected, wantsConnection else { central.cancelPeripheralConnection(peripheral); return }
        discoverHeartRate(on: peripheral)
    }
    private func discoverHeartRate(on peripheral: CBPeripheral) {
        status = "Discovering heart-rate service"
        peripheral.discoverServices([service])
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral == selected else { return }
        fail(error?.localizedDescription ?? "Could not connect. Try pairing again.")
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral == selected else { return }
        refreshingSubscription = false
        measurementCharacteristic = nil
        clearReadingState()
        if wantsConnection { establishLink() } else { status = "Not connected" }
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral == selected, wantsConnection, peripheral.state == .connected else { return }
        guard error == nil, let hr = peripheral.services?.first(where: { $0.uuid == service }) else {
            fail(error?.localizedDescription ?? "Sensor has no heart-rate service"); return
        }
        peripheral.discoverCharacteristics([measurement], for: hr)
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral == selected, wantsConnection, peripheral.state == .connected else { return }
        guard error == nil, let characteristic = service.characteristics?.first(where: { $0.uuid == measurement }),
              characteristic.properties.contains(.notify) else {
            fail(error?.localizedDescription ?? "Sensor cannot stream heart rate"); return
        }
        measurementCharacteristic = characteristic
        subscribe(on: peripheral, characteristic: characteristic)
    }
    private func subscribe(on peripheral: CBPeripheral, characteristic: CBCharacteristic) {
        status = "Subscribing to heart rate · confirm Bluetooth pairing if prompted"
        peripheral.setNotifyValue(true, for: characteristic)
    }
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard peripheral == selected, wantsConnection, peripheral.state == .connected,
              invalidatedServices.contains(where: { $0.uuid == service }) else { return }
        refreshingSubscription = false
        measurementCharacteristic = nil
        clearReadingState()
        armTimeout { [weak self] in self?.fail("Heart-rate sharing changed. Find and select your sensor again.") }
        discoverHeartRate(on: peripheral)
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral == selected, wantsConnection, peripheral.state == .connected,
              characteristic === measurementCharacteristic else { return }
        if refreshingSubscription {
            refreshingSubscription = false
            guard error == nil, !characteristic.isNotifying else { reconnectSelectedSensor(); return }
            armTimeout { [weak self] in self?.reconnectSelectedSensor() }
            subscribe(on: peripheral, characteristic: characteristic)
            return
        }
        guard error == nil, characteristic.isNotifying else {
            fail(error.map { "Could not subscribe to heart rate: \($0.localizedDescription)" }
                 ?? "Could not subscribe to heart rate")
            return
        }
        beginWaitingForReading()
    }
    private func beginWaitingForReading() {
        guard !connected else { return }
        timeout?.cancel()
        connected = true
        retryDelay = 5
        status = "Subscribed · waiting for first heart-rate reading"
        watchForReading(first: true)
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral == selected, wantsConnection, peripheral.state == .connected,
              characteristic === measurementCharacteristic, !refreshingSubscription else { return }
        guard error == nil, let data = characteristic.value else { fail("Heart-rate read failed"); return }
        timeout?.cancel()
        connected = true
        needsRetry = false
        watchForReading(first: false)
        do {
            let value = try HeartRateMeasurement(data: data)
            status = value.sensorContact == false ? "Check sensor contact" : "Streaming live heart rate"
            onReading?(value, Date())
        } catch { status = "Invalid sensor reading · waiting for next sample"; onSignalLost?() }
    }
    private func fail(_ message: String) {
        clearConnection()
        status = message
        guard wantsConnection, central?.state == .poweredOn else { return }
        let retry = DispatchWorkItem { [weak self] in self?.resumeConnection() }
        retryConnection = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay, execute: retry)
        retryDelay = min(30, retryDelay * 2)
    }
}
