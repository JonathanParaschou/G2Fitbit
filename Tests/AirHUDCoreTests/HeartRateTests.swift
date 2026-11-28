import Foundation
import XCTest
@testable import AirHUDCore

final class HeartRateTests: XCTestCase {
    func testEightBitWithUnsupportedContact() throws {
        let reading = try HeartRateMeasurement(data: Data([0, 72]))
        XCTAssertEqual(reading.bpm, 72)
        XCTAssertNil(reading.sensorContact)
        XCTAssertNil(reading.energyExpended)
        XCTAssertTrue(reading.rrIntervals.isEmpty)
    }
    func testSixteenBitContactEnergyAndRR() throws {
        let reading = try HeartRateMeasurement(data: Data([0x1F, 0x2C, 0x01, 42, 0, 0, 4, 0, 2]))
        XCTAssertEqual(reading.bpm, 300)
        XCTAssertEqual(reading.sensorContact, true)
        XCTAssertEqual(reading.energyExpended, 42)
        XCTAssertEqual(reading.rrIntervals, [1, 0.5])
    }
    func testContactAbsent() throws {
        XCTAssertEqual(try HeartRateMeasurement(data: Data([4, 80])).sensorContact, false)
    }
    func testRejectsTruncatedAndInvalidPayloads() {
        for packet: [UInt8] in [[], [0], [1, 72], [8, 72, 0], [16, 72], [16, 72, 0], [0, 0], [1, 255, 255], [0, 80, 1], [32, 80]] {
            XCTAssertThrowsError(try HeartRateMeasurement(data: Data(packet)), "\(packet)")
        }
    }
    func testZoneBoundaries() {
        XCTAssertEqual(HeartRateZone.zone(bpm: 99, maximum: 200), .recovery)
        XCTAssertEqual(HeartRateZone.zone(bpm: 100, maximum: 200), .one)
        XCTAssertEqual(HeartRateZone.zone(bpm: 120, maximum: 200), .two)
        XCTAssertEqual(HeartRateZone.zone(bpm: 140, maximum: 200), .three)
        XCTAssertEqual(HeartRateZone.zone(bpm: 160, maximum: 200), .four)
        XCTAssertEqual(HeartRateZone.zone(bpm: 180, maximum: 200), .five)
    }
}
