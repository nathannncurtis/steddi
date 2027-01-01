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
        #expect(beside.left == 393)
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
        let state = rig.camera(for: frame, at: 0)
        map.setCamera(MKMapCamera(
            lookingAtCenter: state.center, fromDistance: state.distance,
            pitch: CGFloat(state.pitch), heading: state.heading
        ), animated: false)
        return map.convert(TestGrid.at(0, 0), toPointTo: map)
    }

    @Test("The car keeps its place on the screen when a card comes up", arguments: [true, false])
    func carStays(is3D: Bool) {
        let plain = carPoint(margins: UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8), is3D: is3D)
        for bar in [CGFloat(112), 290] {
            let margins = MapCover(bottom: bar).margins(mapSize: Self.upright, overhang: Self.overhang, isDriving: true)
            let point = carPoint(margins: margins, is3D: is3D)
            #expect(abs(point.y - plain.y) < 6)
            #expect(abs(point.x - plain.x) < 6)
        }
    }

    /// A normal phone: the bar's top is 125 points up, and the card adds 190.
    private static let offer = MapCover(bottom: 125, card: 190)

    @Test("The car shows above the faster route card, straight up from where it was", arguments: [true, false])
    func carAboveCard(is3D: Bool) throws {
        let room = try #require(Self.offer.cardRoom(mapHeight: Self.upright.height))
        let plain = carPoint(
            margins: Self.offer.margins(mapSize: Self.upright, overhang: Self.overhang, isDriving: true), is3D: is3D
        )
        let margins = Self.offer.margins(
            mapSize: Self.upright, overhang: Self.overhang, isDriving: true, cardRoom: room
        )
        let raised = carPoint(margins: margins, is3D: is3D)
        let cardTop = Self.upright.height - 125 - 190
        #expect(plain.y > cardTop)
        #expect(raised.y + 22 < cardTop)
        #expect(raised.y > cardTop - 120)
        #expect(abs(raised.x - plain.x) < 6)
        #expect(margins.bottom == CGFloat(125 + 190 + 10))
    }

    @Test("A card that ends below the car leaves the map's middle alone")
    func lowCard() {
        #expect(MapCover(bottom: 60, card: 40).cardRoom(mapHeight: 911) == MapCardRoom(top: 40, bottom: 40))
        #expect(MapCover(bottom: 60).cardRoom(mapHeight: 911) == nil)
    }

    private static let raised = MapCardRoom(top: -30, bottom: 190)

    private func slide(
        _ slide: inout MapCardSlide, to room: MapCardRoom?, isHandled: Bool = false, metersToTurn: Double? = nil,
        animates: Bool = true, at now: TimeInterval
    ) -> MapCardRoom {
        _ = slide.update(
            wanted: room, isHandled: isHandled, metersToTurn: metersToTurn, animates: animates, at: now
        )
        return slide.room
    }

    @Test("The map moves up with the card in 0.8 seconds and back one second after it")
    func slideTimes() {
        var map = MapCardSlide()
        let start = slide(&map, to: Self.raised, at: 0)
        let middle = slide(&map, to: Self.raised, at: 0.4)
        let up = slide(&map, to: Self.raised, at: 0.8)
        #expect(start == MapCardRoom())
        #expect(abs(middle.bottom - 95) < 0.01)
        #expect(up == Self.raised)
        let gone = slide(&map, to: nil, at: 10)
        let waiting = slide(&map, to: nil, at: 10.9)
        _ = slide(&map, to: nil, at: 11)
        let back = slide(&map, to: nil, at: 11.9)
        #expect(gone == Self.raised)
        #expect(waiting == Self.raised)
        #expect(back == MapCardRoom())
    }

    @Test("The map waits with moving back until a turn within 500 feet is done")
    func slideWaitsForTurn() {
        var map = MapCardSlide()
        _ = slide(&map, to: Self.raised, at: 0)
        _ = slide(&map, to: Self.raised, at: 1)
        for second in 2...9 { _ = slide(&map, to: nil, metersToTurn: 100, at: Double(second)) }
        #expect(map.room == Self.raised)
        for now in [10.0, 11, 12] { _ = slide(&map, to: nil, metersToTurn: 900, at: now) }
        #expect(map.room == MapCardRoom())
    }

    @Test("A map moved by hand stays where the driver left it, card or not")
    func slideLeavesHandAlone() {
        var map = MapCardSlide()
        let held = slide(&map, to: Self.raised, isHandled: true, at: 5)
        #expect(held == MapCardRoom())
        for now in [6.0, 7] { _ = slide(&map, to: Self.raised, at: now) }
        let left = slide(&map, to: nil, isHandled: true, at: 20)
        #expect(left == Self.raised)
        for now in [21.0, 22, 23] { _ = slide(&map, to: nil, at: now) }
        #expect(map.room == MapCardRoom())
    }

    @Test("With Reduce Motion the map changes place at once")
    func slideWithoutMotion() {
        var map = MapCardSlide()
        let up = slide(&map, to: Self.raised, animates: false, at: 0)
        #expect(up == Self.raised)
    }

    @Test("The phone's map makes room for the card, and none of it is left when the drive ends")
    func containerCard() throws {
        let container = SteddiMapContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        container.view.layoutIfNeeded()
        let map = try #require(container.view.subviews.compactMap { $0 as? MKMapView }.first)
        container.setCover(Self.offer, isDriving: true)
        #expect(map.layoutMargins.bottom == 135)
        let started = container.slideForCard(isHandled: false, metersToTurn: nil, at: 0)
        _ = container.slideForCard(isHandled: false, metersToTurn: nil, at: 1)
        #expect(started)
        #expect(map.layoutMargins.bottom == 325)
        #expect(map.layoutMargins.top < map.layoutMargins.bottom)
        container.setCover(MapCover(bottom: 300), isDriving: false)
        #expect(map.layoutMargins.bottom == 310)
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
        let clear = layout.mapPadding(cardHeight: cardHeight)
        #expect(abs(top - clear.top) < 1)
        #expect(abs(bottom - (layout.size.height - clear.bottom)) < 1)
        #expect(top > layout.insets.top)
        #expect(bottom < layout.size.height - cardHeight)
        #expect(bottom - top > (layout.size.height - cardHeight) * 0.5)
    }
}
