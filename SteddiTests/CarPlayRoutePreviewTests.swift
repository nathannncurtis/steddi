import Testing
import Foundation
import CoreLocation
@testable import Steddi

@Suite("CarPlay route preview")
@MainActor
struct CarPlayRoutePreviewTests {

    private struct Offline: Error {}

    private func drivePreview(planned: [TimeInterval] = [600, 780]) -> DrivePreview {
        let start = DriveTestRoad.point(east: 0)
        let end = DriveTestRoad.point(east: 8_000)
        return DrivePreview(
            routes: planned.map { DriveTestRoad.fetched(from: start, to: end, seconds: $0) },
            context: .place(name: "Library", coordinate: end),
            preferences: RoutePreferences(avoidsTolls: true, avoidsHighways: false)
        )
    }

    @Test("More Routes says how much slower each road is")
    func moreRoutes() {
        func detail(_ index: Int, _ seconds: [TimeInterval]) -> String {
            CarPlayRoutePreview.detail(index, seconds: seconds, distance: "12 mi")
        }
        #expect(detail(0, [600, 840, 640]) == "Fastest, 12 mi")
        #expect(detail(1, [600, 840, 640]) == "4 min slower, 12 mi")
        #expect(detail(2, [600, 840, 640]) == "Same time, 12 mi")
        #expect(detail(0, [840, 600]) == "4 min slower, 12 mi")
        #expect(detail(1, [600, 0]) == "12 mi")
        #expect(detail(0, [600]) == "12 mi")
    }

    @Test("The route card closes half a mile away from every road on it")
    func leftTheRoute() {
        let routes = [DriveTestRoad.line(lengthMeters: 5_000), DriveTestRoad.line(lengthMeters: 5_000, north: 1_000)]
        #expect(!CarPlayRoutePreview.hasLeft(routes, at: DriveTestRoad.point(east: 2_000, north: 1_700)))
        #expect(!CarPlayRoutePreview.hasLeft(routes, at: DriveTestRoad.point(east: 2_000, north: -700)))
        #expect(CarPlayRoutePreview.hasLeft(routes, at: DriveTestRoad.point(east: 2_000, north: 1_900)))
    }

    @Test("The minutes are the live-traffic ones, not the route's planned time")
    func liveMinutes() async {
        var asked: [CLLocationCoordinate2D] = []
        let preview = CarPlayRoutePreview(preview: drivePreview()) { from, to in
            asked = [from, to]
            return 900
        }
        var changes = 0
        preview.onChange = { changes += 1 }
        preview.load()
        await preview.loadTask?.value

        #expect(preview.seconds(for: 0) == 900)
        #expect(preview.seconds(for: 1) == 1080)
        #expect(changes == 1)
        #expect(asked.count == 2)
        #expect(asked.last?.longitude == DriveTestRoad.point(east: 8_000).longitude)
    }

    @Test("With the way around a zone first, the live time still belongs to the quickest route")
    func liveMinutesBehindADetour() async {
        let preview = CarPlayRoutePreview(preview: drivePreview(planned: [960, 600])) { _, _ in 700 }
        preview.load()
        await preview.loadTask?.value
        #expect(preview.seconds(for: 0) == 1060)
        #expect(preview.seconds(for: 1) == 700)
    }

    @Test("A route's no-go zone is named beside its distance, also where there is little room")
    func zoneOnTheChoice() {
        var preview = drivePreview()
        let plain = CarPlayScreen.details(of: preview.routes[0], labels: preview.labels(for: 0), distance: "5 mi")
        #expect(plain == ["5 mi"])
        preview.routes[0].zoneNote = ZoneNote(isAvoided: false, zoneIDs: [UUID()], names: "School zone")
        let marked = CarPlayScreen.details(of: preview.routes[0], labels: preview.labels(for: 0), distance: "5 mi")
        #expect(marked == ["5 mi, Passes through School zone", "Passes through School zone"])
    }

    @Test("The driver can pick a route and start while the minutes are still loading")
    func usableWhileLoading() {
        let preview = CarPlayRoutePreview(preview: drivePreview()) { _, _ in 900 }
        preview.load()
        #expect(preview.seconds(for: 0) == nil)
        #expect(preview.startPlan?.plan.kind == .adhoc)
        preview.select(1)
        #expect(preview.startPlan?.plan.kind == .picked)
        #expect(preview.selectedIndex == 1)
        #expect(preview.startPlan?.context.destinationName == "Library")
        #expect(preview.startPlan?.context.preferences?.avoidsTolls == true)
    }

    @Test("With no live time the planned minutes show and the drive can still start")
    func usableAfterFailure() async {
        let preview = CarPlayRoutePreview(preview: drivePreview()) { _, _ in throw Offline() }
        preview.load()
        await preview.loadTask?.value
        #expect(preview.minutes == .unavailable)
        #expect(preview.seconds(for: 0) == 600)
        #expect(preview.startPlan != nil)
    }

    @Test("A live time that lands after the preview closed changes nothing")
    func lateAnswerIsDropped() async {
        let preview = CarPlayRoutePreview(preview: drivePreview()) { _, _ in 900 }
        var changes = 0
        preview.onChange = { changes += 1 }
        preview.load()
        preview.cancel()
        await preview.loadTask?.value
        #expect(changes == 0)
        #expect(preview.minutes == .loading)
    }
}
