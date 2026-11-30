// Air HUD additions: bounded BLE reassembly and protobuf decoding.
import Foundation

struct G2FrameAssembler {
    struct Message { let service: UInt8; let flag: UInt8; let payload: [UInt8] }
    private struct Pending { let total: Int; var fragments: [Int: [UInt8]] }
    private var pending: [String: Pending] = [:]
    mutating func reset() { pending.removeAll() }

    mutating func ingest(_ bytes: [UInt8]) -> Message? {
        // The glasses use 0x12 for notifications. 0x21 is the request header.
        guard bytes.count >= 8, bytes[0] == 0xAA,
              bytes[1] == 0x12 || bytes[1] == 0x21,
              Int(bytes[3]) == bytes.count - 8 else { return nil }
        let total = Int(bytes[4]), index = Int(bytes[5])
        guard total > 0, index > 0, index <= total else { return nil }
        let key = "\(bytes[1]):\(bytes[2]):\(bytes[6]):\(bytes[7])"
        if pending[key]?.total != total { pending[key] = nil }
        if pending[key] == nil {
            if pending.count >= 4 { pending.removeAll() }
            pending[key] = Pending(total: total, fragments: [:])
        }
        pending[key]?.fragments[index] = Array(bytes.dropFirst(8))
        guard let entry = pending[key], entry.fragments.count == total else { return nil }
        pending[key] = nil
        let joined = (1...total).flatMap { entry.fragments[$0] ?? [] }
        guard joined.count >= 2 else { return nil }
        let payload = Array(joined.dropLast(2))
        let checksum = UInt16(joined[joined.count - 2]) | UInt16(joined[joined.count - 1]) << 8
        guard CRC16.ccitt(payload) == checksum else { return nil }
        return Message(service: bytes[6], flag: bytes[7], payload: payload)
    }
}

enum G2Protobuf {
    struct Field {
        let number: Int
        var value: Int?
        var bytes: [UInt8]?
    }
    static func fields(_ bytes: [UInt8]) -> [Field]? {
        guard bytes.count <= 65_536 else { return nil }
        var offset = 0, result: [Field] = []
        func varint() -> Int? {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard offset < bytes.count else { return nil }
                let byte = bytes[offset]; offset += 1
                guard shift < 63 || byte <= 1 else { return nil }
                value |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return value <= UInt64(Int.max) ? Int(value) : nil }
            }
            return nil
        }
        while offset < bytes.count {
            guard result.count < 1024, let key = varint(), key >> 3 > 0 else { return nil }
            var field = Field(number: key >> 3)
            switch key & 7 {
            case 0:
                guard let value = varint() else { return nil }
                field.value = value
            case 2:
                guard let length = varint(), length <= bytes.count - offset else { return nil }
                field.bytes = Array(bytes[offset..<(offset + length)]); offset += length
            case 1, 5:
                let length = key & 7 == 1 ? 8 : 4
                guard length <= bytes.count - offset else { return nil }
                offset += length
            default: return nil
            }
            result.append(field)
        }
        return result
    }
}
