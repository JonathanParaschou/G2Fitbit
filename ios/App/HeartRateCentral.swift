import AirHUDCore
import Combine
import CoreBluetooth
import Foundation

struct HeartRateDevice: Identifiable {
    let id: UUID
    let name: String
    let rssi: Int
    let peripheral: CBPeripheral
}

/// Independent Bluetooth central: never takes over the Google Health sync protocol.
final class HeartRateCentral: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published private(set) var devices: [HeartRateDevice] = []
    @Published private(set) var status = "Not connected"
    @Published private(set) var scanning = false
    @Published private(set) var connected = false
    @Published private(set) var selectedName = "Fitbit Air"
    var onReading: ((HeartRateMeasurement, Date) -> Void)?
    var onSignalLost: (() -> Void)?

    private var central: CBCentralManager?
    private var selected: CBPeripheral?
    private var wantsConnection = false
    private var pendingScan = false
    private var timeout: DispatchWorkItem?
    private let service = CBUUID(string: "180D")
    private let measurement = CBUUID(string: "2A37")
    private let defaults = UserDefaults.standard

    override init() {
        super.init()
        // Recreate the central early when iOS relaunches us for a restored link.
        if defaults.bool(forKey: "airhud.hr.wanted") {
            wantsConnection = true
            makeCentral()
        }
    }

    private func makeCentral() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: nil, options: [
            CBCentralManagerOptionRestoreIdentifierKey: "dev.airhud.heartrate"
        ])
    }
    func scan() {
        pendingScan = true
        if central == nil { makeCentral() }
        else if central?.state == .poweredOn { beginScan() }
        else { status = "Enable Bluetooth and allow access in Settings" }
    }
    private func beginScan() {
        pendingScan = false; devices = []; scanning = true
        status = "Searching for heart-rate sensors"
        central?.scanForPeripherals(withServices: [service], options: nil)
        for peripheral in central?.retrieveConnectedPeripherals(withServices: [service]) ?? [] {
            add(peripheral, name: peripheral.name ?? "Heart-rate sensor", rssi: 0)
        }
        armTimeout { [weak self] in
            guard let self else { return }
            self.stopScan()
            self.status = self.devices.isEmpty ? "No sensors found. Enable Share heart rate in Google Health." : "Choose your sensor"
        }
    }
    func stopScan() {
        pendingScan = false; scanning = false
        central?.stopScan(); timeout?.cancel(); timeout = nil
    }
    func connect(_ device: HeartRateDevice) {
        disconnect()
        selected = device.peripheral; selectedName = device.name
        wantsConnection = true; defaults.set(true, forKey: "airhud.hr.wanted")
        defaults.set(device.id.uuidString, forKey: "airhud.hr.device")
        selected?.delegate = self
        establishLink()
    }
    private func establishLink() {
        guard wantsConnection, let selected, central?.state == .poweredOn else { return }
        status = "Connecting to \(selectedName)"
        central?.connect(selected, options: nil)
        armTimeout { [weak self] in
            guard let self, !self.connected else { return }
            self.disconnect()
            self.status = "Connection timed out. Enable heart-rate sharing and try again."
        }
    }
    func disconnect() {
        wantsConnection = false; defaults.set(false, forKey: "airhud.hr.wanted")
        stopScan()
        let old = selected; selected = nil
        if let old { central?.cancelPeripheralConnection(old) }
        connected = false; status = "Not connected"; onSignalLost?()
    }
    private func armTimeout(_ action: @escaping () -> Void) {
        timeout?.cancel()
        let item = DispatchWorkItem(block: action); timeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: item)
    }
    private func add(_ peripheral: CBPeripheral, name: String, rssi: Int) {
        devices.removeAll { $0.id == peripheral.identifier }
        devices.append(.init(id: peripheral.identifier, name: name, rssi: rssi, peripheral: peripheral))
        devices.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if pendingScan { beginScan() }
            else if wantsConnection {
                if selected == nil, let raw = defaults.string(forKey: "airhud.hr.device"), let id = UUID(uuidString: raw) {
                    selected = central.retrievePeripherals(withIdentifiers: [id]).first
                    selected?.delegate = self
                }
                if let selected, selected.state == .connected { selected.discoverServices([service]) }
                else { establishLink() }
            }
        case .poweredOff: fail("Bluetooth is off")
        case .unauthorized: fail("Bluetooth access denied. Enable it in Settings.")
        case .unsupported: fail("Bluetooth is unavailable on this device")
        default: break
        }
    }
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        let savedID = defaults.string(forKey: "airhud.hr.device")
        selected = restored.first { $0.identifier.uuidString == savedID }
        selected?.delegate = self
        selectedName = selected?.name ?? "Fitbit Air"
        wantsConnection = defaults.bool(forKey: "airhud.hr.wanted")
    }
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard scanning else { return }
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "Heart-rate sensor"
        add(peripheral, name: name, rssi: RSSI.intValue)
    }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral == selected, wantsConnection else { central.cancelPeripheralConnection(peripheral); return }
        status = "Discovering heart-rate service"
        peripheral.discoverServices([service])
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral == selected else { return }
        timeout?.cancel(); fail(error?.localizedDescription ?? "Could not connect. Try pairing again.")
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral == selected else { return }
        connected = false; onSignalLost?()
        if wantsConnection { establishLink() } else { status = "Not connected" }
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral == selected else { return }
        guard error == nil, let hr = peripheral.services?.first(where: { $0.uuid == service }) else {
            fail(error?.localizedDescription ?? "Sensor has no heart-rate service"); return
        }
        peripheral.discoverCharacteristics([measurement], for: hr)
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral == selected else { return }
        guard error == nil, let characteristic = service.characteristics?.first(where: { $0.uuid == measurement }),
              characteristic.properties.contains(.notify) else {
            fail(error?.localizedDescription ?? "Sensor cannot stream heart rate"); return
        }
        peripheral.setNotifyValue(true, for: characteristic)
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral == selected, characteristic.uuid == measurement else { return }
        guard error == nil, characteristic.isNotifying else { fail("Could not subscribe to heart rate"); return }
        timeout?.cancel(); connected = true; status = "Connected · waiting for reading"
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral == selected, wantsConnection, characteristic.uuid == measurement else { return }
        guard error == nil, let data = characteristic.value else { fail("Heart-rate read failed"); return }
        do {
            let value = try HeartRateMeasurement(data: data)
            status = value.sensorContact == false ? "Check sensor contact" : "Streaming live heart rate"
            onReading?(value, Date())
        } catch { status = "Invalid sensor reading · waiting for next sample"; onSignalLost?() }
    }
    private func fail(_ message: String) {
        timeout?.cancel(); scanning = false; pendingScan = false; central?.stopScan()
        connected = false; status = message; onSignalLost?()
    }
}
