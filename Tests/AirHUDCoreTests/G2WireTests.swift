import Foundation
import XCTest
@testable import G2Wire

final class G2WireTests: XCTestCase {
    func testCRCReferenceVector() {
        XCTAssertEqual(CRC16.ccitt(Array("123456789".utf8)), 0x29B1)
    }
    func testFragmentationRoundTripAtEveryBoundary() {
        for chunk in [20, 100, 232] {
            for length in 0...700 {
                let payload = (0..<length).map { UInt8($0 & 0xFF) }
                let frames = G2Protocol.framePb(seq: 42, sid: 0xE0, flag: 0x20, payload, chunk: chunk)
                var assembler = G2FrameAssembler()
                var result: G2FrameAssembler.Message?
                for frame in frames {
                    XCTAssertLessThanOrEqual(frame.count, chunk + 8)
                    result = assembler.ingest(frame)
                }
                XCTAssertEqual(result?.payload, payload, "length=\(length), chunk=\(chunk)")
            }
        }
    }
    func testSinglePacketAndCorruption() {
        let frame = G2Protocol.buildPacket(seq: 1, 0xE0, 0x20, [8, 1, 16, 42])
        var assembler = G2FrameAssembler()
        XCTAssertEqual(assembler.ingest(frame)?.payload, [8, 1, 16, 42])
        var corrupted = frame; corrupted[8] ^= 1
        XCTAssertNil(assembler.ingest(corrupted))
        XCTAssertNil(assembler.ingest(Array(frame.dropLast())))
        XCTAssertNil(assembler.ingest([]))
    }
    func testOmittedCreateResultAndMultibytePrivateEventTag() {
        let response = EvenHub.parseResponse([8, 1, 16, 42, 34, 0])
        XCTAssertEqual(response.cmd, 1)
        XCTAssertEqual(response.magic, 42)
        XCTAssertNil(response.result)
        // Cmd=11, wrapper field16 (two-byte tag), name="hud", eventId=1, eventData=2.
        let event = EvenHub.parseEvent([8, 11, 130, 1, 9, 18, 3, 104, 117, 100, 24, 1, 32, 2])
        guard case .privateEvent(let name, let id, let data) = event else { return XCTFail("Private event not decoded") }
        XCTAssertEqual(name, "hud"); XCTAssertEqual(id, 1); XCTAssertEqual(data, 2)
    }
    func testTapEventAndMalformedLengths() {
        // Proto3 omits click=0; text event identifies the HUD by name.
        let event = EvenHub.parseEvent([8, 2, 106, 7, 18, 5, 18, 3, 104, 117, 100])
        guard case .textClick(let name, let type) = event else { return XCTFail("Text event not decoded") }
        XCTAssertEqual(name, "hud"); XCTAssertEqual(type, 0)
        for payload: [UInt8] in [[106, 255], [8, 128], [0], [106, 127, 1], Array(repeating: 255, count: 30)] {
            XCTAssertNil(EvenHub.parseEvent(payload))
            XCTAssertEqual(EvenHub.parseResponse(payload).magic, -1)
        }
    }
    func testArbitraryPacketsDoNotCrashDecoders() {
        var seed: UInt64 = 42
        for length in 0...256 {
            let bytes = (0..<length).map { _ -> UInt8 in
                seed = seed &* 6364136223846793005 &+ 1
                return UInt8(truncatingIfNeeded: seed >> 32)
            }
            _ = EvenHub.parseEvent(bytes)
            _ = EvenHub.parseResponse(bytes)
            var assembler = G2FrameAssembler(); _ = assembler.ingest(bytes)
        }
    }
}
