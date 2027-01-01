import CoreLocation
import Foundation
import MapKit
import Observation
import SwiftData

/// Place search as the driver types. New places come from Apple and need a connection; without one,
/// the places already kept on the phone are searched and the reason is given.
@Observable
@MainActor
final class PlaceSearch {
    enum Status: Equatable {
        case idle, searching, found, empty, busy, unreachable
    }

    typealias Ask = @MainActor (String, CLLocationCoordinate2D?) async throws -> [GeocodingResult]

    private enum Answer: Sendable {
        case places([GeocodingResult])
        case failed(AppleMapsTrouble)
    }

    static let timeLimit: TimeInterval = 6

    private(set) var status = Status.idle
    private(set) var results: [GeocodingResult] = []

    /// Runs after each answer is in `results`.
    @ObservationIgnored var onAnswer: (@MainActor () -> Void)?
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    @ObservationIgnored private let ask: Ask

    @ObservationIgnored private let isOnline: @MainActor () -> Bool

    init(
        ask: @escaping Ask = { try await GeocodingService().search(query: $0, proximity: $1) },
        isOnline: @escaping @MainActor () -> Bool = { NetworkReturns.shared.isOnline }
    ) {
        self.ask = ask
        self.isOnline = isOnline
    }

    var message: String? {
        switch status {
        case .idle, .searching, .found: return nil
        case .empty: return "No results. Try the street address."
        case .busy:
            return "Apple's search is busy. Try again in a moment. " + savedPlacesNote
        case .unreachable:
            return "Searching for new places needs a connection. " + savedPlacesNote
        }
    }

    private var savedPlacesNote: String {
        results.isEmpty ? "No saved place matches." : "These are places you saved."
    }

    func clear() {
        task?.cancel()
        results = []
        status = .idle
    }

    /// `kept` is read only when Apple cannot be reached.
    func search(_ text: String, near: CLLocationCoordinate2D?, kept: @escaping @MainActor () -> [GeocodingResult] = { [] }) {
        task?.cancel()
        let query = text.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return clear() }
        status = .searching
        task = Task { [weak self, ask, isOnline] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let answer = await TimeLimit.value(within: Self.timeLimit) { () -> Answer? in
                do {
                    return .places(try await ask(query, near))
                } catch {
                    let trouble = AppleMapsTrouble(error, isOnline: isOnline())
                    return trouble == .nothingFound ? .places([]) : .failed(trouble)
                }
            }
            guard let self, !Task.isCancelled else { return }
            switch answer ?? .failed(AppleMapsTrouble(nil, isOnline: isOnline())) {
            case .places(let found):
                var seen = Set<GeocodingResult.ID>()
                self.results = found.filter { seen.insert($0.id).inserted }
                self.status = found.isEmpty ? .empty : .found
            case .failed(let trouble):
                self.results = kept().filter {
                    $0.name.localizedStandardContains(query) || $0.address.localizedStandardContains(query)
                }
                self.status = trouble == .offline ? .unreachable : .busy
            }
            self.onAnswer?()
        }
    }

    /// Saved places, then trip stops that are not among them.
    static func kept(in context: ModelContext) -> [GeocodingResult] {
        let pins = (try? context.fetch(FetchDescriptor<PinnedLocation>(sortBy: PinnedLocation.listOrder))) ?? []
        let trips = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
        let all = pins.map { GeocodingResult($0) }
            + trips.flatMap(\.orderedStops).map {
                GeocodingResult(name: $0.name, address: $0.address ?? "", coordinate: $0.coordinate)
            }
        return all.reduce(into: []) { kept, place in
            guard !kept.contains(where: {
                $0.name == place.name && RouteGeometry.haversineDistance(from: $0.coordinate, to: place.coordinate) < 100
            }) else { return }
            kept.append(place)
        }
    }
}
