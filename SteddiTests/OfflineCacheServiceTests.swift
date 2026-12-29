import Testing
import Foundation
import CoreLocation
@testable import Steddi

@Suite("Downloaded routes")
struct OfflineCacheServiceTests {
    private let road = TestRoad.bend

    private func route(seconds: Double? = nil) -> Route {
        Route(
            rank: 0, encodedPolyline: PolylineEncoder.encode(road.line, precision: 6),
            distanceMeters: 10_000, typicalDurationSeconds: seconds, source: .recorded
        )
    }

    private func turns() -> DirectionsRoute {
        let steps = zip(["Head north on First St", "Turn right onto Main St", "Arrive at your destination"], road.line)
            .map { DirectionsStep(instructions: $0, distance: 5000, maneuverType: "arrow.up", coordinate: $1) }
        return DirectionsRoute(
            encodedPolyline: PolylineEncoder.encode(road.line, precision: 6),
            distance: 10_000, duration: 700, legs: [DirectionsLeg(steps: steps)]
        )
    }

    @Test("A downloaded route guides after a relaunch without a network, with road names and a time")
    func guidesOffline() async throws {
        let folder = temporaryDirectory()
        let saved = route()
        let found = turns()
        let online = OfflineCacheService(directory: folder, turnFinder: { _ in found })
        try online.downloadRoute(saved)
        await online.turnTasks[saved.id]?.value

        let offline = OfflineCacheService(directory: folder, turnFinder: { _ in nil })
        #expect(offline.downloadedRouteIDs == [saved.id])
        let guidance = try #require(offline.guidance(for: saved))
        #expect(guidance.coordinates.count == 3)
        #expect(guidance.steps.map(\.instruction).contains("Turn right onto Main St"))
        #expect(guidance.expectedTravelTime == 700)
    }

    @Test("Without a network at download time the route still guides from its shape")
    func guidesFromShape() async throws {
        let saved = route(seconds: 800)
        let service = OfflineCacheService(directory: temporaryDirectory(), turnFinder: { _ in nil })
        try service.downloadRoute(saved)
        await service.turnTasks[saved.id]?.value
        let guidance = try #require(service.guidance(for: saved))
        #expect(!guidance.steps.isEmpty)
        #expect(guidance.expectedTravelTime == 800)
    }

    @Test("Downloads made by older versions still load")
    func oldFile() throws {
        let folder = temporaryDirectory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let saved = route()
        let old: [String: Any] = [
            "routeID": saved.id.uuidString, "encodedPolyline": saved.encodedPolyline,
            "distanceMeters": 10_000, "typicalDurationSeconds": 650, "cachedAt": 800_000_000,
        ]
        try JSONSerialization.data(withJSONObject: old).write(to: folder.appending(path: "\(saved.id.uuidString).json"))
        let service = OfflineCacheService(directory: folder, turnFinder: { _ in nil })
        #expect(service.downloadedRouteIDs == [saved.id])
        #expect(service.guidance(for: saved)?.expectedTravelTime == 650)
    }

    @Test("A broken line is refused instead of being marked as downloaded")
    func refusesBrokenLine() {
        let service = OfflineCacheService(directory: temporaryDirectory(), turnFinder: { _ in nil })
        let broken = Route(rank: 0, encodedPolyline: "")
        #expect(throws: OfflineRouteError.self) { try service.downloadRoute(broken) }
        #expect(service.downloadedRouteIDs.isEmpty)
        #expect(service.guidance(for: broken) == nil)
    }

    @Test("Deleted routes leave no download behind")
    func cleansUp() throws {
        let folder = temporaryDirectory()
        let service = OfflineCacheService(directory: folder, turnFinder: { _ in nil })
        let kept = route(seconds: 1), gone = route(seconds: 1), removed = route(seconds: 1)
        for item in [kept, gone, removed] { try service.downloadRoute(item) }
        service.deleteDownloadedRoute(removed)
        service.removeDownloads(except: [kept.id])
        #expect(OfflineCacheService(directory: folder, turnFinder: { _ in nil }).downloadedRouteIDs == [kept.id])
    }
}
