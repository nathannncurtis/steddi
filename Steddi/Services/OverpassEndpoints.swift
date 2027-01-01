import Foundation
import Network

/// The only OpenStreetMap servers a route is ever sent to, tried in order.
enum OverpassEndpoints {
    static let all = [
        "https://overpass.private.coffee/api/interpreter",
        "https://overpass-api.de/api/interpreter",
    ]
    /// Public instances answer 406 to generic agents.
    static let userAgent = "Steddi/1.0 (steddi.io)"
}

enum OverpassError: Error {
    case runtime(String)
    case missingCoordinates

    /// Overpass reports a query it gave up on as HTTP 200 with a remark and partial data.
    static func check(remark: String?) throws {
        if let remark, remark.contains("runtime error") { throw OverpassError.runtime(remark) }
    }
}

/// Lets one request through at a time: Overpass refuses parallel queries from one address.
actor OverpassQueue {
    static let shared = OverpassQueue()

    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        guard isBusy else {
            isBusy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func leave() {
        if waiting.isEmpty {
            isBusy = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}

/// Servers that turned a request away, and when each may be asked again.
@MainActor
final class OverpassRefusals {
    static let shared = OverpassRefusals()

    private var until: [String: Date] = [:]

    func isResting(_ endpoint: String, at time: Date) -> Bool {
        until[endpoint].map { time < $0 } ?? false
    }

    func note(_ response: HTTPURLResponse, from endpoint: String, at time: Date) {
        switch response.statusCode {
        case 429:
            // The usage rules ask for at least 30 s.
            let asked = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 0
            until[endpoint] = time.addingTimeInterval(min(3_600, max(60, asked)))
        case 403, 406:
            // Blocked, which asking again only prolongs.
            until[endpoint] = time.addingTimeInterval(3_600)
        default:
            break
        }
    }
}

/// Counts how often the phone has regained a connection.
@MainActor
final class NetworkReturns {
    static let shared = NetworkReturns()

    private(set) var count = 0
    private(set) var isOnline = true
    private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in self?.note(online: online) }
        }
        monitor.start(queue: .main)
    }

    private func note(online: Bool) {
        if online && !isOnline { count += 1 }
        isOnline = online
    }
}
