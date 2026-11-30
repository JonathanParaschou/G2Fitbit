import Foundation
import XCTest
@testable import AirHUDCore

final class SpotifyPKCECallbackTests: XCTestCase {
    func testAcceptsSpotifyCodeWithOrWithoutTheNormalizedRootSlash() throws {
        for callback in ["dev.airhud.spotify://callback?code=a%2Bb",
                         "dev.airhud.spotify://callback/?code=a%2Bb"] {
            let url = try XCTUnwrap(URL(string: callback))
            XCTAssertEqual(try SpotifyPKCECallback.code(from: url), "a+b")
        }
    }

    func testRejectsDifferentDestinationsAndAmbiguousResponses() {
        let cases: [(String, SpotifyPKCECallback.Failure)] = [
            ("dev.airhud.spotify://other?code=test", .unexpectedRedirect),
            ("dev.airhud.spotify://callback/unexpected?code=test", .unexpectedRedirect),
            ("https://callback?code=test", .unexpectedRedirect),
            ("dev.airhud.spotify://user@callback?code=test", .unexpectedRedirect),
            ("dev.airhud.spotify://callback:12?code=test", .unexpectedRedirect),
            ("dev.airhud.spotify://callback?code=one&code=two", .invalidResponse),
            ("dev.airhud.spotify://callback?code=one&error=access_denied", .invalidResponse),
            ("dev.airhud.spotify://callback?code=", .missingCode),
        ]
        for (callback, failure) in cases {
            XCTAssertThrowsError(try SpotifyPKCECallback.code(from: URL(string: callback)!)) {
                XCTAssertEqual($0 as? SpotifyPKCECallback.Failure, failure)
            }
        }
    }

    func testReportsSpotifyRejectionWithoutIncludingUntrustedText() {
        let denied = URL(string: "dev.airhud.spotify://callback?error=access_denied&error_description=private")!
        XCTAssertThrowsError(try SpotifyPKCECallback.code(from: denied)) {
            XCTAssertEqual($0 as? SpotifyPKCECallback.Failure, .rejected("access_denied"))
        }
        XCTAssertNil(SpotifyPKCECallback.safeErrorCode("some untrusted text"))
    }
}
