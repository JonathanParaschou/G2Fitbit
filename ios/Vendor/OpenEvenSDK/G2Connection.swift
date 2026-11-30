// Even Realities G2 dual-arm connection manager (CoreBluetooth).
//
// Ported from a verified-working reference implementation. See PROTOCOL.md.
// The mic / LC3 audio stream path is intentionally REMOVED for the g2-bridge v1
// (optional per the spec); everything else - dual-arm connect, the 7-packet auth,
// the 1.5 s heartbeat, sendBoth 18/12 ms pacing, BLE flow control via
// canSendWriteWithoutResponse, EvenHub priming, image tile streaming with the
// sliding ack window, and the native text/list container paths - is kept verbatim.
//
// The glasses are TWO separate BLE peripherals (left + right arm), each exposing
// the Nordic UART Service. Text only renders when sent to BOTH arms, so this
// manager scans for both, connects both, and mirrors text writes to each arm
// (left first, then right). EvenHub traffic (native containers, images) goes to
// the RIGHT ARM ONLY.

import AirHUDCore
import Foundation
import Combine
import CoreBluetooth
import CoreGraphics

enum G2Status: String {
    case disconnected, scanning, connecting, authenticating, ready, error
}

struct HUDNowPlaying: Equatable {
    let text: EvenHub.TrackText
    let cover: CGImage?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.cover === rhs.cover
    }
}

final class G2Connection: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {

    @Published private(set) var status: G2Status = .disconnected
    @Published private(set) var detail: String = ""
    @Published private(set) var lastDisplayError: String?
    @Published private(set) var lastDisplayUpdate: Date?
    @Published private(set) var workoutUsingGraphics = false
    @Published private(set) var autoConnectEnabled = UserDefaults.standard.bool(forKey: "airhud.g2.autoConnect")

    /// Native container event callbacks (optional - a bridge can ignore taps).
    /// onListTap(containerName, rowIndex, itemName) - CLICK on a list row.
    var onListTap: ((String, Int, String) -> Void)?
    /// onTextTap(containerName) - CLICK on a text container.
    var onTextTap: ((String) -> Void)?
    /// onPageEvent(containerName, osEventType) - scroll / foreground / exit etc.
    var onPageEvent: ((String, Int) -> Void)?
    /// onDoubleTap() - a physical double-tap on the glasses (SYS event type 3).
    var onDoubleTap: (() -> Void)?

    // ---- per-arm state ------------------------------------------------------
    private final class Arm {
        let side: String                 // "L" or "R"
        var peripheral: CBPeripheral?
        var write: CBCharacteristic?     // control/teleprompter write (…2E5401)
        var displayWrite: CBCharacteristic?  // binary image/render channel (…2E6401)
        var notify: CBCharacteristic?
        var ready = false                // characteristics discovered + notify on
        var servicesTotal = 0            // GATT enumeration progress
        var servicesDone = 0
        var frameAssembler = G2FrameAssembler()
        init(_ s: String) { side = s }

        func resetTransport() {
            frameAssembler.reset()
            write = nil; displayWrite = nil; notify = nil
            ready = false; servicesDone = 0; servicesTotal = 0
        }
    }
    private let left  = Arm("L")
    private let right = Arm("R")
    private var arms: [Arm] { [left, right] }

    private var central: CBCentralManager?
    private var heartbeatTask: Task<Void, Never>?
    private var displayRefreshTask: Task<Void, Never>?
    private var lastText: String?
    private var userDisconnected: Bool { !autoConnectEnabled }
    private var savedArms = UserDefaults.standard.dictionary(forKey: "airhud.g2.arms") as? [String: String] ?? [:]
    private var retryConnection: DispatchWorkItem?
    private var retryDelay: TimeInterval = 5
    var hasSavedPair: Bool { savedArms["L"] != nil && savedArms["R"] != nil }
    private var scanTimeout: DispatchWorkItem?
    private var wantsScan = false
    private var authenticationTask: Task<Void, Never>?
    private var connectionGeneration = UUID()
    private var connectionDeadline: DispatchWorkItem?

    override init() {
        super.init()
        if autoConnectEnabled { startConnectionAttempt() }
    }

    private func log(_ m: String) { /* Enable locally when diagnosing protocol issues. */ }
    private func setStatus(_ s: G2Status, _ d: String = "") { status = s; detail = d }

    private func armFor(_ p: CBPeripheral) -> Arm? {
        if left.peripheral?.identifier == p.identifier { return left }
        if right.peripheral?.identifier == p.identifier { return right }
        return nil
    }

    // ---- connect / scan -----------------------------------------------------
    func connect() {
        guard status == .disconnected || status == .error else { return }
        autoConnectEnabled = true
        UserDefaults.standard.set(true, forKey: "airhud.g2.autoConnect")
        retryDelay = 5
        startConnectionAttempt()
    }

    func findAnotherPair() {
        disconnect()
        savedArms.removeAll()
        UserDefaults.standard.removeObject(forKey: "airhud.g2.arms")
        connect()
    }

    private func startConnectionAttempt() {
        guard autoConnectEnabled else { return }
        clearConnection()
        setStatus(.scanning)
        armConnectionDeadline()
        wantsScan = true
        if central == nil {
            central = CBCentralManager(delegate: self, queue: nil)   // nil → main queue
        } else if central?.state == .poweredOn {
            beginScan()
        } else if let central {
            centralManagerDidUpdateState(central)
        }
    }

    private func connectionFailed(_ message: String) {
        clearConnection()
        setStatus(.error, message)
        guard autoConnectEnabled, central?.state == .poweredOn else { return }
        let retry = DispatchWorkItem { [weak self] in self?.startConnectionAttempt() }
        retryConnection = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay, execute: retry)
        retryDelay = min(30, retryDelay * 2)
    }

    private func beginScan() {
        wantsScan = false
        guard let central, autoConnectEnabled else { return }

        // An arm that iOS already holds a connection to (shows as "Connected" in
        // Settings → Bluetooth) is NEVER reported by scanForPeripherals. Adopt
        // those first, then scan only for whatever's left.
        adoptConnected()
        if hasSavedPair {
            let ids = savedArms.values.compactMap { UUID(uuidString: $0) }
            for peripheral in central.retrievePeripherals(withIdentifiers: ids) {
                if let arm = slot(for: peripheral, name: peripheral.name ?? "") { attach(peripheral, to: arm) }
            }
        }
        if left.peripheral != nil && right.peripheral != nil {
            log("both arms already connected - adopted, no scan needed")
            return
        }

        log("scanning for remaining arm(s)… (have L:\(left.peripheral != nil) R:\(right.peripheral != nil))")
        central.scanForPeripherals(withServices: [G2Protocol.serviceUUID],
                                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        let t = DispatchWorkItem { [weak self] in
            guard let self, !(self.left.ready && self.right.ready) else { return }
            self.connectionFailed("G2 not found. Wake the glasses and check the Even app.")
        }
        scanTimeout = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: t)
    }

    private func armConnectionDeadline() {
        connectionDeadline?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.status != .ready, !self.userDisconnected else { return }
            self.connectionFailed("G2 connection timed out. Check that both arms are awake.")
        }
        connectionDeadline = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: item)
    }

    /// Pick a slot for a peripheral by its name; nil if both slots are taken.
    private func slot(for peripheral: CBPeripheral, name: String) -> Arm? {
        if hasSavedPair {
            return arms.first { $0.peripheral == nil && savedArms[$0.side] == peripheral.identifier.uuidString }
        }
        guard name.localizedCaseInsensitiveContains("Even"), armFor(peripheral) == nil else { return nil }
        let upper = name.uppercased()
        if upper.contains("_L_") || upper.contains("LEFT")  { return left.peripheral == nil ? left : nil }
        if upper.contains("_R_") || upper.contains("RIGHT") { return right.peripheral == nil ? right : nil }
        if left.peripheral == nil { return left }
        if right.peripheral == nil { return right }
        return nil
    }

    private func attach(_ peripheral: CBPeripheral, to arm: Arm) {
        arm.peripheral = peripheral
        peripheral.delegate = self
        central?.connect(peripheral, options: nil)
        setStatus(.connecting, left.peripheral == nil ? "Waiting for left arm" : right.peripheral == nil ? "Waiting for right arm" : "Connecting both arms")
    }

    /// Adopt arms iOS is already connected to (scan won't surface those).
    private func adoptConnected() {
        guard let central else { return }
        let connected = central.retrieveConnectedPeripherals(withServices: [G2Protocol.serviceUUID])
        for p in connected {
            let name = p.name ?? ""
            if let arm = slot(for: p, name: name) { attach(p, to: arm) }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if wantsScan { beginScan() }
            else if autoConnectEnabled, status == .disconnected || status == .error { startConnectionAttempt() }
        case .poweredOff:   connectionFailed("Bluetooth is off")
        case .resetting:    connectionFailed("Bluetooth is restarting")
        case .unauthorized: connectionFailed("Bluetooth permission denied")
        case .unsupported:  connectionFailed("Bluetooth is unavailable on this device")
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = peripheral.name ?? advName ?? ""
        guard autoConnectEnabled, let arm = slot(for: peripheral, name: name) else { return }
        attach(peripheral, to: arm)

        if left.peripheral != nil && right.peripheral != nil {
            central.stopScan()
            scanTimeout?.cancel()
            log("both arms found - stopping scan")
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard armFor(peripheral) != nil, !userDisconnected else { central.cancelPeripheralConnection(peripheral); return }
        let arm = armFor(peripheral)
        log("\(arm?.side ?? "?") didConnect - discovering ALL services")
        peripheral.discoverServices(nil)   // enumerate everything to map the real GATT
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard armFor(peripheral) != nil else { return }
        connectionFailed(error?.localizedDescription ?? "Could not connect to G2")
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard let arm = armFor(peripheral), autoConnectEnabled else { return }
        let side = arm === left ? "Left" : "Right"
        guard status == .ready, central.state == .poweredOn else {
            connectionFailed("\(side) arm disconnected. Trying again automatically.")
            return
        }
        // Keep the other arm's connection and let Core Bluetooth wait for the lost arm.
        arm.resetTransport()
        resetSession()
        setStatus(.connecting, "Reconnecting \(side.lowercased()) arm")
        armConnectionDeadline()
        central.connect(peripheral, options: nil)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let arm = armFor(peripheral) else { return }
        if let error { connectionFailed(error.localizedDescription); return }
        let services = peripheral.services ?? []
        arm.servicesTotal = services.count
        arm.servicesDone = 0
        log("\(arm.side) services (\(services.count)): \(services.map { $0.uuid.uuidString }.joined(separator: ", "))")
        for svc in services { peripheral.discoverCharacteristics(nil, for: svc) }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let arm = armFor(peripheral) else { return }
        if let error { log("\(arm.side) char discovery error on \(service.uuid): \(error.localizedDescription)") }

        for ch in service.characteristics ?? [] {
            let props = propString(ch.properties)
            log("\(arm.side)   svc \(short(service.uuid)) char \(short(ch.uuid)) [\(props)]")

            // Subscribe to ANY characteristic that can notify/indicate, so we
            // capture the glasses' responses regardless of which channel they use.
            if ch.properties.contains(.notify) || ch.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: ch)   // subscribe to all, capture every reply
                let u = ch.uuid.uuidString.uppercased()
                if u.contains("2E5402") { arm.notify = ch }       // the control-channel notify
                else if arm.notify == nil { arm.notify = ch }
            }
            // Pick a write target: prefer the proprietary 2760 write char (…5401),
            // else the first writable characteristic we see.
            let canWrite = ch.properties.contains(.writeWithoutResponse)
            if canWrite {
                let u = ch.uuid.uuidString.uppercased()
                if u.contains("2E5401") { arm.write = ch }            // control/teleprompter write
                else if u.contains("2E6401") { arm.displayWrite = ch } // binary image/render channel
                else if arm.write == nil { arm.write = ch }
            }
        }

        arm.servicesDone += 1
        guard arm.servicesDone >= arm.servicesTotal else { return }   // wait for full enumeration

        log("\(arm.side) GATT enumerated - write=\(arm.write.map { short($0.uuid) } ?? "NONE") notify=\(arm.notify.map { short($0.uuid) } ?? "NONE")")
        updateReadiness(arm)
    }

    private func updateReadiness(_ arm: Arm) {
        guard arm.servicesTotal > 0, arm.servicesDone >= arm.servicesTotal else { return }
        arm.ready = arm.write != nil && arm.notify?.isNotifying == true
        if left.ready && right.ready, status != .authenticating, status != .ready {
            log("BOTH ARMS READY - authenticating")
            setStatus(.authenticating, "both arms")
            authenticationTask?.cancel()
            authenticationTask = Task { @MainActor in await self.authenticate() }
        } else if arm.ready, status != .authenticating, status != .ready {
            setStatus(.connecting, "waiting for \(left.ready ? "R" : "L") arm")
        } else if arm.write == nil {
            connectionFailed("\(arm.side): no writable characteristic")
        }
    }

    private func short(_ u: CBUUID) -> String {
        let s = u.uuidString
        return s.count > 8 ? "…\(s.suffix(6))" : s
    }
    private func propString(_ p: CBCharacteristicProperties) -> String {
        var out: [String] = []
        if p.contains(.read) { out.append("read") }
        if p.contains(.write) { out.append("write") }
        if p.contains(.writeWithoutResponse) { out.append("writeNR") }
        if p.contains(.notify) { out.append("notify") }
        if p.contains(.indicate) { out.append("indicate") }
        return out.joined(separator: ",")
    }

    // ---- notifications ------------------------------------------------------
    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error { log("notify error: \(error.localizedDescription)"); return }
        guard let value = characteristic.value, let arm = armFor(peripheral) else { return }
        let bytes = [UInt8](value)

        log("◀ \(armFor(peripheral)?.side ?? "?") [\(short(characteristic.uuid))] recv (\(bytes.count)): \(hex(bytes))")
        // Decode EvenHub responses (RX sid 0xE0) so we can see accept/reject reasons.
        if let message = arm.frameAssembler.ingest(bytes), message.service == EvenHub.sid {
            let pb = message.payload
            let flag = message.flag
            // Async events (flag 0x01/0x06: OS_NOTIFY / OS_PRIVATE) carry no matching
            // MagicRandom - dispatch them as taps, NOT as ack resolutions. Everything
            // else is a request ack → resolve the pending AckBox.
            if (flag == 0x01 || flag == 0x06), let ev = EvenHub.parseEvent(pb) {
                log("    ↳ EvenHub event \(ev)")
                DispatchQueue.main.async { self.dispatchEvent(ev) }
            } else if flag == EvenHub.flagResponse, arm === right {
                let r = EvenHub.parseResponse(pb)
                log("    ↳ \(EvenHub.describeResponse(pb))")
                if let box = pendingAcks[r.magic], box.responseCommand == r.cmd {
                    pendingAcks.removeValue(forKey: r.magic)
                    box.resolve(r.acknowledgedResult)
                }
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        log("\(armFor(peripheral)?.side ?? "?") notify \(characteristic.isNotifying ? "ENABLED" : "disabled")\(error.map { " - \($0.localizedDescription)" } ?? "")")
        guard let arm = armFor(peripheral), characteristic === arm.notify else { return }
        if let error {
            connectionFailed(error.localizedDescription); return
        }
        updateReadiness(arm)
    }

    /// Route a decoded native container event to the right callback.
    /// CLICK_EVENT==0 → activation; everything else → onPageEvent / lifecycle.
    // The firmware DOUBLE-DELIVERS one physical tap (2-3 identical CLICK events
    // back-to-back) - without a cooldown, one tap navigates several screens. And a
    // double-tap arrives as a SYS event (type 3), not a list/text click. So: scan
    // DOUBLE_CLICK from ANY channel first → back (gated), and gate single taps.
    private var lastTapAt = Date.distantPast
    private var lastBackAt = Date.distantPast
    private func tapGate() -> Bool {
        let n = Date(); if n.timeIntervalSince(lastTapAt) < 0.35 { return false }; lastTapAt = n; return true
    }
    private func backGate() -> Bool {
        let n = Date(); if n.timeIntervalSince(lastBackAt) < 0.45 { return false }; lastBackAt = n; return true
    }

    private func dispatchEvent(_ ev: EvenHub.InEvent) {
        // 1) DOUBLE_CLICK (eventType 3) from list / text / sys = back. Scanned first.
        let isDouble: Bool
        switch ev {
        case .listClick(_, _, _, 3), .textClick(_, 3), .sysEvent(3, _): isDouble = true
        default: isDouble = false
        }
        if isDouble { if backGate() { onDoubleTap?() }; return }

        switch ev {
        case .listClick(let name, let index, let itemName, let type):
            if type == 0 { if tapGate() { onListTap?(name, index, itemName) } }  // dedup duplicates
            else { onPageEvent?(name, type) }                                     // swipe/scroll
        case .textClick(let name, let type):
            if type == 0 { if tapGate() { onTextTap?(name) } } else { onPageEvent?(name, type) }
        case .sysEvent(let type, _):
            // FOREGROUND_EXIT(5)/ABNORMAL_EXIT(6)/SYSTEM_EXIT(7): page torn down.
            if type == 5 || type == 6 || type == 7 {
                evenHubPrimed = false; nativeCreated = false; resetWorkoutLayout()
                lastListRows.removeAll(); lastTextContent.removeAll(); nativeShape = .none
                heartbeatTask?.cancel(); heartbeatTask = nil
            }
            if type == 0, workoutUsingGraphics, tapGate() { onTextTap?("hudInput") }
            else { onPageEvent?("", type) }
        case .privateEvent(let name, _, let eventData):
            onPageEvent?(name, eventData)
        case .other:
            break
        }
    }

    // ---- authentication (protobuf over the proprietary channel) -------------
    @MainActor
    private func authenticate() async {
        let generation = connectionGeneration
        let ts = Int(Date().timeIntervalSince1970)
        for pkt in G2Protocol.authPackets(timestamp: ts) {
            guard !Task.isCancelled, generation == connectionGeneration, !userDisconnected else { return }
            await sendBoth(pkt)
            await sleep(100)
        }
        await sleep(500)
        guard !Task.isCancelled, generation == connectionGeneration, left.ready, right.ready, !userDisconnected else { return }
        if let leftID = left.peripheral?.identifier, let rightID = right.peripheral?.identifier {
            savedArms = ["L": leftID.uuidString, "R": rightID.uuidString]
            UserDefaults.standard.set(savedArms, forKey: "airhud.g2.arms")
        }
        retryDelay = 5
        setStatus(.ready)
        connectionDeadline?.cancel(); connectionDeadline = nil
        log("authenticated - READY")
        startHeartbeat()
    }

    // ---- text display (teleprompter, exact reference flow) ------------------
    /// Public entry: render `text` and keep it on the lens. The G2 teleprompter
    /// view times out on its own after ~18s, so we re-send periodically until the
    /// text changes or we disconnect. (BLE stays up the whole time via the
    /// heartbeat - this refresh is purely to keep the teleprompter VIEW alive.)
    @MainActor
    func displayText(_ text: String) async {
        imageMode = false                // switch out of image mode → text heartbeat
        lastText = text
        await sendTeleprompter(text)
        startDisplayRefresh()
    }

    func clearDisplay() {
        lastText = nil
        displayRefreshTask?.cancel(); displayRefreshTask = nil
    }

    private func startDisplayRefresh() {
        displayRefreshTask?.cancel()
        // The G2 teleprompter VIEW times out ~18s and only a content re-send
        // resets it, so re-send before then.
        displayRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 11_000_000_000)
                guard let self, let t = self.lastText, self.left.ready, self.right.ready else { continue }
                self.log("display refresh")
                await self.sendTeleprompter(t)
            }
        }
    }

    @MainActor
    private func sendTeleprompter(_ text: String) async {
        guard left.ready && right.ready else { log("displayText: arms not ready"); return }
        guard !imageMode else { log("sendTeleprompter skipped - image mode"); return }

        heartbeatTask?.cancel(); heartbeatTask = nil   // don't interleave with the flow
        let pages = G2Protocol.formatText(text)
        let totalLines = G2Protocol.inputLineCount(text)
        log("displayText: \(pages.count) pages, \(totalLines) input lines")

        var seq: UInt8 = 0x08
        var msgId = 0x14

        await sendBoth(G2Protocol.displayConfig(seq: seq, msgId: msgId)); seq &+= 1; msgId += 1
        await sleep(150)
        await sendBoth(G2Protocol.teleprompterInit(seq: seq, msgId: msgId, totalLines: totalLines)); seq &+= 1; msgId += 1
        await sleep(300)

        // Pages 0-9
        for i in 0..<min(10, pages.count) {
            await sendBoth(G2Protocol.contentPage(seq: seq, msgId: msgId, pageNum: i, text: pages[i])); seq &+= 1; msgId += 1
            await sleep(45)
        }
        // Mid-stream marker
        await sendBoth(G2Protocol.marker(seq: seq, msgId: msgId)); seq &+= 1; msgId += 1
        await sleep(45)
        // Pages 10-11
        if pages.count > 10 {
            for i in 10..<min(12, pages.count) {
                await sendBoth(G2Protocol.contentPage(seq: seq, msgId: msgId, pageNum: i, text: pages[i])); seq &+= 1; msgId += 1
                await sleep(100)
            }
        }
        // Sync trigger - activates rendering
        await sendBoth(G2Protocol.sync(seq: seq, msgId: msgId)); seq &+= 1; msgId += 1
        await sleep(45)
        // Remaining pages 12+
        if pages.count > 12 {
            for i in 12..<pages.count {
                await sendBoth(G2Protocol.contentPage(seq: seq, msgId: msgId, pageNum: i, text: pages[i])); seq &+= 1; msgId += 1
                await sleep(100)
            }
        }
        log("displayText: done")
        startHeartbeat()
    }

    // ---- image display (EvenHub container protocol) -------------------------
    //
    // A sliding window of in-flight Cmd=3 acks (throughput), BLE flow control via
    // canSendWriteWithoutResponse (no TX overflow → no reassembly abort), per-tile
    // fingerprint dedup, ack-miss tolerance, and a stuck-session jump
    // (MapSessionId += 2) + re-prime on a wedged stream. EvenHub traffic is
    // RIGHT ARM ONLY.
    private var evenHubPrimed = false
    private var imageMode = false
    private var nativeMode = false            // a native list/text container is the live page
    private var warmedUp = false

    // Native HUD dedup caches (skip a re-send when content is unchanged).
    private var lastListRows: [String: [String]] = [:]
    private var lastTextContent: [String: String] = [:]
    private var workoutLayoutActive = false
    private var renderedWorkoutTiles: [Int: WorkoutTileContent] = [:]
    private enum NativeShape { case none, list, text }
    private var nativeShape: NativeShape = .none   // current shape of the single HUD container
    // Names already CREATEd in this EvenHub session (Cmd=0 once, Cmd=7 thereafter).
    private var nativeListName = "hud"      // single full-lens container, list↔text in place
    private var nativeCreated = false
    private var ehSeq: UInt8 = 0
    private var ehMagic = 1
    private var ehSession = 1
    private var ehNeedsJump = false           // bump MapSessionId by 2 to escape a poisoned session
    private var ehAckMisses = 0               // lifetime counter (diagnostic)
    private let ehWindow = 4                   // in-flight Cmd=3 acks
    private var tileFP: [Int: Int] = [:]       // containerId → last-streamed bmp fingerprint
    private var lastRenderFP = 0               // whole-frame dedup

    /// BLE write chunk sized to the negotiated MTU (frames bigger than the MTU
    /// are silently dropped → reassembly abort). 8 = envelope header.
    private var ehChunk: Int {
        let maxW = right.peripheral?.maximumWriteValueLength(for: .withoutResponse) ?? 180
        return max(2, min(232, maxW - 8))
    }

    private func nextEhSeq() -> UInt8 { defer { ehSeq = ehSeq &+ 1 }; return ehSeq }
    private func nextMagic() -> Int { defer { ehMagic = ehMagic >= 120 ? 1 : ehMagic + 1 }; return ehMagic }
    /// Next MapSessionId. Steps by 2 after a wedge so the new session does not
    /// inherit the aborted session's poisoned buffers (stuck-session trap).
    private func nextSession() -> Int {
        let step = ehNeedsJump ? 2 : 1; ehNeedsJump = false
        ehSession += step
        if ehSession >= 250 { ehSession = 2 }
        return ehSession
    }
    private func fp(_ b: [UInt8]) -> Int { var h = Hasher(); h.combine(b); return h.finalize() }
    /// EvenHub result codes: success is EVEN (createOK=0, imageOK=4, rebuildOK=6,
    /// textOK=8, shutdownOK=10, heartbeatOK=12); failure is ODD (1/5/7/9/11).
    private func ehOK(_ r: Int?) -> Bool { (r ?? 1) % 2 == 0 }

    /// One pending EvenHub ack. Resolves once, from either the notify handler or
    /// the timeout, whichever is first. All access is on the main (CB) queue, so
    /// no isolation is needed - matching the surrounding delegate callbacks.
    final class AckBox {
        let responseCommand: Int
        private var value: Int?
        private var resolved = false
        private var cont: CheckedContinuation<Int?, Never>?
        var timeout: Task<Void, Never>?            // torn down the instant the real ack lands
        init(command: Int) { responseCommand = command + 1 }
        func resolve(_ r: Int?) {
            guard !resolved else { return }
            resolved = true; value = r
            timeout?.cancel(); timeout = nil
            if let c = cont { cont = nil; c.resume(returning: r) }
        }
        func wait() async -> Int? {
            if resolved { return value }
            return await withCheckedContinuation { (c: CheckedContinuation<Int?, Never>) in
                if resolved { c.resume(returning: value) } else { cont = c }
            }
        }
    }
    private var pendingAcks: [Int: AckBox] = [:]

    // ---- BLE flow control (right arm) ---------------------------------------
    // write-without-response is silently DROPPED when the iOS TX queue is full,
    // with no error - the cause of the E0 02 reassembly abort under a burst.
    // Honor canSendWriteWithoutResponse / peripheralIsReady so we drain at the
    // radio's pace instead of overflowing it.
    private var txReadyConts: [CheckedContinuation<Void, Never>] = []

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard peripheral === right.peripheral else { return }
        let conts = txReadyConts; txReadyConts.removeAll()
        for c in conts { c.resume() }
    }

    @MainActor
    private func writeRightFlow(_ data: [UInt8]) async {
        guard let p = right.peripheral, let w = right.write else { return }
        let generation = connectionGeneration
        // Bail (don't re-park) if the arm drops mid-burst - peripheralIsReady will
        // never fire for a disconnected peripheral, so re-suspending would hang the
        // whole stream chain. disconnect() resumes any parked waiter; this guard
        // makes the resumed task fall through instead of re-appending.
        while generation == connectionGeneration, !Task.isCancelled,
              p.state == .connected, !p.canSendWriteWithoutResponse {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                if p.canSendWriteWithoutResponse || p.state != .connected { c.resume() }
                else { txReadyConts.append(c) }
            }
        }
        guard generation == connectionGeneration, !Task.isCancelled, p.state == .connected else { return }
        p.writeValue(Data(data), for: w, type: .withoutResponse)
    }

    /// Fire one EvenHub message (right arm, flow-controlled) and return its ack
    /// box WITHOUT awaiting - the caller decides when to drain (sliding window).
    /// The timeout is armed only AFTER the frames are written, so backpressure
    /// can't time the ack out before the firmware has even seen the message.
    @MainActor
    private func fireEvenHub(_ pb: [UInt8], command: Int, magic: Int, timeoutMs: Int,
                            frameDelayMs: UInt64 = 0) async -> AckBox {
        let box = AckBox(command: command)
        let generation = connectionGeneration
        pendingAcks[magic] = box
        let frames = G2Protocol.framePb(seq: nextEhSeq(), sid: EvenHub.sid, flag: EvenHub.flagRequest, pb, chunk: ehChunk)
        for (index, frame) in frames.enumerated() {
            guard generation == connectionGeneration, !Task.isCancelled else { break }
            await writeRightFlow(frame)
            if frameDelayMs > 0, index + 1 < frames.count { await sleep(frameDelayMs) }
        }
        guard pendingAcks[magic] === box else { return box }
        if Task.isCancelled {
            pendingAcks.removeValue(forKey: magic)
            box.resolve(nil)
            return box
        }
        box.timeout = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
            if pendingAcks[magic] === box { pendingAcks.removeValue(forKey: magic); box.resolve(nil) }
        }
        return box
    }

    /// One-shot fire-and-wait (prelude / create).
    @MainActor
    private func sendEvenHubAck(_ pb: [UInt8], command: Int, magic: Int) async -> Int? {
        await fireEvenHub(pb, command: command, magic: magic, timeoutMs: 3000).wait()
    }

    /// 2×2 image-container grid covering the full 576×288 lens. Declared once.
    private let grid: [EvenHub.ImageContainer] = [
        .init(id: 10, name: "t0", x: 0,   y: 0,   w: 288, h: 144),
        .init(id: 11, name: "t1", x: 288, y: 0,   w: 288, h: 144),
        .init(id: 12, name: "t2", x: 0,   y: 144, w: 288, h: 144),
        .init(id: 13, name: "t3", x: 288, y: 144, w: 288, h: 144),
    ]

    /// Prelude + create the 4-tile image page (mandatory; primes the plugin task).
    /// Does NOT start the heartbeat - callers manage that around the stream burst.
    @MainActor
    private func primeEvenHub() async {
        if nativeCreated {                              // native page is up → tear it down first
            let m = nextMagic()
            _ = await fireEvenHub(EvenHub.shutDown(magic: m), command: EvenHub.Cmd.shutdown, magic: m, timeoutMs: 1500).wait()
            nativeCreated = false; nativeMode = false; evenHubPrimed = false
            lastListRows.removeAll(); lastTextContent.removeAll(); nativeShape = .none
            await sleep(150)
        }
        guard !evenHubPrimed else { return }
        log("EvenHub prime: prelude + create 2×2 grid (MTU chunk \(ehChunk))")
        writeTo(right, EvenHub.prelude)                  // sid 0x01 app-launch, right arm only
        await sleep(500)
        let cr = await sendEvenHubAck(EvenHub.createStartupPageImages(grid), command: EvenHub.Cmd.create, magic: 201)
        log("create ack: \(cr.map { $0 == 0 ? "createOK" : "result=\($0)" } ?? "no-ack")")
        evenHubPrimed = true
        imageMode = true
        await sleep(200)
    }

    // ---- native list/text container (fast, tappable; no image streaming) ----
    //
    // CREATE the page ONCE per session, then flip list↔text in place via Cmd=7
    // rebuild (and stream cheap Cmd=5 text upgrades). EvenHub traffic is RIGHT
    // ARM ONLY. Heartbeat (Cmd=12) gates on evenHubPrimed.

    /// Prelude + Cmd=0 CREATE the native page (idempotent). Switches the
    /// connection into native mode and out of image mode.
    @MainActor
    private func primeNative(texts: [EvenHub.TextProp]? = nil) async {
        guard !nativeCreated else { return }
        let generation = connectionGeneration
        // CREATE the page exactly ONCE per session. Do NOT shut down / recreate on
        // navigation - a shutdown makes the firmware fire SYSTEM_EXIT and the
        // recreated page loses tap-event focus (taps die after one screen).
        log("EvenHub prime (native): prelude + create single full-lens container")
        if !evenHubPrimed {
            await writeRightFlow(EvenHub.prelude)           // sid 0x01 app-launch, right arm only
            await sleep(500)
        }
        guard generation == connectionGeneration, !userDisconnected, !Task.isCancelled else { return }
        let magic = nextMagic()
        let pb = texts.map { EvenHub.createPage(texts: $0, magic: magic) }
            ?? EvenHub.createList(name: nativeListName, items: ["…"], magic: magic)
        let cr = await sendEvenHubAck(pb, command: EvenHub.Cmd.create, magic: magic)
        log("native create ack: \(cr.map { $0 == 0 ? "createOK" : "result=\($0)" } ?? "no-ack")")
        guard right.ready, !userDisconnected, generation == connectionGeneration, !Task.isCancelled else { return }
        switch cr {
        case 0: break
        case let code?:
            lastDisplayError = "G2 rejected display setup (code \(code))."
            return
        case nil:
            lastDisplayError = "G2 did not acknowledge display setup."
            return
        }
        evenHubPrimed = true
        nativeMode = true
        imageMode = false
        nativeCreated = true             // create-once; only re-prime after a real SYSTEM_EXIT
        if let texts {
            for text in texts { lastTextContent[text.name] = text.content }
            nativeShape = .text
            lastDisplayUpdate = Date()
            lastDisplayError = nil
        }
        await sleep(200)
    }

    /// CREATE-or-REBUILD the visible list (Cmd=7 after prime).
    @MainActor
    func displayList(name: String, rows: [String]) async {
        await updateList(name: name, rows: rows)
    }

    /// Cmd=7 rebuild a list container (same name). Deduped.
    @MainActor
    func updateList(name: String, rows: [String]) async {
        await enqueueStream { [weak self] in await self?.updateListImpl(name: name, rows: rows) }
    }

    @MainActor
    private func updateListImpl(name: String, rows: [String]) async {
        guard right.ready else { log("updateList: right arm not ready"); return }
        heartbeatTask?.cancel(); heartbeatTask = nil
        defer { startHeartbeat() }
        await primeNative()
        guard nativeCreated, !Task.isCancelled else { return }
        // Dedup ONLY when this container is already foreground - otherwise a screen
        // switch (e.g. Back from text) with unchanged rows would be skipped and
        // strand the user on the previous container.
        if nativeShape == .list && lastListRows[name] == rows {
            log("updateList \(name): deduped"); return
        }
        let magic = nextMagic()
        let pb = EvenHub.rebuildList(name: name, items: rows, magic: magic)
        let r = await sendEvenHubAck(pb, command: EvenHub.Cmd.rebuild, magic: magic)
        if ehOK(r) { lastListRows[name] = rows; lastTextContent[name] = nil; nativeShape = .list }
        log("updateList \(name) (\(rows.count) rows): result=\(r.map(String.init) ?? "no-ack")\(ehOK(r) ? " OK" : "")")
    }

    /// Cmd=7 switch the container to a TEXT shape with content.
    @MainActor
    func showText(name: String, content: String) async {
        await enqueueStream { [weak self] in await self?.showTextImpl(name: name, content: content) }
    }

    @MainActor
    private func showTextImpl(name: String, content: String) async {
        guard right.ready, status == .ready, !userDisconnected else { return }
        let generation = connectionGeneration
        heartbeatTask?.cancel(); heartbeatTask = nil
        defer { if generation == connectionGeneration { startHeartbeat() } }
        let needsCreate = !nativeCreated
        await primeNative(texts: [.init(id: 1, name: name, padding: 4, capture: true, content: content.isEmpty ? "·" : content)])
        guard !needsCreate, nativeCreated, generation == connectionGeneration, !Task.isCancelled else { return }
        let magic = nextMagic()
        let pb = EvenHub.rebuildText(name: name, content: content, captureEvents: true, magic: magic)
        let r = await sendEvenHubAck(pb, command: EvenHub.Cmd.rebuild, magic: magic)
        guard generation == connectionGeneration, !userDisconnected else { return }
        if ehOK(r) {
            lastTextContent[name] = content; lastListRows[name] = nil; nativeShape = .text
            lastDisplayUpdate = Date(); lastDisplayError = nil
        } else {
            lastDisplayError = r.map { "G2 rejected display rebuild (code \($0))." }
                ?? "G2 did not acknowledge display rebuild."
        }
        log("showText \(name) (\(content.utf8.count)B): result=\(r.map(String.init) ?? "no-ack")\(ehOK(r) ? " OK" : "")")
    }

    /// Cmd=5 in-place text upgrade (cheap, flicker-free). Deduped.
    @MainActor
    func updateText(name: String, content: String) async {
        await enqueueStream { [weak self] in await self?.updateTextImpl(name: name, content: content) }
    }

    @MainActor
    private func updateTextImpl(name: String, content: String) async {
        guard right.ready, status == .ready, !userDisconnected else { return }
        if !nativeCreated || nativeShape != .text || lastDisplayError != nil {
            await showTextImpl(name: name, content: content)
            return
        }
        guard lastTextContent[name] != content else { return }
        let generation = connectionGeneration
        heartbeatTask?.cancel(); heartbeatTask = nil
        defer { if generation == connectionGeneration { startHeartbeat() } }
        let magic = nextMagic()
        let pb = EvenHub.textUpgrade(name: name, content: content, magic: magic)
        let r = await sendEvenHubAck(pb, command: EvenHub.Cmd.updateText, magic: magic)
        guard generation == connectionGeneration, !userDisconnected else { return }
        if ehOK(r) {
            lastTextContent[name] = content; lastDisplayUpdate = Date(); lastDisplayError = nil
        } else {
            lastDisplayError = r.map { "G2 rejected the text update (code \($0))." }
                ?? "G2 did not acknowledge the text update."
        }
        log("updateText \(name) (\(content.utf8.count)B): result=\(r.map(String.init) ?? "no-ack")\(ehOK(r) ? " OK" : "")")
    }

    private enum WorkoutTileContent: Equatable {
        case metrics([HUDMetric?])
        case music(HUDNowPlaying?)

        var isVisible: Bool {
            switch self {
            case .metrics(let rows): return rows.contains { $0 != nil }
            case .music(let track): return track != nil
            }
        }
    }

    private func resetWorkoutLayout() {
        workoutLayoutActive = false
        workoutUsingGraphics = false
        renderedWorkoutTiles.removeAll()
    }

    @MainActor
    func updateHUD(_ layout: HUDLayout, nowPlaying: HUDNowPlaying?, retryArtwork: Bool = false) async {
        await enqueueStream { [weak self] in
            await self?.updateWorkoutHUDImpl(layout, nowPlaying: nowPlaying, retryArtwork: retryArtwork)
        }
    }

    @MainActor
    private func updateWorkoutHUDImpl(_ layout: HUDLayout, nowPlaying: HUDNowPlaying?, retryArtwork: Bool) async {
        guard right.ready, status == .ready, !userDisconnected else { return }
        let generation = connectionGeneration
        let tiles: [(EvenHub.ImageContainer, WorkoutTileContent)] = [
            (.init(id: 10, name: "hudHeart", x: 10, y: 132, w: 104, h: 70), .metrics([layout.upperLeft])),
            (.init(id: 11, name: "hudTime", x: 10, y: 210, w: 144, h: 50), .metrics([layout.lowerLeft])),
            (.init(id: 12, name: "hudRight", x: 422, y: 160, w: 144, h: 100),
             .metrics([layout.upperRight, layout.lowerRight])),
            (.init(id: 13, name: "hudMusic", x: 160, y: 42, w: 256, h: 54), .music(nowPlaying)),
        ]
        let fallbackRows = [layout.upperLeft, layout.lowerLeft, layout.upperRight, layout.lowerRight]
        let text = fallbackRows.enumerated().map { index, metric in
            let content = metric.map { [$0.value, $0.label].filter { !$0.isEmpty }.joined(separator: "\n") } ?? " "
            let y = [132, 210, 148, 210][index]
            return EvenHub.TextProp(id: index + 1, name: "hudMetric\(index)", x: index < 2 ? 10 : 422, y: y,
                                    w: 144, h: 56, capture: index == 0, content: content)
        }
        func isDirty(_ entry: (EvenHub.ImageContainer, WorkoutTileContent)) -> Bool {
            let (tile, artwork) = entry
            return renderedWorkoutTiles[tile.id].map { $0 != artwork } ?? artwork.isVisible
        }
        let opening = !workoutLayoutActive || lastDisplayError != nil
        let tryArtwork = (opening || retryArtwork) && !workoutUsingGraphics
        let graphicsDirty = tiles.contains(where: isDirty)
        let textDirty = text.contains { lastTextContent[$0.name] != $0.content }
        guard opening || tryArtwork || (workoutUsingGraphics ? graphicsDirty : textDirty) else { return }

        heartbeatTask?.cancel(); heartbeatTask = nil
        defer { if generation == connectionGeneration { startHeartbeat() } }

        if opening {
            if nativeCreated {
                guard await rebuildWorkoutPage(text, generation: generation) else {
                    if generation == connectionGeneration { lastDisplayError = "G2 did not acknowledge the workout layout." }
                    return
                }
            } else {
                await primeNative(texts: text)
            }
            guard generation == connectionGeneration, nativeCreated, !Task.isCancelled else { return }
            workoutLayoutActive = true
            workoutUsingGraphics = false
            lastDisplayError = nil
        }

        if tryArtwork {
            // The blank native region captures tap/swipe events for the artwork page.
            let input = EvenHub.TextProp(id: 1, name: "hudInput", capture: true, content: " ")
            if await rebuildWorkoutPage([input], images: tiles.map { $0.0 }, generation: generation) {
                renderedWorkoutTiles.removeAll()
                workoutUsingGraphics = true
            } else {
                guard generation == connectionGeneration, nativeCreated, !Task.isCancelled else { return }
                if !(await rebuildWorkoutPage(text, generation: generation)) {
                    lastDisplayError = "G2 did not restore the side display."
                }
                return
            }
        }

        if workoutUsingGraphics {
            for entry in tiles where isDirty(entry) {
                let (tile, artwork) = entry
                guard generation == connectionGeneration, nativeCreated, !Task.isCancelled else { return }
                if await sendWorkoutTile(artwork, to: tile, generation: generation) {
                    renderedWorkoutTiles[tile.id] = artwork
                    lastDisplayUpdate = Date()
                } else {
                    guard generation == connectionGeneration, nativeCreated, !Task.isCancelled else { return }
                    workoutUsingGraphics = false
                    if !(await rebuildWorkoutPage(text, generation: generation)) {
                        lastDisplayError = "G2 did not restore the side display."
                    }
                    return
                }
            }
            return
        }

        for region in text where lastTextContent[region.name] != region.content {
            guard generation == connectionGeneration, nativeCreated, !Task.isCancelled else { return }
            let magic = nextMagic()
            let update = EvenHub.textUpgrade(containerId: region.id, name: region.name, content: region.content, magic: magic)
            let result = await sendEvenHubAck(update, command: EvenHub.Cmd.updateText, magic: magic)
            guard generation == connectionGeneration, nativeCreated else { return }
            guard ehOK(result) else {
                lastDisplayError = "G2 did not accept a workout HUD update."
                return
            }
            lastTextContent[region.name] = region.content
            lastDisplayUpdate = Date()
        }
    }

    @MainActor
    private func rebuildWorkoutPage(_ regions: [EvenHub.TextProp], images: [EvenHub.ImageContainer] = [],
                                    generation: UUID) async -> Bool {
        guard generation == connectionGeneration, nativeCreated, !Task.isCancelled else { return false }
        let magic = nextMagic()
        let page = EvenHub.rebuildPage(texts: regions, images: images, magic: magic)
        let result = await sendEvenHubAck(page, command: EvenHub.Cmd.rebuild, magic: magic)
        guard generation == connectionGeneration, nativeCreated, ehOK(result), !Task.isCancelled else { return false }
        lastTextContent = Dictionary(uniqueKeysWithValues: regions.map { ($0.name, $0.content) })
        lastDisplayUpdate = Date()
        return true
    }

    @MainActor
    private func sendWorkoutTile(_ artwork: WorkoutTileContent, to tile: EvenHub.ImageContainer, generation: UUID) async -> Bool {
        let bitmap: [UInt8]
        switch artwork {
        case .metrics(let rows):
            let metrics = rows.map { metric in
                metric.map {
                    EvenHub.MetricText(value: $0.value, label: $0.label,
                                       trend: $0.trend?.segments.map { $0.map { CGPoint(x: $0.x, y: $0.y) } } ?? [])
                }
            }
            bitmap = EvenHub.metricsBitmap(metrics, width: tile.w, height: tile.h, trailing: tile.x > 288)
        case .music(let track):
            bitmap = EvenHub.musicBitmap(track?.text, cover: track?.cover, width: tile.w, height: tile.h)
        }
        guard !bitmap.isEmpty else { return false }
        // Some firmware acknowledges a new image container's first transfer
        // without painting it. Send the first bitmap twice before caching it.
        let fragments = EvenHub.imageFragments(bitmap)
        let needsWarmup = renderedWorkoutTiles[tile.id] == nil
        for attempt in 0..<(needsWarmup ? 3 : 2) {
            guard generation == connectionGeneration, nativeCreated, !Task.isCancelled else { return false }
            await sendImageHeartbeatInline()
            let session = nextSession()
            var acknowledged = true
            for (index, fragment) in fragments.enumerated() {
                guard generation == connectionGeneration, nativeCreated, !Task.isCancelled else { return false }
                let magic = nextMagic()
                let command = EvenHub.imageRawData(containerId: tile.id, name: tile.name, sessionId: session,
                                                   totalSize: bitmap.count, fragmentIndex: index,
                                                   data: fragment, magic: magic)
                let result = await fireEvenHub(command, command: EvenHub.Cmd.updateImage, magic: magic,
                                              timeoutMs: 1400, frameDelayMs: 11).wait()
                if result != 4 {
                    acknowledged = false
                    ehNeedsJump = true
                    break
                }
            }
            guard generation == connectionGeneration, nativeCreated, !Task.isCancelled else { return false }
            if acknowledged && (!needsWarmup || attempt > 0) { return true }
        }
        return false
    }

    /// Cmd=9 shutdown the native page (optional cleanup).
    @MainActor
    func shutdownNative() async {
        await enqueueStream { [weak self] in
            guard let self, self.right.ready else { return }
            let magic = self.nextMagic()
            _ = await self.fireEvenHub(EvenHub.shutDown(magic: magic), command: EvenHub.Cmd.shutdown, magic: magic, timeoutMs: 1500).wait()
            self.nativeCreated = false; self.nativeMode = false; self.resetWorkoutLayout()
            self.lastListRows.removeAll(); self.lastTextContent.removeAll()
        }
    }

    // Serialize every stream burst: two concurrent renders would interleave
    // fragments and collide on shared ehSeq/ehMagic/pendingAcks, corrupting the
    // lens. All render entry points queue through here, so they must not overlap.
    private var streamTask: Task<Void, Never>?
    @MainActor
    private func enqueueStream(_ op: @escaping () async -> Void) async {
        let generation = connectionGeneration
        let prev = streamTask
        let t = Task { @MainActor [weak self] in
            _ = await prev?.value
            guard let self, !Task.isCancelled, generation == self.connectionGeneration, !self.userDisconnected else { return }
            await op()
        }
        streamTask = t
        await t.value
    }

    /// Render a full-lens 576×288 CoreGraphics drawing as a 2×2 tile grid.
    @MainActor
    func displayComponent(_ draw: @escaping (CGContext) -> Void) async {
        await enqueueStream { [weak self] in await self?.renderFrame(draw) }
    }

    @MainActor
    private func renderFrame(_ draw: (CGContext) -> Void) async {
        guard left.ready && right.ready else { log("displayComponent: not ready"); return }
        heartbeatTask?.cancel(); heartbeatTask = nil     // stop heartbeat BEFORE priming / streaming
        imageMode = true; nativeMode = false             // image grid != native HUD (separate lifecycle)
        clearDisplay()
        await primeEvenHub()
        let rendered = EvenHub.renderTiles(fullW: 576, fullH: 288, tileW: 288, tileH: 144, draw: draw)
        let tiles: [(c: EvenHub.ImageContainer, bmp: [UInt8])] =
            rendered.enumerated().compactMap { i, t in i < grid.count ? (grid[i], t.bmp) : nil }

        var fh = Hasher(); for (_, b) in tiles { fh.combine(b) }
        let frameFP = fh.finalize()
        if frameFP == lastRenderFP && warmedUp {
            log("displayComponent: deduped (unchanged frame)"); startHeartbeat(); return
        }

        if !warmedUp, let first = tiles.first, await streamWarmup(grid[0], bmp: first.bmp) { warmedUp = true }
        var ok = await streamTiles(tiles)
        if !ok {                                          // wedged → jump session, re-prime, retry once
            await recoverImageSession()
            if !warmedUp, let first = tiles.first, await streamWarmup(grid[0], bmp: first.bmp) { warmedUp = true }
            ok = await streamTiles(tiles)
        }
        lastRenderFP = ok ? frameFP : 0
        startHeartbeat()
        log("displayComponent: \(ok ? "ok" : "FAILED") (\(tiles.count) tiles, \(ehAckMisses) lifetime ack-misses)")
    }

    /// Display a single 288×144 image in the top-left tile (e.g. the test pattern).
    @MainActor
    func displayImage(_ bmp: [UInt8], width: Int = 288, height: Int = 144) async {
        await enqueueStream { [weak self] in await self?.renderImage(bmp) }
    }

    @MainActor
    private func renderImage(_ bmp: [UInt8]) async {
        guard left.ready && right.ready, !bmp.isEmpty else { log("displayImage: not ready/empty"); return }
        heartbeatTask?.cancel(); heartbeatTask = nil
        imageMode = true; nativeMode = false             // image grid != native HUD (separate lifecycle)
        clearDisplay()
        await primeEvenHub()
        if !warmedUp, await streamWarmup(grid[0], bmp: bmp) { warmedUp = true }
        var ok = await streamTiles([(grid[0], bmp)])
        if !ok { await recoverImageSession(); ok = await streamTiles([(grid[0], bmp)]) }
        startHeartbeat()
        log("displayImage: \(ok ? "ok" : "FAILED")")
    }

    /// Sacrificial first stream - the firmware silently drops the first Cmd=3
    /// burst after a CREATE. Sequential + patient; not fingerprinted, so the real
    /// frame still streams afterwards.
    @MainActor
    private func streamWarmup(_ c: EvenHub.ImageContainer, bmp: [UInt8]) async -> Bool {
        let sid = nextSession()
        var idx = 0, off = 0
        while off < bmp.count {
            let end = min(off + 3800, bmp.count)
            let magic = nextMagic()
            let pb = EvenHub.imageRawData(containerId: c.id, name: c.name, sessionId: sid,
                                          totalSize: bmp.count, fragmentIndex: idx, data: Array(bmp[off..<end]), magic: magic)
            if await fireEvenHub(pb, command: EvenHub.Cmd.updateImage, magic: magic, timeoutMs: 10000).wait() == nil {
                log("warmup \(c.name) frag \(idx): no ack - abort"); return false
            }
            idx += 1; off = end
        }
        log("warmup \(c.name): ok"); return true
    }

    /// Stream tiles with a sliding window + per-tile dedup + ack-miss tolerance.
    /// Returns false if the stream wedged (>3 consecutive ack misses).
    @MainActor
    private func streamTiles(_ tiles: [(c: EvenHub.ImageContainer, bmp: [UInt8])]) async -> Bool {
        var inFlight: [AckBox] = []
        var consecMiss = 0
        var aborted = false

        func drainOne() async {
            guard !inFlight.isEmpty else { return }
            let r = await inFlight.removeFirst().wait()
            if r == 4 { consecMiss = 0 }
            else { consecMiss += 1; ehAckMisses += 1; if consecMiss > 3 { aborted = true } }
        }

        var streamed: [(Int, Int)] = []                  // (containerId, fp) pending dedup-commit
        outer: for (c, bmp) in tiles {
            let f = fp(bmp)
            if tileFP[c.id] == f { log("tile \(c.name): deduped"); continue }
            await sendImageHeartbeatInline()              // keep plugin task alive between tiles
            let sid = nextSession()
            var idx = 0, off = 0
            while off < bmp.count {
                if aborted { break outer }
                while inFlight.count >= ehWindow { await drainOne(); if aborted { break outer } }
                let end = min(off + 3800, bmp.count)
                let magic = nextMagic()
                let pb = EvenHub.imageRawData(containerId: c.id, name: c.name, sessionId: sid,
                                              totalSize: bmp.count, fragmentIndex: idx, data: Array(bmp[off..<end]), magic: magic)
                inFlight.append(await fireEvenHub(pb, command: EvenHub.Cmd.updateImage, magic: magic, timeoutMs: 1000))
                idx += 1; off = end
            }
            if !aborted { streamed.append((c.id, f)) }
        }
        // Drain the tail through the SAME accounting so a final-window miss aborts
        // (otherwise a tile whose trailing fragments were swallowed would be cached
        // and never re-sent). Then flush any remainder if we already gave up.
        while !inFlight.isEmpty && !aborted { await drainOne() }
        while !inFlight.isEmpty { _ = await inFlight.removeFirst().wait() }

        if aborted { log("streamTiles: wedged (>3 consecutive ack misses)"); return false }
        for (id, f) in streamed { tileFP[id] = f }       // commit dedup only on a fully-acked stream
        return true
    }

    /// One EvenHub Cmd=12 heartbeat written between messages (a safe point - no
    /// fragment is mid-flight on the wire) so the plugin watchdog (~10s) never
    /// fires during a long full-lens burst. Fire-and-forget (right arm).
    @MainActor
    private func sendImageHeartbeatInline() async {
        let frames = G2Protocol.framePb(seq: nextEhSeq(), sid: EvenHub.sid,
                                        flag: EvenHub.flagRequest, EvenHub.heartbeat(magic: nextMagic()))
        for f in frames { await writeRightFlow(f) }
    }

    /// Escape a wedged plugin task: jump MapSessionId by 2, drop caches, re-prime.
    @MainActor
    private func recoverImageSession() async {
        log("recovering image session (session jump +2 + re-prime)")
        ehNeedsJump = true
        warmedUp = false
        tileFP.removeAll()
        lastRenderFP = 0
        ehAckMisses = 0
        evenHubPrimed = false
        heartbeatTask?.cancel(); heartbeatTask = nil
        await primeEvenHub()
        heartbeatTask?.cancel(); heartbeatTask = nil
    }

    /// Mirror a packet to both arms (left, brief pause, right).
    private func sendBoth(_ data: [UInt8]) async {
        let generation = connectionGeneration
        guard !Task.isCancelled, !userDisconnected else { return }
        writeTo(left, data)
        await sleep(18)
        guard generation == connectionGeneration, !Task.isCancelled, !userDisconnected else { return }
        writeTo(right, data)
        await sleep(12)
    }

    private func writeTo(_ arm: Arm, _ data: [UInt8]) {
        guard let p = arm.peripheral, let w = arm.write else { log("\(arm.side): write skipped - not ready"); return }
        log("▶ \(arm.side) (\(data.count)): \(hex(Array(data.prefix(12))))\(data.count > 12 ? " …" : "")")
        p.writeValue(Data(data), for: w, type: .withoutResponse)
    }

    // ---- heartbeat ----------------------------------------------------------
    private var hbSeq: UInt8 = 0xC0
    private func startHeartbeat() {
        heartbeatTask?.cancel()
        guard !userDisconnected, status == .ready else { return }
        // A structured-concurrency loop, not a Timer - fires reliably regardless
        // of run-loop mode / idle state.
        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.sendHeartbeat()
                // Faster than the glasses' 2000ms supervision timeout so the link
                // never goes idle.
                try? await Task.sleep(nanoseconds: 1_500_000_000)   // every 1.5s
            }
        }
    }

    private func sendHeartbeat() {
        // Native mode only needs the right arm; image/teleprompter need both.
        if nativeMode {
            guard right.ready, evenHubPrimed else { return }
            let frames = G2Protocol.framePb(seq: nextEhSeq(), sid: EvenHub.sid,
                                            flag: EvenHub.flagRequest, EvenHub.heartbeat(magic: nextMagic()))
            for f in frames { writeTo(right, f) }
            return
        }
        guard left.ready, right.ready else { return }
        if imageMode {
            // EvenHub plugin-task heartbeat (Cmd=12, sid 0xE0) keeps image renders
            // alive. RIGHT ARM ONLY (sid 0xE0 on the left wedges the plugin task),
            // and never before the first CREATE exists (the plugin task doesn't
            // exist yet).
            guard evenHubPrimed else { return }
            let frames = G2Protocol.framePb(seq: nextEhSeq(), sid: EvenHub.sid,
                                            flag: EvenHub.flagRequest, EvenHub.heartbeat(magic: nextMagic()))
            for f in frames { writeTo(right, f) }
        } else {
            let hb = G2Protocol.heartbeat(seq: hbSeq)
            hbSeq = hbSeq &+ 1
            if hbSeq == 0 { hbSeq = 0xC0 }
            writeTo(left, hb); writeTo(right, hb)
        }
    }

    // ---- utilities ----------------------------------------------------------
    private func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02X", $0) }.joined(separator: " ") }
    private func sleep(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }

    func disconnect() {
        autoConnectEnabled = false
        UserDefaults.standard.set(false, forKey: "airhud.g2.autoConnect")
        clearConnection()
        setStatus(.disconnected)
    }

    private func clearConnection() {
        retryConnection?.cancel(); retryConnection = nil
        connectionDeadline?.cancel(); connectionDeadline = nil
        wantsScan = false
        central?.stopScan()
        scanTimeout?.cancel(); scanTimeout = nil
        resetSession()
        for arm in arms {
            if let peripheral = arm.peripheral { central?.cancelPeripheralConnection(peripheral) }
            arm.peripheral = nil
            arm.resetTransport()
        }
    }

    private func resetSession() {
        connectionGeneration = UUID()
        authenticationTask?.cancel(); authenticationTask = nil
        streamTask?.cancel(); streamTask = nil
        for (_, box) in pendingAcks { box.resolve(nil) }; pendingAcks.removeAll()
        let waiters = txReadyConts; txReadyConts.removeAll(); for waiter in waiters { waiter.resume() }
        evenHubPrimed = false; nativeCreated = false; nativeMode = false; imageMode = false
        warmedUp = false; tileFP.removeAll(); lastRenderFP = 0
        ehSession = 1; ehSeq = 0; ehMagic = 1; ehNeedsJump = false; ehAckMisses = 0
        resetWorkoutLayout()
        lastTextContent.removeAll(); lastListRows.removeAll(); nativeShape = .none
        lastDisplayError = nil; lastDisplayUpdate = nil
        displayRefreshTask?.cancel(); displayRefreshTask = nil
        lastText = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
    }

    deinit {
        retryConnection?.cancel()
        heartbeatTask?.cancel()
        for a in arms { if let p = a.peripheral { central?.cancelPeripheralConnection(p) } }
    }
}

