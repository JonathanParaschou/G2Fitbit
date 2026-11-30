import AirHUDCore
import AuthenticationServices
import CryptoKit
import ImageIO
import Security
import SwiftUI

@MainActor
final class SpotifyNowPlaying: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    struct Track: Equatable {
        let title: String
        let artists: String
        let album: String
        let artwork: URL?
        let link: URL
    }

    struct Artwork {
        let url: URL
        let color: UIImage
        let monochrome: CGImage?
    }

    private struct Playback: Decodable {
        let isPlaying: Bool
        let device: Device?
        let item: Item?

        struct Device: Decodable { let isPrivateSession: Bool? }
        struct Item: Decodable {
            let type: String
            let name: String?
            let externalUrls: ExternalURLs?
            let artists: [Artist]?
            let album: Album?
        }
        struct ExternalURLs: Decodable { let spotify: URL? }
        struct Artist: Decodable { let name: String }
        struct Album: Decodable {
            let name: String
            let images: [Image]
            struct Image: Decodable { let url: URL; let width: Int? }
        }

        var track: Track? {
            guard isPlaying, device?.isPrivateSession != true, let item, item.type == "track",
                  let title = item.name, let album = item.album, let link = item.externalUrls?.spotify,
                  link.scheme == "https", link.host == "open.spotify.com" else { return nil }
            let images = album.images.filter {
                $0.url.scheme == "https" && ($0.url.host?.hasSuffix(".scdn.co") == true
                                            || $0.url.host?.hasSuffix(".spotifycdn.com") == true)
            }.sorted { ($0.width ?? 0) < ($1.width ?? 0) }
            return Track(title: title, artists: item.artists?.map(\.name).joined(separator: ", ") ?? "",
                         album: album.name, artwork: (images.first { ($0.width ?? 0) >= 128 } ?? images.last)?.url,
                         link: link)
        }
    }

    private struct Token: Decodable {
        let accessToken: String
        let expiresIn: Double
        let refreshToken: String?
    }

    private struct HTTPFailure: Error {
        let status: Int
        let retryAfter: TimeInterval?
        var oauthCode: String? = nil
    }

    private struct OAuthError: Decodable { let error: String }

    static let redirect = SpotifyPKCECallback.redirectURI
    private static let scope = "user-read-currently-playing"
    private static let keychainService = (Bundle.main.bundleIdentifier ?? "dev.airhud.ios") + ".spotify"
    private static let defaultsKey = "airhud.spotify.clientID"
    private static let network = URLSession(configuration: .ephemeral)

    @Published var clientID = UserDefaults.standard.string(forKey: defaultsKey) ?? ""
    @Published private(set) var track: Track?
    @Published private(set) var artwork: Artwork?
    @Published private(set) var connected = false
    @Published private(set) var connecting = false
    @Published private(set) var status = "Connect Spotify to show your current song."
    private var accessToken: String?
    private var refreshToken: String?
    private var expires = Date.distantPast
    private var nextRequest = Date.distantPast
    private var generation = UUID()
    private var webAuth: ASWebAuthenticationSession?

    override init() {
        super.init()
        if let token = Self.loadRefreshToken(clientID: clientID) {
            refreshToken = token
            connected = true
            status = "Checking Spotify playback."
        }
    }

    func connect() async {
        guard !connected, !connecting else { return }
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.count <= 128, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            status = "Enter the Client ID from your Spotify Developer Dashboard."
            return
        }
        clientID = id
        UserDefaults.standard.set(id, forKey: Self.defaultsKey)
        connecting = true
        defer { connecting = false }
        do {
            let verifier = try Self.randomString()
            let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
            var authorize = URLComponents(string: "https://accounts.spotify.com/authorize")!
            authorize.queryItems = [
                .init(name: "client_id", value: id),
                .init(name: "response_type", value: "code"),
                .init(name: "redirect_uri", value: Self.redirect),
                .init(name: "scope", value: Self.scope),
                .init(name: "code_challenge_method", value: "S256"),
                .init(name: "code_challenge", value: challenge),
            ]
            guard let url = authorize.url else { throw URLError(.badURL) }
            let callback = try await authorizeInBrowser(url)
            // Spotify's native authorization uses PKCE to bind the code to
            // this browser session, even when the callback carries no state.
            let code = try SpotifyPKCECallback.code(from: callback)
            let token = try await Self.exchange([
                "grant_type": "authorization_code", "client_id": id, "code": code,
                "redirect_uri": Self.redirect, "code_verifier": verifier,
            ])
            try Task.checkCancellation()
            guard let refresh = token.refreshToken, Self.saveRefreshToken(refresh, clientID: id) else {
                status = "Spotify authorization could not be saved in Keychain."
                return
            }
            setToken(token)
            nextRequest = .distantPast
            status = "Checking Spotify playback."
            connected = true
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            status = "Spotify connection canceled."
        } catch let failure as SpotifyPKCECallback.Failure {
            switch failure {
            case .unexpectedRedirect:
                status = "Spotify returned to a different redirect. Register \(Self.redirect) in the Dashboard."
            case .missingCode:
                status = "Spotify returned without an authorization code. Tap Connect Spotify to try again."
            case .invalidResponse:
                status = "Spotify returned an invalid authorization response. Tap Connect Spotify to try again."
            case .rejected(let code):
                status = Self.authorizationErrorMessage(code)
            }
        } catch let failure as HTTPFailure {
            status = Self.authorizationErrorMessage(failure.oauthCode)
        } catch {
            status = "Spotify sign-in couldn’t finish. Tap Connect Spotify to try again."
        }
    }

    func disconnect() {
        generation = UUID()
        let deleted = Self.deleteRefreshToken(clientID: clientID)
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
        accessToken = nil
        refreshToken = nil
        setTrack(nil)
        connected = false
        status = deleted ? "Spotify disconnected." : "Spotify disconnected. Keychain could not remove the saved token."
    }

    func monitor() async {
        let current = generation
        while connected, current == generation, !Task.isCancelled {
            let remaining = nextRequest.timeIntervalSinceNow
            if remaining > 0 {
                do { try await Task.sleep(for: .seconds(remaining)) }
                catch { return }
            }
            guard current == generation, !Task.isCancelled else { return }
            await updateTrack(generation: current)
            await loadArtwork(generation: current)
        }
    }

    private func setTrack(_ track: Track?) {
        if let artwork, artwork.url != track?.artwork { self.artwork = nil }
        if track != self.track { self.track = track }
    }

    private func loadArtwork(generation current: UUID) async {
        guard current == generation, !Task.isCancelled, let url = track?.artwork, url != artwork?.url else { return }
        let request = URLRequest(url: url, timeoutInterval: 10)
        guard let (data, response) = try? await Self.network.data(for: request),
              current == generation, !Task.isCancelled, track?.artwork == url,
              (response as? HTTPURLResponse)?.statusCode == 200,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 256,
              ] as CFDictionary) else { return }
        artwork = Artwork(url: url, color: UIImage(cgImage: image), monochrome: EvenHub.monochromeCover(image))
    }

    private func updateTrack(generation current: UUID) async {
        nextRequest = Date().addingTimeInterval(15)
        do {
            let access = try await validToken(generation: current)
            var result = try await Self.playback(access: access)
            if result.1.statusCode == 401 {
                expires = .distantPast
                let renewed = try await validToken(generation: current)
                result = try await Self.playback(access: renewed)
            }
            try Task.checkCancellation()
            guard current == generation else { return }
            switch result.1.statusCode {
            case 200:
                setTrack(try Self.decoder().decode(Playback.self, from: result.0).track)
                status = track == nil ? "Play a track in Spotify." : "Playing on Spotify."
            case 204:
                setTrack(nil)
                status = "Play a track in Spotify."
            default:
                throw Self.failure(result.1)
            }
        } catch is CancellationError {
            return
        } catch {
            guard current == generation, !Task.isCancelled else { return }
            setTrack(nil)
            switch (error as? HTTPFailure)?.status {
            case 400, 401:
                disconnect()
                status = "Reconnect Spotify to check playback."
            case 403:
                status = "Spotify denied playback access. Check your app's allowed users and Premium status."
                nextRequest = Date().addingTimeInterval(60)
            case 429:
                status = "Spotify asked Air HUD to wait before checking playback again."
                nextRequest = Date().addingTimeInterval(max(15, (error as? HTTPFailure)?.retryAfter ?? 30))
            default:
                status = "Spotify playback is temporarily unavailable."
                nextRequest = Date().addingTimeInterval(30)
            }
        }
    }

    private func validToken(generation current: UUID) async throws -> String {
        guard current == generation, !Task.isCancelled else { throw CancellationError() }
        if let accessToken, expires.timeIntervalSinceNow > 30 { return accessToken }
        guard let refreshToken else { throw HTTPFailure(status: 401, retryAfter: nil) }
        let token = try await Self.exchange([
            "grant_type": "refresh_token", "client_id": clientID, "refresh_token": refreshToken,
        ])
        guard current == generation, !Task.isCancelled else { throw CancellationError() }
        if let refresh = token.refreshToken { _ = Self.saveRefreshToken(refresh, clientID: clientID) }
        setToken(token)
        return token.accessToken
    }

    private func setToken(_ token: Token) {
        accessToken = token.accessToken
        refreshToken = token.refreshToken ?? refreshToken
        expires = Date().addingTimeInterval(token.expiresIn)
    }

    private func authorizeInBrowser(_ url: URL) async throws -> URL {
        defer { webAuth = nil }
        return try await withCheckedThrowingContinuation { continuation in
            let completion: ASWebAuthenticationSession.CompletionHandler = { url, error in
                if let url { continuation.resume(returning: url) }
                else { continuation.resume(throwing: error ?? URLError(.badServerResponse)) }
            }
            let session: ASWebAuthenticationSession
            if #available(iOS 17.4, *) {
                session = ASWebAuthenticationSession(url: url, callback: .customScheme(SpotifyPKCECallback.scheme),
                                                     completionHandler: completion)
            } else {
                session = ASWebAuthenticationSession(url: url, callbackURLScheme: SpotifyPKCECallback.scheme,
                                                     completionHandler: completion)
            }
            session.presentationContextProvider = self
            webAuth = session
            if !session.start() { continuation.resume(throwing: URLError(.cannotConnectToHost)) }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? UIWindow()
    }

    private static func randomString() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw URLError(.unknown)
        }
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func exchange(_ fields: [String: String]) async throws -> Token {
        var request = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        request.httpBody = Data(fields.sorted { $0.key < $1.key }.map {
            "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&").utf8)
        let (data, response) = try await network.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard response.statusCode == 200 else {
            let error = try? decoder().decode(OAuthError.self, from: data)
            var httpError = failure(response)
            httpError.oauthCode = SpotifyPKCECallback.safeErrorCode(error?.error)
            throw httpError
        }
        return try decoder().decode(Token.self, from: data)
    }

    private static func playback(access: String) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: URL(string: "https://api.spotify.com/v1/me/player/currently-playing")!)
        request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
        let (data, response) = try await network.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, response)
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    private static func failure(_ response: HTTPURLResponse) -> HTTPFailure {
        let delay = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
        return HTTPFailure(status: response.statusCode, retryAfter: delay?.isFinite == true ? delay : nil)
    }

    private static func authorizationErrorMessage(_ code: String?) -> String {
        switch code {
        case "user_cancelled", "user_canceled":
            return "Spotify connection canceled."
        case "access_denied":
            return "Spotify declined access for this account. Check the allowed users and app owner’s Premium status."
        case "invalid_client", "unauthorized_client":
            return "Spotify rejected this Client ID. Check the app and its Web API settings in the Dashboard."
        case "invalid_grant":
            return "Spotify rejected the authorization code. Tap Connect Spotify to request a new code."
        case let code?:
            return "Spotify returned \(code). Tap Connect Spotify to try again."
        case nil:
            return "Spotify returned an authorization error. Tap Connect Spotify to try again."
        }
    }

    private static func keychainQuery(_ clientID: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService,
         kSecAttrAccount as String: clientID]
    }

    private static func loadRefreshToken(clientID: String) -> String? {
        guard !clientID.isEmpty else { return nil }
        var query = keychainQuery(clientID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func saveRefreshToken(_ token: String, clientID: String) -> Bool {
        let query = keychainQuery(clientID)
        let value = Data(token.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var entry = query
        entry[kSecValueData as String] = value
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(entry as CFDictionary, nil) == errSecSuccess
    }

    private static func deleteRefreshToken(clientID: String) -> Bool {
        let status = SecItemDelete(keychainQuery(clientID) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

@MainActor
struct SpotifySettingsSection: View {
    @ObservedObject var spotify: SpotifyNowPlaying
    var body: some View {
        Section("Spotify") {
            if spotify.connected {
                Button("Disconnect Spotify", role: .destructive) { spotify.disconnect() }
            } else {
                TextField("Spotify Client ID", text: $spotify.clientID)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .disabled(spotify.connecting)
                Button(spotify.connecting ? "Connecting…" : "Connect Spotify") {
                    Task { await spotify.connect() }
                }
                .disabled(spotify.connecting)
                Link("Spotify Developer Dashboard", destination: URL(string: "https://developer.spotify.com/dashboard")!)
                Text("Register this redirect URI in your Spotify app: \(SpotifyNowPlaying.redirect)")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text("Air HUD reads your current track and keeps your Spotify connection in this iPhone’s Keychain.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(spotify.status).font(.caption).foregroundStyle(.secondary)
        }
    }
}

@MainActor
struct SpotifyPlayingCard: View {
    @ObservedObject var spotify: SpotifyNowPlaying
    var body: some View {
        if spotify.connected, let track = spotify.track,
           let url = Bundle.main.url(forResource: "SpotifyLogoWhite", withExtension: "png"),
           let logo = UIImage(contentsOfFile: url.path) {
            Link(destination: track.link) {
                VStack(alignment: .leading, spacing: 12) {
                    Image(uiImage: logo).resizable().scaledToFit().frame(width: 82)
                        .accessibilityLabel("Spotify")
                    HStack(alignment: .center, spacing: 14) {
                        if track.artwork != nil {
                            Group {
                                if let cover = spotify.artwork?.color {
                                    Image(uiImage: cover).resizable().scaledToFit()
                                } else {
                                    Color.secondary.opacity(0.14)
                                }
                            }
                            .frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 4))
                            .accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(track.title).font(.headline)
                            Text(track.artists).font(.subheadline)
                            Text(track.album).font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "arrow.up.right").font(.caption).accessibilityHidden(true)
                    }
                }
                .foregroundStyle(.primary)
                .padding(18)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 20))
            }
            .accessibilityHint("Opens this track in Spotify")
        }
    }
}
