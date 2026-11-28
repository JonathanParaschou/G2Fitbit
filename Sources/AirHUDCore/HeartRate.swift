import Foundation

/// Bluetooth SIG Heart Rate Measurement (0x2A37), little endian.
public struct HeartRateMeasurement: Equatable {
    public let bpm: Int
    public let sensorContact: Bool?
    public let energyExpended: UInt16?
    public let rrIntervals: [Double]

    public init(data: Data) throws {
        let bytes = Array(data)
        guard let flags = bytes.first else { throw ParseError.truncated }
        guard flags & 0xE0 == 0 else { throw ParseError.reservedFlags }
        var offset = 1
        func read16() throws -> UInt16 {
            guard offset + 1 < bytes.count else { throw ParseError.truncated }
            defer { offset += 2 }
            return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
        }
        if flags & 1 != 0 {
            bpm = Int(try read16())
        } else {
            guard offset < bytes.count else { throw ParseError.truncated }
            bpm = Int(bytes[offset]); offset += 1
        }
        guard (1...300).contains(bpm) else { throw ParseError.invalidHeartRate }
        sensorContact = flags & 4 != 0 ? flags & 2 != 0 : nil
        energyExpended = flags & 8 != 0 ? try read16() : nil
        var rr: [Double] = []
        if flags & 16 != 0 {
            guard offset < bytes.count else { throw ParseError.truncated }
            while offset < bytes.count { rr.append(Double(try read16()) / 1024) }
        }
        guard offset == bytes.count else { throw ParseError.unexpectedBytes }
        rrIntervals = rr
    }

    public enum ParseError: Error { case truncated, reservedFlags, invalidHeartRate, unexpectedBytes }
}

public enum HeartRateZone: Int, CaseIterable, Codable {
    case recovery, one, two, three, four, five
    public var label: String { self == .recovery ? "RECOVERY" : "ZONE \(rawValue)" }
    public static func zone(bpm: Int, maximum: Int) -> HeartRateZone {
        let fraction = Double(bpm) / Double(max(1, maximum))
        switch fraction {
        case ..<0.5: return .recovery
        case ..<0.6: return .one
        case ..<0.7: return .two
        case ..<0.8: return .three
        case ..<0.9: return .four
        default: return .five
        }
    }
}
