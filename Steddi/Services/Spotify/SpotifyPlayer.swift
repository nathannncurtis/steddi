import Foundation

/// What a Spotify account is playing, and on what kind of device.
struct SpotifyPlayback: Equatable {
    var title: String
    var artist: String
    var artworkURL: URL?
    var elapsed: TimeInterval
    var duration: TimeInterval
    var isPlaying: Bool
    var isOnPhone: Bool
    var deviceType: String?
}

/// Reads the account's player.
@MainActor
struct SpotifyPlayer {
    let account: SpotifyAccount
    let transport: SpotifyTransport

    /// Nil when nothing is playing, or only an advert.
    func current() async throws -> SpotifyPlayback? {
        let token = try await account.accessToken()
        var (data, response) = try await send(token)
        if response.statusCode == 401 {
            (data, response) = try await send(account.accessToken(insteadOf: token))
            if response.statusCode == 401 {
                account.loseAccess()
                throw SpotifyProblem.accessLost
            }
        }
        switch response.statusCode {
        case 200: return try Self.playback(from: data)
        case 204: return nil
        case 403: throw SpotifyProblem.notAllowed
        case 429: throw SpotifyProblem.wait(Self.retryAfter(response))
        default: throw SpotifyProblem.unavailable
        }
    }

    private func send(_ access: String) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport(Self.request(access: access))
        } catch {
            throw SpotifyProblem.sending(error)
        }
    }

    nonisolated static func request(access: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.spotify.com/v1/me/player?additional_types=track,episode")!)
        request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        return request
    }

    nonisolated static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval {
        let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init) ?? 60
        return seconds.isFinite ? max(1, seconds) : 60
    }

    // MARK: - Answer

    private struct Answer: Decodable {
        struct Device: Decodable {
            var isActive: Bool
            var type: String
        }
        struct Named: Decodable { var name: String }
        struct Picture: Decodable {
            var url: String
            var width: Int?
        }
        struct Album: Decodable { var images: [Picture]? }
        struct Show: Decodable {
            var name: String
            var images: [Picture]?
        }
        struct Item: Decodable {
            var name: String
            var durationMs: Double
            var artists: [Named]?
            var album: Album?
            var show: Show?
            var images: [Picture]?
        }

        var device: Device?
        var isPlaying: Bool
        var progressMs: Double?
        var item: Item?
    }

    nonisolated static func playback(from data: Data) throws -> SpotifyPlayback? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let answer = try? decoder.decode(Answer.self, from: data) else { throw SpotifyProblem.unavailable }
        guard let item = answer.item, !item.name.isEmpty else { return nil }
        let pictures = item.album?.images ?? item.images ?? item.show?.images ?? []
        return SpotifyPlayback(
            title: item.name,
            artist: item.show?.name ?? (item.artists ?? []).map(\.name).joined(separator: ", "),
            artworkURL: artworkURL(among: pictures),
            elapsed: (answer.progressMs ?? 0) / 1000,
            duration: item.durationMs / 1000,
            isPlaying: answer.isPlaying,
            isOnPhone: answer.device.map {
                $0.isActive && ["smartphone", "automobile"].contains($0.type.lowercased())
            } ?? false,
            deviceType: answer.device?.type
        )
    }

    /// The smallest picture that is sharp on the card at three pixels a point.
    private nonisolated static func artworkURL(among pictures: [Answer.Picture]) -> URL? {
        let bySize = pictures.sorted { ($0.width ?? 0) < ($1.width ?? 0) }
        let picked = bySize.first { ($0.width ?? 0) >= 120 } ?? bySize.last
        guard let url = picked.flatMap({ URL(string: $0.url) }), url.scheme == "https" else { return nil }
        return url
    }
}
