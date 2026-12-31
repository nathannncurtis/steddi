import CryptoKit
import Foundation

enum SpotifyApp {
    static let clientIDKey = "SpotifyClientID"
    static let callbackScheme = "steddi-spotify"
    static let redirectURI = "steddi-spotify://callback"
    static let scope = "user-read-playback-state"

    /// Nil until the build has an ID, and then nothing about Spotify is offered.
    static func clientID(in info: [String: Any]?) -> String? {
        let id = (info?[clientIDKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return id.isEmpty ? nil : id
    }
}

/// One attempt to sign in: Authorization Code with PKCE, which needs no client secret.
struct SpotifySignIn {
    enum Problem: Error, Equatable {
        case refused
        case unexpectedCallback
    }

    let verifier: String
    let state: String

    init() {
        self.init(verifier: Self.randomText(bytes: 64), state: Self.randomText(bytes: 32))
    }

    init(verifier: String, state: String) {
        self.verifier = verifier
        self.state = state
    }

    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    func url(clientID: String) -> URL {
        var parts = URLComponents(string: "https://accounts.spotify.com/authorize")!
        parts.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: SpotifyApp.redirectURI),
            URLQueryItem(name: "scope", value: SpotifyApp.scope),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: Self.challenge(for: verifier))
        ]
        return parts.url!
    }

    /// The one-time code, only from the callback address, with or without a closing slash, and with this attempt's own state.
    func code(from callback: URL) throws -> String {
        guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              [SpotifyApp.redirectURI, SpotifyApp.redirectURI + "/"]
                .contains(String(callback.absoluteString.prefix(while: { $0 != "?" && $0 != "#" }))),
              value("state", in: parts) == state else { throw Problem.unexpectedCallback }
        if value("error", in: parts) != nil { throw Problem.refused }
        guard let code = value("code", in: parts), !code.isEmpty else { throw Problem.unexpectedCallback }
        return code
    }

    /// Nil when the name is missing or given twice.
    private func value(_ name: String, in parts: URLComponents) -> String? {
        let matches = (parts.queryItems ?? []).filter { $0.name == name }
        return matches.count == 1 ? matches[0].value : nil
    }

    private static func randomText(bytes: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return base64URL(Data((0..<bytes).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
