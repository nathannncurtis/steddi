import Testing
import MapKit
import SwiftUI
@testable import Steddi

@Suite("Route preview layout")
struct RoutePreviewLayoutTests {

    private static let portrait: [RoutePreviewLayout] = [
        RoutePreviewLayout(safeSize: CGSize(width: 375, height: 647), insets: EdgeInsets(top: 20, leading: 0, bottom: 0, trailing: 0)),
        RoutePreviewLayout(safeSize: CGSize(width: 375, height: 728), insets: EdgeInsets(top: 50, leading: 0, bottom: 34, trailing: 0)),
        RoutePreviewLayout(safeSize: CGSize(width: 440, height: 860), insets: EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0))
    ]
    private static let landscape: [RoutePreviewLayout] = [
        RoutePreviewLayout(safeSize: CGSize(width: 667, height: 375), insets: EdgeInsets()),
        RoutePreviewLayout(safeSize: CGSize(width: 712, height: 354), insets: EdgeInsets(top: 0, leading: 50, bottom: 21, trailing: 50)),
        RoutePreviewLayout(safeSize: CGSize(width: 832, height: 419), insets: EdgeInsets(top: 0, leading: 62, bottom: 21, trailing: 62))
    ]

    @Test("Turned sideways the card stands beside the routes", arguments: RoutePreviewLayoutTests.landscape)
    func sideCard(layout: RoutePreviewLayout) {
        #expect(layout.isSideCard)
        let padding = layout.mapPadding(cardHeight: layout.maxCardHeight)
        #expect(layout.size.width - padding.left - padding.right >= 270)
        #expect(layout.size.height - padding.top - padding.bottom >= 270)
        #expect(padding.right > layout.cardWidth + layout.insets.trailing)
        #expect(layout.maxCardHeight + layout.cardMargins.top + layout.cardMargins.bottom <= layout.size.height)
    }

    @Test("Upright, even the tallest card leaves the routes room above it", arguments: RoutePreviewLayoutTests.portrait)
    func bottomCard(layout: RoutePreviewLayout) {
        #expect(!layout.isSideCard)
        #expect(layout.cardWidth == layout.size.width)
        let padding = layout.mapPadding(cardHeight: 2_000)
        #expect(padding.bottom >= layout.maxCardHeight)
        #expect(layout.size.height - padding.top - padding.bottom >= 180)
        #expect(layout.mapPadding(cardHeight: 300).bottom == 324)
    }

    // MARK: - Lines

    private static func line(_ legs: [(bearing: Double, meters: Double)]) -> MKPolyline {
        let points = TestGeometry.path(legs: legs, spacing: 100)
        return MKPolyline(coordinates: points, count: points.count)
    }

    /// Both start north for 1 km; the first goes on and ends to the west, the second swings 1 km east and back.
    private static let lines = [
        line([(bearing: 0, meters: 5_000), (bearing: 270, meters: 500)]),
        line([(bearing: 0, meters: 1_000), (bearing: 90, meters: 1_000), (bearing: 0, meters: 3_000), (bearing: 270, meters: 1_000)])
    ]

    private static func point(north: Double, east: Double) -> MKMapPoint {
        let up = RouteGeometry.offsetCoordinate(TestGeometry.origin, distanceMeters: north, bearingDegrees: 0)
        return MKMapPoint(RouteGeometry.offsetCoordinate(up, distanceMeters: east, bearingDegrees: 90))
    }

    private static let reach = 150 * MKMapPointsPerMeterAtLatitude(TestGeometry.origin.latitude)

    @Test("Every route fits on the map, whichever is selected")
    func boundsHoldEveryRoute() {
        let bounds = RoutePreviewLines.bounds(of: Self.lines)
        for line in Self.lines {
            let rect = line.boundingMapRect
            #expect(bounds.minX <= rect.minX && bounds.minY <= rect.minY)
            #expect(bounds.maxX >= rect.maxX - 1 && bounds.maxY >= rect.maxY - 1)
        }
    }

    @Test("Tapping a route on the map picks it")
    func tapPicksRoute() {
        let onSecond = Self.point(north: 2_500, east: 1_050)
        #expect(RoutePreviewLines.index(at: onSecond, in: Self.lines, selected: 0, reach: Self.reach) == 1)
        let onFirst = Self.point(north: 2_500, east: 50)
        #expect(RoutePreviewLines.index(at: onFirst, in: Self.lines, selected: 1, reach: Self.reach) == 0)
    }

    @Test("A tap on a shared road keeps the selected route, and one far from every route picks none", arguments: [0, 1])
    func sharedRoadAndMiss(selected: Int) {
        let shared = Self.point(north: 500, east: 20)
        #expect(RoutePreviewLines.index(at: shared, in: Self.lines, selected: selected, reach: Self.reach) == selected)
        let nowhere = Self.point(north: 2_500, east: 500)
        #expect(RoutePreviewLines.index(at: nowhere, in: Self.lines, selected: selected, reach: Self.reach) == nil)
    }
}
