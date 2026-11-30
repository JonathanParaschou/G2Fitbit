import Foundation
import XCTest
@testable import G2Wire
#if canImport(CoreGraphics)
import CoreGraphics
#endif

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
        XCTAssertEqual(response.acknowledgedResult, 0)
        // Cmd=11, wrapper field16 (two-byte tag), name="hud", eventId=1, eventData=2.
        let event = EvenHub.parseEvent([8, 11, 130, 1, 9, 18, 3, 104, 117, 100, 24, 1, 32, 2])
        guard case .privateEvent(let name, let id, let data) = event else { return XCTFail("Private event not decoded") }
        XCTAssertEqual(name, "hud"); XCTAssertEqual(id, 1); XCTAssertEqual(data, 2)
    }
    func testGlassesDisplayAcknowledgementFrame() throws {
        let frame: [UInt8] = [0xAA, 0x12, 0x24, 0x09, 0x01, 0x01, 0xE0, 0x00,
                              0x08, 0x01, 0x10, 0xC9, 0x01, 0x22, 0x00, 0xFE, 0x34]
        var assembler = G2FrameAssembler()
        let message = try XCTUnwrap(assembler.ingest(frame))
        XCTAssertEqual(message.service, EvenHub.sid)
        XCTAssertEqual(message.flag, EvenHub.flagResponse)
        let response = EvenHub.parseResponse(message.payload)
        XCTAssertEqual(response.cmd, 1)
        XCTAssertEqual(response.magic, 201)
        XCTAssertEqual(response.acknowledgedResult, 0)
        var corrupted = frame
        corrupted[8] ^= 1
        XCTAssertNil(assembler.ingest(corrupted))
    }
    func testTextUpgradeReplacesEntireContent() throws {
        let wrapper = try XCTUnwrap(G2Protobuf.fields(EvenHub.textUpgrade(name: "hud", content: "86 BPM", magic: 8)))
        let body = try XCTUnwrap(wrapper.first { $0.number == 9 }?.bytes)
        let fields = try XCTUnwrap(G2Protobuf.fields(body))
        XCTAssertEqual(fields.map(\.number), [1, 2, 5])
        XCTAssertEqual(fields.last?.bytes, Array("86 BPM".utf8))
    }
    func testMixedWorkoutPageDeclaresTextAndArtwork() throws {
        let text = EvenHub.TextProp(id: 1, name: "heart", x: 18, y: 50, w: 260, h: 100,
                                    capture: true, content: "130 BPM")
        let image = EvenHub.ImageContainer(id: 10, name: "hrTitle", x: 18, y: 12, w: 184, h: 34)
        let wrapper = try XCTUnwrap(G2Protobuf.fields(EvenHub.rebuildPage(texts: [text], images: [image], magic: 8)))
        let page = try XCTUnwrap(wrapper.first { $0.number == 7 }?.bytes)
        let fields = try XCTUnwrap(G2Protobuf.fields(page))
        XCTAssertEqual(fields.map(\.number), [1, 3, 4])
        XCTAssertEqual(fields[0].value, 2)
        let artwork = try XCTUnwrap(fields[2].bytes.flatMap(G2Protobuf.fields))
        XCTAssertEqual(artwork.first { $0.number == 5 }?.value, 10)
    }
    func testImageAcknowledgementPrefersItsResultOverTheContainerID() {
        let response = EvenHub.parseResponse([8, 4, 16, 9, 50, 4, 8, 10, 64, 4])
        XCTAssertEqual(response.magic, 9)
        XCTAssertEqual(response.acknowledgedResult, 4)
    }
    #if canImport(CoreGraphics) && canImport(CoreText)
    func testMetricArtworkIsVisibleAndFitsOneImageChunk() {
        for trailing in [false, true] {
            let bmp = EvenHub.metricsBitmap([.init(value: "123", label: "BPM / Z3")],
                                            width: 144, height: 50, trailing: trailing)
            XCTAssertEqual(bmp.count, 3718)
            XCTAssertTrue(bmp.dropFirst(118).contains { $0 != 0 })
            XCTAssertLessThan(bmp.count, 3800)
        }
    }
    func testHeartGraphAndBPMFitInOneGlassesImageChunk() {
        let trend = [[CGPoint(x: 0, y: 0.2), CGPoint(x: 0.4, y: 0.5)],
                     [CGPoint(x: 0.8, y: 0.65), CGPoint(x: 1, y: 0.8)]]
        let bmp = EvenHub.metricsBitmap([.init(value: "145", label: "BPM / Z3", trend: trend)],
                                        width: 104, height: 70, trailing: false)
        let noTrend = EvenHub.metricsBitmap([.init(value: "145", label: "BPM / Z3")],
                                            width: 104, height: 70, trailing: false)
        let trendPixels = 118..<(118 + 18 * 52)
        XCTAssertEqual(bmp.count, 3758)
        XCTAssertTrue(bmp[trendPixels].contains { $0 != 0 })
        XCTAssertFalse(noTrend[trendPixels].contains { $0 != 0 })
    }
    func testCenteredMusicKeepsCoverUprightAndFitsTwoFragments() throws {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
                                            bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 32, width: 64, height: 32))
        let image = try XCTUnwrap(canvas.makeImage())
        let cover = try XCTUnwrap(EvenHub.monochromeCover(image))
        let track = EvenHub.TrackText(title: "A track title longer than the available display width", artist: "An Artist")
        let bmp = EvenHub.musicBitmap(track, cover: cover, width: 256, height: 54)
        let fragments = EvenHub.imageFragments(bmp)
        XCTAssertEqual(fragments.count, 2)
        XCTAssertTrue(fragments.allSatisfy { $0.count <= 3800 })
        XCTAssertEqual(fragments.flatMap { $0 }, bmp)
        let rows = (0..<54).map { 118 + $0 * 128 }
        XCTAssertEqual(bmp[rows[38] + 10], 255)
        XCTAssertEqual(bmp[rows[10] + 10], 0)
        XCTAssertTrue(bmp[(rows[10] + 31)..<rows[11]].contains { $0 != 0 })
        XCTAssertTrue(bmp[(rows[35] + 31)..<rows[36]].contains { $0 != 0 })
    }
    func testRightColumnKeepsPaceAndStepsInTheirOwnRows() {
        let pace = EvenHub.MetricText(value: "10:00", label: "EST PACE / MI")
        let steps = EvenHub.MetricText(value: "1024", label: "LIVE STEPS")
        let width = 144
        let height = 100
        let bmp = EvenHub.metricsBitmap([pace, steps], width: width, height: height, trailing: true)
        let stepsOnly = EvenHub.metricsBitmap([nil, steps], width: width, height: height, trailing: true)
        let bottomEnd = 118 + 50 * 72
        XCTAssertEqual(EvenHub.imageFragments(bmp).count, 2)
        XCTAssertEqual(bmp[..<bottomEnd], stepsOnly[..<bottomEnd])
        XCTAssertTrue(bmp[bottomEnd...].contains { $0 != 0 })
        XCTAssertFalse(stepsOnly[bottomEnd...].contains { $0 != 0 })
    }
    #endif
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
