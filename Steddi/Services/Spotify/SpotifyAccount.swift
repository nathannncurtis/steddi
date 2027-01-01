import Foundation
import Observation

enum SpotifyProblem: Error, Equatable {
    case notConnected
    /// The connection ended at Spotify, so only signing in again helps.
    case accessLost
    /// Spotify has not opened Steddi to this account.
    case notAllowed
    case wait(TimeInterval)
    case unavailable
    /// The phone had no connection, so the request never reached Spotify.
    case offline

    private static let offlineCodes: Set<URLError.Code> = [
        .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
        .dataNotAllowed, .internationalRoamingOff
    ]

    static func sending(_ error: Error) -> SpotifyProblem {
        (error as? URLError).map { offlineCodes.contains($0.code) } == true ? .offline : .unavailable
    }
}

typealias SpotifyTransport = @MainActor (URLRequest) async throws -> (Data, HTTPURLResponse)

/// The driver's Spotify connection: signing in, keeping the tokens and renewing them.
@MainActor
@Observable
final class SpotifyAccount {
    enum Status: Equatable {
        case notConnected, connected, accessLost
    }

    private struct Tokens: Codable {
        var access: String
        var refresh: String
        var expires: Date
        /// When the driver signed in. Nil for a connection from before this was kept.
        var connected: Date?
    }

    /// What the Keychain holds. No tokens means Spotify ended the connection.
    private struct Saved: Codable {
        var tokens: Tokens?
    }

    private struct TokenAnswer: Decodable {
        var accessToken: String
        var refreshToken: String?
        var expiresIn: TimeInterval
    }

    private struct TokenRefusal: Decodable {
        var error: String
    }

    static let shared = SpotifyAccount(
        clientID: SpotifyApp.clientID(in: Bundle.main.infoDictionary),
        vault: KeychainVault(service: "to.nathancurtis.steddi.spotify", account: "tokens"),
        transport: SpotifyAccount.liveTransport
    )

    /// Leaves no cookies or cached answers on the phone.
    static let liveTransport: SpotifyTransport = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration)
        return { request in
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw SpotifyProblem.unavailable }
            return (data, http)
        }
    }()

    private(set) var status = Status.notConnected
    /// Spotify ends a connection this long after the sign-in, and renewing does not extend it.
    static let lifetime: TimeInterval = 180 * 24 * 60 * 60
    private(set) var connectedUntil: Date?
    private(set) var isConnecting = false
    /// Why the last try to connect did not work, in words for the driver.
    private(set) var connectProblem: String?

    var isOffered: Bool { clientID != nil }

    @ObservationIgnored private let clientID: String?
    @ObservationIgnored private let vault: any SecretVault
    @ObservationIgnored private let transport: SpotifyTransport
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var tokens: Tokens? {
        didSet { connectedUntil = tokens?.connected?.addingTimeInterval(Self.lifetime) }
    }
    @ObservationIgnored private var hasRead = false
    @ObservationIgnored private var hasUnsavedTokens = false
    @ObservationIgnored private var renewal: Task<String, Error>?
    /// Spotify's last answer to a request for tokens, nil when none came.
    @ObservationIgnored private var tokenStatus: Int?
    /// Changes with every sign-in and disconnect, so an answer to an older question is dropped.
    @ObservationIgnored private var connection = 0

    init(
        clientID: String?, vault: any SecretVault, transport: @escaping SpotifyTransport,
        now: @escaping () -> Date = { Date() }
    ) {
        self.clientID = clientID
        self.vault = vault
        self.transport = transport
        self.now = now
        readIfNeeded()
    }

    // MARK: - Connect

    /// `browser` shows Spotify's page and gives back the address it ends on, or nil when the driver closes it.
    func connect(browser: @MainActor (URL) async throws -> URL?) async {
        guard let clientID, !isConnecting else { return }
        isConnecting = true
        connectProblem = nil
        defer { isConnecting = false }
        let attempt = connection
        let signIn = SpotifySignIn()
        tokenStatus = nil
        let answered: URL?
        do {
            answered = try await browser(signIn.url(clientID: clientID))
        } catch {
            connectProblem = "Spotify's sign-in page didn't work (error \((error as NSError).code)). Try again."
            return
        }
        guard let callback = answered else { return }
        do {
            let code = try signIn.code(from: callback)
            let answer = try await requestTokens([
                "grant_type": "authorization_code", "code": code, "redirect_uri": SpotifyApp.redirectURI,
                "client_id": clientID, "code_verifier": signIn.verifier
            ])
            guard let refresh = answer.refreshToken else { throw SpotifyProblem.unavailable }
            try await checkAllowed(answer.accessToken)
            guard attempt == connection else { return }
            connection += 1
            renewal = nil
            hasRead = true
            keep(makeTokens(from: answer, refresh: refresh, connected: now()))
        } catch SpotifySignIn.Problem.refused {
            connectProblem = "Spotify wasn't connected."
        } catch SpotifySignIn.Problem.unexpectedCallback {
            // Without the query, which holds the one-time code.
            let address = callback.absoluteString.prefix { $0 != "?" && $0 != "#" }
            connectProblem = "Spotify's sign-in ended at an address Steddi didn't expect (\(address)). Try again."
        } catch SpotifyProblem.accessLost {
            connectProblem = "Spotify turned the sign-in down. Try again."
        } catch SpotifyProblem.notAllowed {
            connectProblem = "Spotify doesn't let this account use Steddi yet."
        } catch {
            connectProblem = tokenStatus.map { "Spotify answered with an error (\($0)). Try again." }
                ?? "Steddi couldn't reach Spotify. Try again."
        }
    }

    /// Spotify signs anyone in, then refuses accounts the app has not been opened to.
    private func checkAllowed(_ access: String) async throws {
        guard let (_, response) = try? await transport(SpotifyPlayer.request(access: access)) else { return }
        if response.statusCode == 403 { throw SpotifyProblem.notAllowed }
    }

    /// False when the Keychain refused, and then the connection is still there to try again.
    @discardableResult
    func disconnect() -> Bool {
        do {
            try vault.remove()
        } catch {
            return false
        }
        connection += 1
        renewal = nil
        tokens = nil
        hasRead = true
        hasUnsavedTokens = false
        connectProblem = nil
        status = .notConnected
        return true
    }

    // MARK: - Tokens

    /// A token that works now. `refused` is one Spotify just turned down.
    func accessToken(insteadOf refused: String? = nil) async throws -> String {
        guard clientID != nil else { throw SpotifyProblem.notConnected }
        readIfNeeded()
        if status == .accessLost { throw SpotifyProblem.accessLost }
        guard let tokens else { throw SpotifyProblem.notConnected }
        if hasUnsavedTokens { keep(tokens) }
        if tokens.access != refused, tokens.expires.timeIntervalSince(now()) > 60 { return tokens.access }
        // Renewing can replace the refresh token, so a second renewal with the old one would end the connection.
        if let renewal { return try await renewal.value }
        let attempt = connection
        let task = Task { try await renew(tokens, attempt: attempt) }
        renewal = task
        defer { if attempt == connection { renewal = nil } }
        return try await task.value
    }

    /// Spotify refused a token it had just issued.
    func loseAccess() {
        tokens = nil
        status = .accessLost
        hasUnsavedTokens = false
        write(Saved(tokens: nil))
    }

    private func renew(_ old: Tokens, attempt: Int) async throws -> String {
        do {
            let answer = try await requestTokens([
                "grant_type": "refresh_token", "refresh_token": old.refresh, "client_id": clientID ?? ""
            ])
            guard attempt == connection else { throw SpotifyProblem.notConnected }
            keep(makeTokens(from: answer, refresh: answer.refreshToken ?? old.refresh, connected: old.connected))
            return answer.accessToken
        } catch SpotifyProblem.accessLost {
            guard attempt == connection else { throw SpotifyProblem.notConnected }
            loseAccess()
            throw SpotifyProblem.accessLost
        }
    }

    private func requestTokens(_ fields: [String: String]) async throws -> TokenAnswer {
        var request = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.form(fields).utf8)
        let sent: (Data, HTTPURLResponse)
        do {
            sent = try await transport(request)
        } catch {
            throw SpotifyProblem.sending(error)
        }
        let (data, response) = sent
        tokenStatus = response.statusCode
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        switch response.statusCode {
        case 200:
            guard let answer = try? decoder.decode(TokenAnswer.self, from: data) else { throw SpotifyProblem.unavailable }
            return answer
        case 429:
            throw SpotifyProblem.wait(SpotifyPlayer.retryAfter(response))
        default:
            let refusal = try? decoder.decode(TokenRefusal.self, from: data)
            throw refusal?.error == "invalid_grant" ? SpotifyProblem.accessLost : SpotifyProblem.unavailable
        }
    }

    static func form(_ fields: [String: String]) -> String {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return fields.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: plain) ?? "")" }
            .joined(separator: "&")
    }

    private func makeTokens(from answer: TokenAnswer, refresh: String, connected: Date?) -> Tokens {
        Tokens(
            access: answer.accessToken, refresh: refresh, expires: now().addingTimeInterval(answer.expiresIn),
            connected: connected
        )
    }

    // MARK: - Keychain

    private func keep(_ new: Tokens) {
        hasUnsavedTokens = !write(Saved(tokens: new))
        tokens = new
        status = .connected
    }

    @discardableResult
    private func write(_ saved: Saved) -> Bool {
        do {
            try vault.write(String(decoding: JSONEncoder().encode(saved), as: UTF8.self))
            return true
        } catch {
            return false
        }
    }

    /// A locked Keychain throws. That is not the same as having no connection, so it is read again later.
    private func readIfNeeded() {
        guard !hasRead, clientID != nil, let stored = try? vault.read() ?? "" else { return }
        hasRead = true
        guard let saved = try? JSONDecoder().decode(Saved.self, from: Data(stored.utf8)) else { return }
        tokens = saved.tokens
        status = saved.tokens == nil ? .accessLost : .connected
    }

    /// Reads the Keychain again if it was locked before.
    func reload() { readIfNeeded() }
}
