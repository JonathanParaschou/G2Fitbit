import Foundation

public enum SpotifyPKCECallback {
    public static let scheme = "dev.airhud.spotify"
    public static let redirectURI = "\(scheme)://callback"

    public enum Failure: Error, Equatable {
        case unexpectedRedirect
        case missingCode
        case invalidResponse
        case rejected(String?)
    }

    /// The caller must exchange the returned code with the unique verifier from
    /// the same Spotify PKCE browser session before accepting any credentials.
    public static func code(from callback: URL) throws -> String {
        guard let url = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              url.scheme?.lowercased() == scheme, url.host?.lowercased() == "callback",
              url.user == nil, url.password == nil, url.port == nil,
              url.percentEncodedPath.isEmpty || url.percentEncodedPath == "/" else {
            throw Failure.unexpectedRedirect
        }
        let items = url.queryItems ?? []
        let codes = items.filter { $0.name == "code" }
        let errors = items.filter { $0.name == "error" }
        guard codes.count <= 1, errors.count <= 1, codes.isEmpty || errors.isEmpty else {
            throw Failure.invalidResponse
        }
        if let error = errors.first { throw Failure.rejected(safeErrorCode(error.value)) }
        guard let code = codes.first?.value, !code.isEmpty else { throw Failure.missingCode }
        return code
    }

    public static func safeErrorCode(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.count <= 64,
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else { return nil }
        return value
    }
}
