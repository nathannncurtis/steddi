import Foundation
import CoreLocation
import Observation

/// Everything needed to start guidance on a saved route without a network.
struct RouteGuidance {
    let coordinates: [CLLocationCoordinate2D]
    let steps: [NavStep]
    let expectedTravelTime: TimeInterval?
}

enum OfflineRouteError: Error {
    case unusableLine
}

/// Keeps downloaded routes on disk and hands saved routes to navigation.
@Observable
final class OfflineCacheService {
    typealias TurnFinder = ([CLLocationCoordinate2D]) async -> DirectionsRoute?

    private(set) var downloadedRouteIDs: Set<UUID> = []

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let turnFinder: TurnFinder
    @ObservationIgnored private(set) var turnTasks: [UUID: Task<Void, Never>] = [:]

    init(
        directory: URL? = nil,
        turnFinder: @escaping TurnFinder = { await MapMatchingService().namedTurns(along: $0) }
    ) {
        self.directory = directory
            ?? URL.documentsDirectory.appending(path: "DownloadedRoutes", directoryHint: .isDirectory)
        self.turnFinder = turnFinder
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: nil)) ?? []
        downloadedRouteIDs = Set(files.compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) })
    }

    /// Stores the route at once. Recorded routes without road names or a time get both while there is a network.
    func downloadRoute(_ route: Route) throws {
        let line = PolylineEncoder.decode(route.encodedPolyline, precision: 6)
        guard line.count >= 2 else { throw OfflineRouteError.unusableLine }
        let copy = CachedRouteData(
            routeID: route.id,
            encodedPolyline: route.encodedPolyline,
            distanceMeters: route.distanceMeters,
            typicalDurationSeconds: route.typicalDurationSeconds,
            cachedAt: Date()
        )
        try write(copy)
        downloadedRouteIDs.insert(route.id)

        guard route.savedNavSteps == nil || route.typicalDurationSeconds == nil else { return }
        turnTasks[route.id]?.cancel()
        turnTasks[route.id] = Task { @MainActor [weak self] in
            await self?.addTurns(to: copy, line: line)
        }
    }

    func deleteDownloadedRoute(_ route: Route) {
        delete(route.id)
    }

    /// Removes downloads whose route no longer exists.
    func removeDownloads(except routeIDs: Set<UUID>) {
        for id in downloadedRouteIDs.subtracting(routeIDs) { delete(id) }
    }

    func downloadedCopy(of route: Route) -> CachedRouteData? {
        guard let data = try? Data(contentsOf: fileURL(route.id)),
              let copy = try? JSONDecoder().decode(CachedRouteData.self, from: data),
              copy.encodedPolyline == route.encodedPolyline else { return nil }
        return copy
    }

    /// The one call that starts a saved route. Uses no network; nil means the line is unusable and live routing is needed.
    func guidance(for route: Route) -> RouteGuidance? {
        let line = PolylineEncoder.decode(route.encodedPolyline, precision: 6)
        guard line.count >= 2 else { return nil }
        let copy = downloadedCopy(of: route)
        let downloaded = copy?.steps?.filter { !$0.instruction.isEmpty }.map(\.toNavStep) ?? []
        let steps = route.savedNavSteps ?? (downloaded.isEmpty ? CustomRouteBuilder.buildSteps(from: line) : downloaded)
        return RouteGuidance(
            coordinates: line,
            steps: steps,
            expectedTravelTime: route.typicalDurationSeconds ?? copy?.typicalDurationSeconds
        )
    }

    // MARK: - Private

    @MainActor
    private func addTurns(to copy: CachedRouteData, line: [CLLocationCoordinate2D]) async {
        guard let found = await turnFinder(line), !Task.isCancelled,
              downloadedRouteIDs.contains(copy.routeID) else { return }
        var complete = copy
        complete.steps = found.legs.flatMap(\.steps).map { SavedStep(from: $0) }
        complete.typicalDurationSeconds = copy.typicalDurationSeconds ?? found.duration
        try? write(complete)
    }

    private func delete(_ id: UUID) {
        turnTasks.removeValue(forKey: id)?.cancel()
        try? FileManager.default.removeItem(at: fileURL(id))
        downloadedRouteIDs.remove(id)
    }

    private func write(_ copy: CachedRouteData) throws {
        try JSONEncoder().encode(copy).write(to: fileURL(copy.routeID), options: .atomic)
    }

    private func fileURL(_ id: UUID) -> URL {
        directory.appending(path: "\(id.uuidString).json")
    }
}

struct CachedRouteData: Codable {
    let routeID: UUID
    let encodedPolyline: String
    let distanceMeters: Double?
    var typicalDurationSeconds: Double?
    /// Road-name turns fetched for routes saved without any. Absent in older downloads.
    var steps: [SavedStep]?
    let cachedAt: Date
}
