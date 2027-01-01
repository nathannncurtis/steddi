import Testing
import MapKit
import SwiftUI
@testable import Steddi

@MainActor
@Suite("Room for Apple's map label")
struct MapCoverTests {

    private static let overhang = UIEdgeInsets(top: 59, left: 0, bottom: 0, right: 0)
    private static let upright = CGSize(width: 393, height: 911)

    @Test("On the home screen the label sits 10 points above the panel, or beside it with the phone sideways")
    func home() {
        let above = MapCover(bottom: 345).margins(mapSize: Self.upright, overhang: Self.overhang, isDriving: false)
        #expect(above.bottom == 355)
        #expect(above.left == 8)
        let beside = MapCover(leading: 324).margins(
            mapSize: CGSize(width: 970, height: 393), overhang: UIEdgeInsets(top: 0, left: 59, bottom: 0, right: 59),
            isDriving: false
        )
        #expect(beside.left == 59 + 334)
        #expect(beside.bottom == 8)
    }

    @Test("During a drive the label clears the bar and its cards, and the map's middle never moves", arguments: [CGFloat(102), 180, 290])
    func driving(bar: CGFloat) {
        let margins = MapCover(bottom: bar).margins(mapSize: Self.upright, overhang: Self.overhang, isDriving: true)
        #expect(margins.bottom == bar + 10)
        #expect(margins.top == margins.bottom)
        #expect(margins.left == margins.right)
    }

    @Test("Equal margins never use up a small map")
    func smallMap() {
        let margins = MapCover(leading: 400, bottom: 400)
            .margins(mapSize: CGSize(width: 667, height: 375), overhang: .zero, isDriving: true)
        #expect(667 - margins.left - margins.right >= MapCover.labelWidth)
        #expect(375 - margins.top - margins.bottom >= MapCover.labelWidth)
    }

    @Test("Sideways the label goes beside the left column, and above the round buttons where it does not fit there")
    func sideways() {
        let wide = NavScreen(width: 874, height: 402, insets: EdgeInsets(top: 0, leading: 62, bottom: 21, trailing: 62))
        #expect(MapCover.besideDrive(on: wide, controlsTop: 250) == MapCover(leading: CGFloat(62 + wide.bannerWidth)))
        let small = NavScreen(width: 667, height: 375, insets: EdgeInsets())
        #expect(MapCover.besideDrive(on: small, controlsTop: 230) == MapCover(leading: 16, bottom: 145))
    }

    @Test("The phone's map takes the margins on Home and in a drive")
    func containerMargins() throws {
        let container = SteddiMapContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        container.view.layoutIfNeeded()
        let map = try #require(container.view.subviews.compactMap { $0 as? MKMapView }.first)
        container.setCover(MapCover(bottom: 300), isDriving: false)
        #expect(map.layoutMargins.bottom == 310)
        container.setCover(MapCover(bottom: 100), isDriving: true)
        #expect(map.layoutMargins.bottom == 110)
        #expect(map.layoutMargins.top == 110)
    }

    private func carPoint(margins: UIEdgeInsets, is3D: Bool) -> CGPoint {
        let map = MKMapView(frame: CGRect(x: 0, y: 0, width: 393, height: 911))
        map.insetsLayoutMarginsFromSafeArea = false
        map.layoutMargins = margins
        var rig = NavCameraRig()
        rig.set3D(is3D)
        let frame = NavDisplayFrame(
            coordinate: TestGrid.at(0, 0), headingDegrees: 0, speedMPS: 20, distanceAlongRoute: 0
        )
        let state = rig.camera(for: frame, distanceToTurn: nil, at: 0)
        map.setCamera(MKMapCamera(
            lookingAtCenter: state.center, fromDistance: state.distance,
            pitch: CGFloat(state.pitch), heading: state.heading
        ), animated: false)
        return map.convert(TestGrid.at(0, 0), toPointTo: map)
    }

    @Test("The car keeps its place on the screen when a card comes up", arguments: [true, false])
    func carStays(is3D: Bool) {
        let plain = carPoint(margins: UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8), is3D: is3D)
        let shifted = carPoint(margins: UIEdgeInsets(top: 8, left: 8, bottom: 208, right: 8), is3D: is3D)
        print("MAPPROBE car 3D \(is3D) plain \(plain) bottom-only \(shifted)")
        for bar in [CGFloat(112), 290] {
            let margins = MapCover(bottom: bar).margins(mapSize: Self.upright, overhang: Self.overhang, isDriving: true)
            let point = carPoint(margins: margins, is3D: is3D)
            print("MAPPROBE car 3D \(is3D) bar \(bar) \(point)")
            #expect(abs(point.y - plain.y) < 6)
            #expect(abs(point.x - plain.x) < 6)
        }
    }

    @Test("The routes fill the map above the card and stay clear of it", arguments: [CGFloat(250), 420])
    func previewFit(cardHeight: CGFloat) throws {
        let layout = RoutePreviewLayout(
            safeSize: CGSize(width: 393, height: 759), insets: EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0)
        )
        let points = TestGeometry.path(legs: [(bearing: 0, meters: 6_000), (bearing: 90, meters: 1_000)], spacing: 100)
        let line = MKPolyline(coordinates: points, count: points.count)
        let map = MKMapView(frame: CGRect(origin: .zero, size: layout.size))
        map.insetsLayoutMarginsFromSafeArea = false
        map.layoutMargins = layout.mapMargins(cardHeight: cardHeight)
        let coordinator = NavigationPreviewMap.Coordinator()
        coordinator.map = map
        coordinator.padding = layout.mapPadding(cardHeight: cardHeight)
        coordinator.show([line], selected: 0)
        coordinator.fit(animated: false)
        let ys = points.map { map.convert($0, toPointTo: map).y }
        let top = try #require(ys.min()), bottom = try #require(ys.max())
        print("MAPPROBE fit card \(cardHeight) top \(top) bottom \(bottom) of \(layout.size.height)")
        #expect(top > layout.insets.top)
        #expect(bottom < layout.size.height - cardHeight)
        #expect(bottom - top > (layout.size.height - cardHeight) * 0.5)
    }
}
