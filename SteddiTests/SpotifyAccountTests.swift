import Foundation
import Testing
@testable import Steddi

/// Stands in for Spotify's servers and keeps what was asked.
@MainActor
final class FakeSpotify {
    struct Answer {
        var status = 200
        var body = ""
        var headers: [String: String] = [:]
    }
    struct Offline: Error {}

    private(set) var requests: [URLRequest] = []
    var answers: [Answer] = []
    var isOffline = false
    /// Held until it finishes, to have two callers wait at once.
    var gate: Task<Void, Never>?

    func transport(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let answer = answers.isEmpty ? Answer(status: 500) : answers.removeFirst()
        await gate?.value
        guard !isOffline, let url = request.url, let response = HTTPURLResponse(
            url: url, statusCode: answer.status, httpVersion: nil, headerFields: answer.headers
        ) else { throw Offline() }
        return (Data(answer.body.utf8), response)
    }

    static func tokens(_ access: String, refresh: String?, seconds: Int = 3600) -> Answer {
        let rotated = refresh.map { ", \"refresh_token\": \"\($0)\"" } ?? ""
        return Answer(body: "{\"access_token\": \"\(access)\", \"token_type\": \"Bearer\", \"expires_in\": \(seconds)\(rotated)}")
    }

    static func fields(_ request: URLRequest) -> [String: String] {
        var parts = URLComponents()
        parts.percentEncodedQuery = request.httpBody.map { String(decoding: $0, as: UTF8.self) }
        return Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }
}

@Suite("Spotify sign-in")
struct SpotifySignInTests {
    private let signIn = SpotifySignIn(verifier: "v", state: "the state")

    @Test("The challenge matches the example in RFC 7636")
    func challenge() {
        let example = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        #expect(SpotifySignIn.challenge(for: example) == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test("Every attempt has its own verifier and state, of a length Spotify accepts")
    func fresh() {
        let first = SpotifySignIn(), second = SpotifySignIn()
        #expect(first.verifier != second.verifier)
        #expect(first.state != second.state)
        #expect((43...128).contains(first.verifier.count))
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        #expect(first.verifier.unicodeScalars.allSatisfy(allowed.contains))
    }

    @Test("The sign-in page gets the challenge, the state and the one permission, and never the verifier")
    func page() throws {
        let attempt = SpotifySignIn()
        let url = attempt.url(clientID: "made-up-id")
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let sent = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        #expect(url.scheme == "https")
        #expect(url.host == "accounts.spotify.com")
        #expect(sent["client_id"] == "made-up-id")
        #expect(sent["response_type"] == "code")
        #expect(sent["redirect_uri"] == "steddi-spotify://callback")
        #expect(sent["scope"] == "user-read-playback-state")
        #expect(sent["state"] == attempt.state)
        #expect(sent["code_challenge_method"] == "S256")
        #expect(sent["code_challenge"] == SpotifySignIn.challenge(for: attempt.verifier))
        #expect(!url.absoluteString.contains(attempt.verifier))
    }

    @Test("The code is taken from the exact callback with this attempt's state")
    func code() throws {
        let url = try #require(URL(string: "steddi-spotify://callback?code=abc&state=the%20state"))
        #expect(try signIn.code(from: url) == "abc")
        let slash = try #require(URL(string: "steddi-spotify://callback/?code=abc&state=the%20state"))
        #expect(try signIn.code(from: slash) == "abc")
    }

    @Test("Any other callback is refused", arguments: [
        "steddi-spotify://callback?code=abc&state=other",
        "steddi-spotify://callback?code=abc",
        "steddi-spotify://callback?state=the%20state",
        "steddi-spotify://callback?code=abc&state=the%20state&state=other",
        "steddi-spotify://callback/more?code=abc&state=the%20state",
        "steddi-spotify://other?code=abc&state=the%20state",
        "steddi://callback?code=abc&state=the%20state"
    ])
    func otherCallbacks(address: String) throws {
        let url = try #require(URL(string: address))
        #expect(throws: SpotifySignIn.Problem.unexpectedCallback) { try signIn.code(from: url) }
    }

    @Test("Saying no on Spotify's page is not an unexpected callback")
    func refused() throws {
        let url = try #require(URL(string: "steddi-spotify://callback?error=access_denied&state=the%20state"))
        #expect(throws: SpotifySignIn.Problem.refused) { try signIn.code(from: url) }
    }

    @Test("Without a client ID in the build there is nothing to offer")
    func clientID() {
        #expect(SpotifyApp.clientID(in: nil) == nil)
        #expect(SpotifyApp.clientID(in: [SpotifyApp.clientIDKey: " "]) == nil)
        #expect(SpotifyApp.clientID(in: [SpotifyApp.clientIDKey: "made-up-id"]) == "made-up-id")
    }

    @Test("The build has the place for the client ID, and the callback is not a link other apps can open")
    func infoPlist() throws {
        let info = try #require(Bundle(for: AppDelegate.self).infoDictionary)
        #expect(info[SpotifyApp.clientIDKey] is String)
        let types = try #require(info["CFBundleURLTypes"] as? [[String: Any]])
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        #expect(schemes == ["steddi"])
    }
}

@Suite("Spotify account")
@MainActor
struct SpotifyAccountTests {
    private let vault = MemoryVault()
    private let spotify = FakeSpotify()
    private let clock = TestClock()

    private func makeAccount(clientID: String? = "made-up-id") -> SpotifyAccount {
        SpotifyAccount(clientID: clientID, vault: vault, transport: spotify.transport, now: { clock.now })
    }

    /// Ends on Spotify's callback with the state it was given.
    private func approve(_ page: URL) throws -> URL? {
        let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems
        let state = try #require(items?.first { $0.name == "state" }?.value)
        return URL(string: "steddi-spotify://callback?code=one-time&state=\(state)")
    }

    private func connected(seconds: Int = 3600) async -> SpotifyAccount {
        let account = makeAccount()
        spotify.answers = [FakeSpotify.tokens("access-1", refresh: "refresh-1", seconds: seconds), .init(status: 204)]
        await account.connect(browser: approve)
        return account
    }

    @Test("Connecting trades the code with the verifier behind the challenge, and no secret")
    func connects() async throws {
        let account = makeAccount()
        var challenge: String?
        spotify.answers = [FakeSpotify.tokens("access-1", refresh: "refresh-1"), .init(status: 204)]
        await account.connect { page in
            challenge = URLComponents(url: page, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "code_challenge" }?.value
            return try approve(page)
        }
        #expect(account.status == .connected)
        #expect(!account.isConnecting)

        let request = try #require(spotify.requests.first)
        let sent = FakeSpotify.fields(request)
        #expect(request.url?.absoluteString == "https://accounts.spotify.com/api/token")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(Set(sent.keys) == ["grant_type", "code", "redirect_uri", "client_id", "code_verifier"])
        #expect(sent["code"] == "one-time")
        #expect(sent["redirect_uri"] == "steddi-spotify://callback")
        #expect(SpotifySignIn.challenge(for: sent["code_verifier"] ?? "") == challenge)

        #expect(try await account.accessToken() == "access-1")
        #expect(makeAccount().status == .connected)
    }

    @Test("A callback with another state is never traded")
    func wrongState() async {
        let account = makeAccount()
        await account.connect { _ in URL(string: "steddi-spotify://callback?code=stolen&state=other") }
        #expect(spotify.requests.isEmpty)
        #expect(account.status == .notConnected)
        #expect(account.connectProblem != nil)
        #expect(vault.value == nil)
    }

    @Test("Each way connecting can fail says something different")
    func problems() async throws {
        let account = makeAccount()
        await account.connect { _ in throw FakeSpotify.Offline() }
        let page = try #require(account.connectProblem)
        await account.connect { _ in URL(string: "steddi-spotify://callback?code=stolen&state=other") }
        let callback = try #require(account.connectProblem)
        spotify.answers = [.init(status: 400, body: "{\"error\": \"invalid_grant\"}")]
        await account.connect(browser: approve)
        let refusal = try #require(account.connectProblem)
        spotify.answers = [.init(status: 503)]
        await account.connect(browser: approve)
        let trouble = try #require(account.connectProblem)
        spotify.isOffline = true
        await account.connect(browser: approve)
        let network = try #require(account.connectProblem)
        #expect(Set([page, callback, refusal, trouble, network]).count == 5)
        #expect(!callback.contains("stolen"))
        #expect(trouble.contains("503"))
    }

    @Test("Closing the page changes nothing and complains about nothing")
    func closed() async {
        let account = makeAccount()
        await account.connect { _ in nil }
        #expect(account.status == .notConnected)
        #expect(account.connectProblem == nil)
        #expect(!account.isConnecting)
    }

    @Test("An account Spotify has not opened Steddi to is told so instead of looking connected")
    func notAllowed() async {
        let account = makeAccount()
        spotify.answers = [FakeSpotify.tokens("access-1", refresh: "refresh-1"), .init(status: 403)]
        await account.connect(browser: approve)
        #expect(account.status == .notConnected)
        #expect(account.connectProblem?.contains("this account") == true)
        #expect(vault.value == nil)
    }

    @Test("A token near its end is renewed, and the refresh token that came with it replaces the old one")
    func rotation() async throws {
        let account = await connected()
        clock.advance(3590)
        spotify.answers = [FakeSpotify.tokens("access-2", refresh: "refresh-2")]
        #expect(try await account.accessToken() == "access-2")
        let firstRequest = try #require(spotify.requests.last)
        let first = FakeSpotify.fields(firstRequest)
        #expect(first == ["grant_type": "refresh_token", "refresh_token": "refresh-1", "client_id": "made-up-id"])
        #expect(vault.value?.contains("refresh-2") == true)
        #expect(vault.value?.contains("refresh-1") == false)

        let afterRelaunch = makeAccount()
        clock.advance(3590)
        spotify.answers = [FakeSpotify.tokens("access-3", refresh: nil)]
        #expect(try await afterRelaunch.accessToken() == "access-3")
        let secondRequest = try #require(spotify.requests.last)
        #expect(FakeSpotify.fields(secondRequest)["refresh_token"] == "refresh-2")
        #expect(vault.value?.contains("refresh-2") == true)
    }

    @Test("Half a year after signing in the connection ends, and renewing does not move that day")
    func connectedUntil() async throws {
        let account = await connected()
        let end = clock.now.addingTimeInterval(180 * 86_400)
        #expect(account.connectedUntil == end)
        clock.advance(90 * 86_400)
        spotify.answers = [FakeSpotify.tokens("access-2", refresh: "refresh-2")]
        _ = try await account.accessToken()
        let relaunched = makeAccount().connectedUntil
        #expect(account.connectedUntil == end)
        #expect(abs(try #require(relaunched).timeIntervalSince(end)) < 1)
        account.disconnect()
        #expect(account.connectedUntil == nil)
    }

    @Test("The phone asks to connect again once, and only when a drive had sound but no connection")
    func reconnectQuestion() {
        #expect(SpotifyReconnectQuestion.isDue(gap: .spotifyEnded, status: .accessLost, hasAsked: false))
        #expect(!SpotifyReconnectQuestion.isDue(gap: .spotifyEnded, status: .accessLost, hasAsked: true))
        #expect(!SpotifyReconnectQuestion.isDue(gap: .spotifyEnded, status: .connected, hasAsked: false))
        #expect(!SpotifyReconnectQuestion.isDue(gap: nil, status: .accessLost, hasAsked: false))
    }

    @Test("Two callers share one renewal, since the old refresh token works once")
    func oneRenewal() async throws {
        let account = await connected()
        clock.advance(4000)
        let before = spotify.requests.count
        spotify.answers = [FakeSpotify.tokens("access-2", refresh: "refresh-2")]
        let (open, opener) = AsyncStream<Void>.makeStream()
        spotify.gate = Task { for await _ in open {} }
        let first = Task { try await account.accessToken() }
        let second = Task { try await account.accessToken() }
        while spotify.requests.count == before { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        opener.finish()
        #expect(try await first.value == "access-2")
        #expect(try await second.value == "access-2")
        #expect(spotify.requests.count == before + 1)
    }

    @Test("Access revoked at Spotify asks the driver to connect again, also after a relaunch")
    func revoked() async {
        let account = await connected()
        clock.advance(4000)
        spotify.answers = [.init(status: 400, body: "{\"error\": \"invalid_grant\"}")]
        await #expect(throws: SpotifyProblem.accessLost) { try await account.accessToken() }
        #expect(account.status == .accessLost)
        #expect(vault.value?.contains("refresh-1") == false)
        #expect(makeAccount().status == .accessLost)
    }

    @Test("Trouble on the way keeps the connection", arguments: [429, 500, 503, 400])
    func troubleKeepsConnection(status: Int) async throws {
        let account = await connected()
        clock.advance(4000)
        spotify.answers = [.init(status: status, body: "{\"error\": \"invalid_client\"}", headers: ["Retry-After": "7"])]
        let expected: SpotifyProblem = status == 429 ? .wait(7) : .unavailable
        await #expect(throws: expected) { try await account.accessToken() }
        #expect(account.status == .connected)
        spotify.answers = [FakeSpotify.tokens("access-2", refresh: nil)]
        #expect(try await account.accessToken() == "access-2")
    }

    @Test("No signal keeps the connection")
    func offline() async {
        let account = await connected()
        clock.advance(4000)
        spotify.isOffline = true
        await #expect(throws: SpotifyProblem.unavailable) { try await account.accessToken() }
        #expect(account.status == .connected)
    }

    @Test("A Keychain that is locked at launch is read again, not taken for no connection")
    func lockedKeychain() async throws {
        _ = await connected()
        vault.isLocked = true
        let relaunched = makeAccount()
        #expect(relaunched.status == .notConnected)
        vault.isLocked = false
        #expect(try await relaunched.accessToken() == "access-1")
        #expect(relaunched.status == .connected)
    }

    @Test("Disconnecting deletes the tokens, and an answer still on its way does not bring them back")
    func disconnects() async throws {
        let account = await connected()
        clock.advance(4000)
        spotify.answers = [FakeSpotify.tokens("access-2", refresh: "refresh-2")]
        let before = spotify.requests.count
        let (open, opener) = AsyncStream<Void>.makeStream()
        spotify.gate = Task { for await _ in open {} }
        let late = Task { try await account.accessToken() }
        while spotify.requests.count == before { await Task.yield() }
        #expect(account.disconnect())
        opener.finish()
        _ = await late.result
        #expect(account.status == .notConnected)
        #expect(vault.value == nil)
        await #expect(throws: SpotifyProblem.notConnected) { try await account.accessToken() }
    }

    @Test("A connection that can't be deleted still shows as connected")
    func disconnectRefused() async {
        let account = await connected()
        vault.refusesChanges = true
        #expect(!account.disconnect())
        #expect(account.status == .connected)
    }
}

@Suite("Spotify player")
@MainActor
struct SpotifyPlayerTests {
    private let vault = MemoryVault()
    private let spotify = FakeSpotify()

    static func track(
        device: String = "Smartphone", isActive: Bool = true, isPlaying: Bool = true
    ) -> String {
        """
        {"device": {"id": null, "is_active": \(isActive), "name": "Phone", "type": "\(device)"},
         "is_playing": \(isPlaying), "progress_ms": 61000, "currently_playing_type": "track",
         "item": {"type": "track", "name": "Long Road", "duration_ms": 200000,
          "artists": [{"name": "The Lanes"}, {"name": "Mile Marker"}],
          "album": {"name": "Miles", "images": [
            {"url": "https://i.scdn.co/image/large", "width": 640, "height": 640},
            {"url": "https://i.scdn.co/image/medium", "width": 300, "height": 300},
            {"url": "https://i.scdn.co/image/small", "width": 64, "height": 64}]}}}
        """
    }

    private func makePlayer() async -> (SpotifyPlayer, SpotifyAccount) {
        let account = SpotifyAccount(clientID: "made-up-id", vault: vault, transport: spotify.transport)
        spotify.answers = [FakeSpotify.tokens("access-1", refresh: "refresh-1"), .init(status: 204)]
        await account.connect { page in
            let state = URLComponents(url: page, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "state" }?.value ?? ""
            return URL(string: "steddi-spotify://callback?code=one-time&state=\(state)")
        }
        return (SpotifyPlayer(account: account, transport: spotify.transport), account)
    }

    @Test("A song has its title, artists, place, length and a cover that is sharp on the card")
    func song() throws {
        let playback = try #require(try SpotifyPlayer.playback(from: Data(Self.track().utf8)))
        #expect(playback == SpotifyPlayback(
            title: "Long Road", artist: "The Lanes, Mile Marker",
            artworkURL: URL(string: "https://i.scdn.co/image/medium"),
            elapsed: 61, duration: 200, isPlaying: true, isOnPhone: true, deviceType: "Smartphone"
        ))
    }

    @Test("A podcast shows the episode and the name of the show")
    func episode() throws {
        let body = """
        {"device": {"is_active": true, "type": "smartphone"}, "is_playing": true, "progress_ms": 1000,
         "currently_playing_type": "episode",
         "item": {"type": "episode", "name": "Bridges", "duration_ms": 1800000,
          "images": [{"url": "https://i.scdn.co/image/show", "width": null, "height": null}],
          "show": {"name": "Road Notes", "publisher": "Someone"}}}
        """
        let playback = try #require(try SpotifyPlayer.playback(from: Data(body.utf8)))
        #expect(playback.title == "Bridges")
        #expect(playback.artist == "Road Notes")
        #expect(playback.artworkURL?.absoluteString == "https://i.scdn.co/image/show")
        #expect(playback.duration == 1800)
    }

    @Test("Only an active phone counts as this phone", arguments: ["Computer", "Speaker", "TV", "Tablet"])
    func otherDevices(type: String) throws {
        let elsewhere = try #require(try SpotifyPlayer.playback(from: Data(Self.track(device: type).utf8)))
        #expect(!elsewhere.isOnPhone)
        let idle = try #require(try SpotifyPlayer.playback(from: Data(Self.track(isActive: false).utf8)))
        #expect(!idle.isOnPhone)
    }

    @Test("An advert has no song")
    func advert() throws {
        let body = "{\"device\": {\"is_active\": true, \"type\": \"Smartphone\"}, \"is_playing\": true, \"progress_ms\": 0, \"item\": null}"
        #expect(try SpotifyPlayer.playback(from: Data(body.utf8)) == nil)
    }

    @Test("The request asks for podcasts too and carries the token only in its header")
    func request() async throws {
        let (player, _) = await makePlayer()
        spotify.answers = [.init(body: Self.track())]
        #expect(try await player.current()?.title == "Long Road")
        let sent = try #require(spotify.requests.last)
        #expect(sent.url?.absoluteString == "https://api.spotify.com/v1/me/player?additional_types=track,episode")
        #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer access-1")
    }

    @Test("A refused token is renewed once")
    func renewsAfterRefusal() async throws {
        let (player, account) = await makePlayer()
        spotify.answers = [.init(status: 401), FakeSpotify.tokens("access-2", refresh: nil), .init(body: Self.track())]
        #expect(try await player.current()?.title == "Long Road")
        #expect(account.status == .connected)
    }

    @Test("A fresh token that is refused too ends the connection")
    func losesAccess() async {
        let (player, account) = await makePlayer()
        spotify.answers = [.init(status: 401), FakeSpotify.tokens("access-2", refresh: nil), .init(status: 401)]
        await #expect(throws: SpotifyProblem.accessLost) { try await player.current() }
        #expect(account.status == .accessLost)
    }

    @Test("Spotify's answers other than a song")
    func otherAnswers() async throws {
        let (player, account) = await makePlayer()
        spotify.answers = [.init(status: 204)]
        #expect(try await player.current() == nil)
        spotify.answers = [.init(status: 429, headers: ["Retry-After": "90"])]
        await #expect(throws: SpotifyProblem.wait(90)) { try await player.current() }
        spotify.answers = [.init(status: 403)]
        await #expect(throws: SpotifyProblem.notAllowed) { try await player.current() }
        spotify.answers = [.init(status: 502)]
        await #expect(throws: SpotifyProblem.unavailable) { try await player.current() }
        #expect(account.status == .connected)
    }
}
