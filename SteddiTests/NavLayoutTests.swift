import Testing
import SwiftUI
import UIKit
@testable import Steddi

@Suite("Driving screen layout")
struct NavLayoutTests {

    static let phones: [NavScreen] = [
        NavScreen(width: 375, height: 667, insets: EdgeInsets(top: 20, leading: 0, bottom: 0, trailing: 0)),
        NavScreen(width: 393, height: 852, insets: EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0)),
        NavScreen(width: 440, height: 956, insets: EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0)),
        NavScreen(width: 667, height: 375),
        NavScreen(width: 852, height: 393, insets: EdgeInsets(top: 0, leading: 59, bottom: 21, trailing: 59)),
        NavScreen(width: 956, height: 440, insets: EdgeInsets(top: 0, leading: 62, bottom: 21, trailing: 62))
    ]

    /// Default, passenger and accessibility modes, each at the default, XXXL and largest system text.
    static let screens: [NavScreen] = phones.flatMap { (phone: NavScreen) -> [NavScreen] in
        [(1.0, 1.0), (1.2, 1.2), (1.4, 1.5)].flatMap { (mode: (Double, Double)) -> [NavScreen] in
            [1.0, 1.35, 2.35].map { (type: Double) -> NavScreen in
                var screen = phone
                screen.textScale = mode.0
                screen.iconScale = mode.1
                screen.typeScale = type
                return screen
            }
        }
    }

    private static let camera = NavAheadCard(
        title: "Red light camera ahead", distance: "500 ft", isCompact: true, canDismiss: false, spoken: ""
    )

    private static func full(_ screen: NavScreen) -> NavContent {
        NavContent(
            titleLines: screen.titleLines, hasToward: true, hasNext: true, hasTrip: true,
            hasStreet: true, hasBadge: true, hasNowPlaying: true, hasWeather: true
        )
    }

    @Test("Nothing runs off any phone, whatever is on screen", arguments: NavLayoutTests.screens)
    func fits(screen: NavScreen) {
        var content = Self.full(screen)
        #expect(NavLayout.plan(content, on: screen).used <= screen.height)
        content.ahead = Self.camera
        content.hasReroute = true
        #expect(NavLayout.plan(content, on: screen).used <= screen.height)
    }

    @Test("A road condition fits and gives way like a camera at every text size", arguments: NavLayoutTests.screens)
    func conditionFits(screen: NavScreen) {
        let condition = RoadConditionSnapshot(kind: .other, coordinate: TestGeometry.origin)
        for hasReroute in [false, true] {
            var content = Self.full(screen)
            content.hasReroute = hasReroute
            let card = NavDisplay.aheadCard(.condition(condition, meters: 290), hasRerouteCard: hasReroute, unit: .miles)
            content.ahead = card
            let plan = NavLayout.plan(content, on: screen)
            #expect(plan.used <= screen.height)
            let camera = NavAheadCard(
                title: card.title, distance: card.distance, isCompact: card.isCompact, canDismiss: false, spoken: ""
            )
            content.ahead = camera
            #expect(NavLayout.plan(content, on: screen) == plan)
        }
    }

    @Test("The weather gives way when the round buttons need its corner", arguments: NavLayoutTests.screens)
    func weatherCorner(screen: NavScreen) {
        let room = NavLayout.weatherHeight(on: screen)
        #expect(!NavLayout.fitsWeather(.row, height: 1_000, taken: 0, on: screen))
        #expect(NavLayout.fitsWeather(.column, height: room, taken: 0, on: screen))
        #expect(!NavLayout.fitsWeather(.column, height: room, taken: 56, on: screen))
    }

    @Test("The trip arrival card never covers the banner and stays on the screen", arguments: NavLayoutTests.screens)
    func arrivalCardClearsBanner(screen: NavScreen) {
        var content = NavContent(titleLines: screen.titleLines, hasTrip: true, hasBadge: true, hasNowPlaying: true)
        for hasRows in [true, false] {
            content.hasBadge = hasRows
            content.hasNowPlaying = hasRows
            let spot = TripArrivalCardSpot.overDrive(content, on: screen)
            let lines = NavLayout.plan(content, on: screen).titleLines
            let bannerBottom = screen.top + NavLayout.bannerHeight(content, titleLines: lines, on: screen)
            let bannerRight = screen.leading + screen.bannerWidth
            #expect(screen.isLandscape ? spot.leading > bannerRight : spot.top > bannerBottom)
            #expect(spot.leading + spot.width <= screen.width)
            #expect(spot.top + 60 <= screen.height)
        }
        let home = TripArrivalCardSpot.overHome(on: screen)
        #expect(home.leading + home.width <= screen.width)
    }

    @Test("Beside a wide banner the short card takes a second line instead of cutting text off")
    func shortCardWraps() {
        var small = Self.phones[3]
        #expect(NavLayout.aheadLines(Self.camera, on: small) == 1)
        small.typeScale = 2.35
        #expect(NavLayout.aheadLines(Self.camera, on: small) == 2)
        var tall = Self.phones[1]
        tall.typeScale = 2.35
        #expect(NavLayout.aheadLines(Self.camera, on: tall) == 1)
    }

    @Test("The turn after next is on screen at every text size when no card is up", arguments: NavLayoutTests.screens)
    func nextTurnStays(screen: NavScreen) {
        var content = NavContent()
        content.titleLines = screen.titleLines
        content.hasNext = true
        let plan = NavLayout.plan(content, on: screen)
        #expect(plan.showsNext || plan.showsNextAside)
    }

    @Test("Sideways the turn after next stays on its side until that turn is done")
    func nextKeepsItsSide() {
        var content = NavContent(hasNext: true)
        let screen = Self.phones[4]
        #expect(NavLayout.plan(content, on: screen).showsNext)
        content.nextStaysAside = true
        let plan = NavLayout.plan(content, on: screen)
        #expect(plan.showsNextAside && !plan.showsNext)
        #expect(NavLayout.plan(content, on: Self.phones[1]).showsNext)
    }

    @Test("At the default size everything shows on a large phone, and on a tall one all but the trip's rows")
    func everythingShows() {
        let large = NavLayout.plan(Self.full(Self.phones[2]), on: Self.phones[2])
        #expect(large.showsNext && large.showsToward && large.showsTrip && large.showsStreet)
        #expect(large.showsBadge && large.showsNowPlaying)

        var commute = Self.full(Self.phones[1])
        commute.titleLines = 2
        commute.hasTrip = false
        let tall = NavLayout.plan(commute, on: Self.phones[1])
        #expect(tall.showsNext && tall.showsToward && tall.showsStreet && tall.showsBadge && tall.showsNowPlaying)
    }

    @Test("Sideways the song shows too, and only where nothing else needs the room", arguments: NavLayoutTests.screens)
    func songSideways(screen: NavScreen) {
        guard screen.isLandscape else { return }
        #expect(NavLayout.plan(NavContent(hasNowPlaying: true), on: screen).showsNowPlaying)
        var content = Self.full(screen)
        for reroute in [false, true] {
            content.hasReroute = reroute
            content.hasNowPlaying = true
            var with = NavLayout.plan(content, on: screen)
            content.hasNowPlaying = false
            let without = NavLayout.plan(content, on: screen)
            with.showsNowPlaying = false
            with.used = without.used
            #expect(with == without)
        }
    }

    @Test("On a small phone a card takes the music bar's place, not the next turn's")
    func smallPhoneYields() {
        let screen = Self.phones[0]
        var content = Self.full(screen)
        content.hasTrip = false
        content.hasToward = false
        content.titleLines = 2
        content.hasReroute = true
        let plan = NavLayout.plan(content, on: screen)
        #expect(plan.showsNext)
        #expect(!plan.showsNowPlaying)
        content.hasReroute = false
        #expect(NavLayout.plan(content, on: screen).showsStreet)
    }

    @Test("While a faster route is offered the music bar and the route label make room, also on a large phone")
    func offerMakesRoom() {
        var content = NavContent(hasStreet: true, hasBadge: true, hasNowPlaying: true)
        let screen = Self.phones[2]
        #expect(NavLayout.plan(content, on: screen).showsNowPlaying)
        content.hasReroute = true
        let plan = NavLayout.plan(content, on: screen)
        #expect(!plan.showsNowPlaying && !plan.showsBadge && plan.showsStreet)
    }

    @Test("Beside the car's screen no card pushes the next turn off the phone", arguments: NavLayoutTests.screens)
    func companionFits(screen: NavScreen) {
        guard !screen.isLandscape else { return }
        let room = screen.height - Double(screen.insets.top) - Double(screen.insets.bottom)
        for hasNotice in [false, true] {
            for hasReroute in [false, true] {
                let content = NavContent(
                    hasToward: true, hasNotice: hasNotice, hasTrip: true, ahead: Self.camera, hasReroute: hasReroute
                )
                let plan = NavLayout.companion(content, on: screen)
                #expect(plan.used <= room)
                #expect(plan.showsCamera || hasReroute)
            }
        }
    }

    @Test("Beside the car's screen the leg of a trip shows, and is the first line to make room")
    func companionTrip() {
        var content = NavContent(hasToward: true, hasTrip: true)
        #expect(NavLayout.companion(content, on: Self.phones[2]).showsTrip)
        content.ahead = Self.camera
        content.hasReroute = true
        var small = Self.phones[0]
        small.typeScale = 1.35
        #expect(!NavLayout.companion(content, on: small).showsTrip)
    }

    @Test("The map makes room for the faster route card only while it is up, and for the camera card with it")
    func rerouteCover() {
        let screen = Self.phones[2]
        func cover(_ content: NavContent) -> Double {
            NavLayout.rerouteCover(content, NavLayout.plan(content, on: screen), on: screen)
        }
        let offer = cover(NavContent(hasReroute: true))
        #expect(cover(NavContent(ahead: Self.camera)) == 0)
        #expect(offer > 150)
        #expect(cover(NavContent(ahead: Self.camera, hasReroute: true)) > offer)
    }

    @Test("On a small phone with large text beside the car the camera card gives way to the faster route")
    func companionCameraGivesWay() {
        var content = NavContent(hasToward: true, ahead: Self.camera, hasReroute: true)
        var small = Self.phones[0]
        small.typeScale = 1.35
        #expect(!NavLayout.companion(content, on: small).showsCamera)
        #expect(NavLayout.companion(content, on: Self.phones[2]).showsCamera)
        content.hasReroute = false
        #expect(NavLayout.companion(content, on: small).showsCamera)
    }

    @Test("Sideways the cards start to the right of the car")
    func cardsClearTheCar() {
        for screen in [Self.phones[4], Self.phones[5]] {
            #expect(screen.width - screen.trailing - NavLayout.sideColumnWidth > screen.width / 2)
        }
    }

    @Test("The round buttons fold up as room runs out", arguments: [
        (300.0, NavControlsShape.column), (288, .column), (287, .grid), (108, .grid), (107, .row), (48, .row)
    ])
    func controls(height: Double, shape: NavControlsShape) {
        #expect(NavLayout.controls(height: height, button: 48) == shape)
    }

    @Test("The round buttons keep their shape whatever comes and goes", arguments: NavLayoutTests.screens)
    func buttonsStay(screen: NavScreen) {
        let resting = NavLayout.plan(NavContent(), on: screen).buttons
        var content = Self.full(screen)
        content.ahead = Self.camera
        content.hasReroute = true
        content.isFreeLook = true
        #expect(NavLayout.plan(content, on: screen).buttons == resting)
    }

    @Test("On a normal phone the cards stand beside one column of buttons, about 300 points wide")
    func cardsBesideButtons() {
        let screen = Self.phones[1]
        #expect(NavLayout.buttons(on: screen) == .column)
        #expect(NavLayout.cardWidth(beside: .column, on: screen) == 301)
        #expect(NavLayout.buttons(on: Self.phones[0]) == .grid)
        #expect(NavLayout.cardWidth(beside: .grid, on: Self.phones[0]) == 343)
    }

    @Test("Every control is at least 44 points and all five fit across the banner", arguments: NavLayoutTests.screens)
    func controlSizes(screen: NavScreen) {
        #expect(screen.buttonSize >= 44)
        #expect(screen.rowButtonSize >= 44)
        #expect(5 * screen.rowButtonSize + 4 * NavLayout.controlGap <= screen.bannerWidth + 0.001)
        #expect(3 * screen.buttonSize + 2 * NavLayout.controlGap <= screen.bannerWidth)
        #expect(NavLayout.rerouteButtonHeight(on: screen) >= 52)
    }

    @Test("The smallest system text leaves the five controls full size", arguments: NavLayoutTests.phones)
    func smallTextControls(phone: NavScreen) {
        var screen = phone
        screen.typeScale = 0.82
        #expect(screen.rowButtonSize == screen.buttonSize)
        #expect(5 * screen.buttonSize + 4 * NavLayout.controlGap <= screen.bannerWidth)
    }

    @Test("Beside CarPlay, speed, Emergency and End fit on one line", arguments: NavLayoutTests.screens)
    func companionBar(screen: NavScreen) {
        #expect(screen.companionButtonSize >= 44)
        let width = screen.isLandscape ? (screen.width - screen.leading - screen.trailing - 32 - 12) / 2 : screen.width - 32
        let end = screen.points(.button) * 2.6 + 2 * 28
        #expect(min(screen.speedometer, 64) + 8 + screen.companionButtonSize + end <= width)
    }

    @Test("Text grows with the setting and stops at its cap", arguments: NavText.allCases)
    func textSizes(text: NavText) {
        var screen = Self.phones[1]
        #expect(screen.points(text) == text.base)
        screen.typeScale = 2.35
        screen.textScale = 1.4
        #expect(screen.points(text) == text.cap)
        #expect(abs(Double(screen.base(text)) * screen.typeScale - text.cap) < 0.01)
    }

    @Test("The longest street names keep the road at every size", arguments: NavLayoutTests.screens)
    func longStreetNames(screen: NavScreen) {
        let road = "Old Copper Canyon Memorial Parkway"
        let title = NavDisplay.fitted(
            "Turn slightly right onto \(road)", road: road, perLine: screen.titleCharacters, maxLines: screen.titleLines
        )
        #expect(title.contains("Old Copper Canyon Memorial"))
        #expect(NavDisplay.lineCount(title, perLine: screen.titleCharacters) <= 3)
    }

    // MARK: - Hosted sizes

    @MainActor
    private func size<V: View>(_ view: V) -> CGSize {
        let host = UIHostingController(rootView: view)
        host.view.layoutIfNeeded()
        return host.sizeThatFits(in: CGSize(width: 400, height: 900))
    }

    @Test("A driver without usable GPS reads why at the full size of the banner's small text", arguments: NavLayoutTests.screens)
    @MainActor
    func gpsNoticeFits(screen: NavScreen) {
        for gps in [NavGPS.off, .imprecise, .lost, .weak] {
            let banner = NavDisplay.banner(NavReadout(), gps: gps)
            let label = Label(banner.notice ?? "", systemImage: banner.noticeSymbol)
                .font(.system(size: CGFloat(screen.points(.detail)), weight: .semibold))
                .fixedSize()
            #expect(Double(size(label).width) <= screen.bannerWidth - 2 * screen.bannerPadding)
        }
    }

    @Test("Hours and minutes fit a stat tile, also on a 320 point wide screen", arguments: [320.0, 375, 440])
    @MainActor
    func statTileFits(width: Double) {
        let tile = (width - 2 * 16 - 12) / 2 - 2 * Double(StatCard.padding)
        let drives: [Double] = [95, 1_439, 7_815]
        for minutes in drives {
            let text = Text(AnalyticsFormat.duration(seconds: minutes * 60))
                .font(.system(size: StatCard.valueSize * StatCard.smallestScale, weight: .bold, design: .monospaced))
                .fixedSize()
            #expect(Double(size(text).width) <= tile)
        }
    }

    @Test("Not there is a full-size target")
    @MainActor
    func cameraCardSize() {
        let card = NavAheadCard(title: "Speed camera ahead", distance: "500 ft", isCompact: false, canDismiss: true, spoken: "")
        let alert = SpeedCameraAlert(
            alertID: "osm-1", kind: .speedCamera, coordinate: TestGeometry.origin, distanceMeters: 150
        )
        let view = NavAheadCardView(
            card: card, ahead: .camera(alert), screen: Self.phones[0], highContrast: false, onNotThere: {}
        )
        #expect(size(view.frame(width: 283)).height >= 60 + NavLayout.notThereHeight)
    }
}
