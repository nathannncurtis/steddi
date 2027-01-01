import SwiftUI
import UIKit

/// Text on the driving screen grows with the system and in-app settings up to a cap that still fits the screen.
enum NavText: CaseIterable {
    case distance, title, detail, street, eta, arrival, trip, card, savings, button

    var base: Double {
        switch self {
        case .distance: return 34
        case .title: return 20
        case .detail: return 15
        case .street: return 14
        case .eta: return 32
        case .arrival: return 24
        case .trip: return 15
        case .card: return 16
        case .savings: return 22
        case .button: return 17
        }
    }

    var cap: Double {
        switch self {
        case .distance: return 52
        case .title: return 30
        case .detail, .street, .trip, .card: return 22
        case .eta: return 44
        case .arrival: return 32
        case .savings: return 30
        case .button: return 24
        }
    }
}

struct NavScreen: Equatable {
    var width: Double
    var height: Double
    var insets = EdgeInsets()
    var textScale: Double = 1
    var iconScale: Double = 1
    /// How much the system text size setting enlarges text.
    var typeScale: Double = 1

    var isLandscape: Bool { width > height }

    /// Points as drawn.
    func points(_ text: NavText) -> Double { min(text.base * textScale * typeScale, text.cap) }

    /// The size to hand to `SteddiTheme`, which applies the system setting itself.
    func base(_ text: NavText) -> CGFloat { CGFloat(points(text) / typeScale) }

    func line(_ text: NavText) -> Double { points(text) * 1.2 }

    var top: Double { isLandscape ? 8 : max(Double(insets.top), 16) + 2 }
    var bottom: Double { isLandscape ? 8 : max(14, Double(insets.bottom) - 8) }
    var leading: Double { max(Double(insets.leading), 16) }
    var trailing: Double { max(Double(insets.trailing), 16) }

    var bannerPadding: Double { isLandscape ? 12 : 16 }
    var bannerWidth: Double {
        guard isLandscape else { return width - 32 }
        return min(300 * min(max(textScale * typeScale, 1), 1.4), (width - leading - trailing) * 0.6)
    }
    var bannerIcon: Double { isLandscape ? min(50 * iconScale, 60) : min(72 * iconScale, 84) }
    var titleLines: Int { isLandscape ? 2 : 3 }
    var buttonSize: Double { min((isLandscape ? 50 : 48) * iconScale, 66) }
    /// Five in one row, smaller only where the full size would run off a narrow phone.
    var rowButtonSize: Double { min(buttonSize, (bannerWidth - 4 * NavLayout.controlGap) / 5) }
    var companionButtonSize: Double { min(buttonSize, speedometer) }
    var speedometer: Double { min((isLandscape ? 48 : 64) * iconScale, isLandscape ? 60 : 84) }

    private var titleCharacter: Double { points(.title) * 0.55 }

    /// With large text the words move under the arrow and use the full width.
    var isStacked: Bool { !isLandscape && besideCharacters < 15 }

    private var besideCharacters: Int {
        Int((bannerWidth - 2 * bannerPadding - bannerIcon - 14) / titleCharacter)
    }

    var titleCharacters: Int {
        isStacked ? Int((bannerWidth - 2 * bannerPadding) / titleCharacter) : max(1, besideCharacters)
    }

    @MainActor
    static func live(size: CGSize) -> NavScreen {
        let category = min(UITraitCollection.current.preferredContentSizeCategory, .accessibilityExtraLarge)
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication }?
            .keyWindow
        let safe = window?.safeAreaInsets ?? .zero
        return NavScreen(
            width: Double(size.width), height: Double(size.height),
            insets: EdgeInsets(top: safe.top, leading: safe.left, bottom: safe.bottom, trailing: safe.right),
            textScale: DisplayModeService.shared.textScale,
            iconScale: DisplayModeService.shared.iconScale,
            typeScale: Double(UIFontMetrics.default.scaledValue(for: 100, compatibleWith: traits)) / 100
        )
    }
}

struct NavContent: Equatable {
    var titleLines = 1
    var hasToward = false
    var hasNotice = false
    var hasNext = false
    /// Landscape only: the line already moved beside the sign for this turn, and stays there until the turn is done.
    var nextStaysAside = false
    var hasTrip = false
    var hasStreet = false
    var hasBadge = false
    var hasNowPlaying = false
    var hasWeather = false
    var ahead: NavAheadCard?
    var hasReroute = false
    var isFreeLook = false
}

/// What is on screen right now. When a card needs the room, the least urgent pieces step aside until it is gone.
struct NavPlan: Equatable {
    var titleLines = 1
    var showsNext = false
    /// Landscape only: the turn after this one sits beside the banner when there is no room below it.
    var showsNextAside = false
    var showsToward = false
    var showsTrip = false
    var showsStreet = false
    var showsBadge = false
    var showsNowPlaying = false
    /// Landscape only: in portrait it sits beside the round buttons, see `fitsWeather`.
    var showsWeather = false
    /// How the round buttons stand. Portrait only: sideways they are always a row.
    var buttons = NavControlsShape.row
    var rerouteNameLines = 2
    /// Height of the fullest column, the controls at their smallest.
    var used: Double = 0
}

enum NavControlsShape: Equatable {
    case column, grid, row
}

/// The phone beside the car's screen: what stays when a card needs room.
struct CompanionPlan: Equatable {
    var titleLines = 3
    var showsToward = true
    /// The line with the leg of the trip, the first to step aside.
    var showsTrip = false
    var showsCamera = true
    var offerNameLines = 2
    var used = 0.0
}

enum NavLayout {
    static let gap = 6.0
    /// Sideways the cards start to the right of the car.
    static let sideColumnWidth = 320.0
    static let controlGap = 12.0
    static let pillHeight = 48.0
    static let notThereHeight = 44.0
    private static let nowPlayingHeight = 60.0

    static func plan(_ content: NavContent, on screen: NavScreen) -> NavPlan {
        var plan = NavPlan()
        plan.titleLines = max(1, content.titleLines)
        plan.buttons = screen.isLandscape ? .row : buttons(on: screen)
        let pill = content.isFreeLook ? pillHeight + 8 : 0
        let edges = screen.top + screen.bottom
        let sideways = screen.buttonSize + controlGap + barHeight(on: screen) + gap
        if screen.isLandscape, edges + cardsHeight(content, on: screen) + pill > screen.height { plan.rerouteNameLines = 1 }

        var column = Column(used: 0, limit: screen.height)
        while true {
            let cards = cardsHeight(content, nameLines: plan.rerouteNameLines, on: screen)
            let bottom = screen.isLandscape ? sideways : controlGap + barHeight(on: screen)
                + trayHeight(plan.buttons, cards: cards + pill, on: screen)
            column.used = edges + bannerHeight(content, titleLines: plan.titleLines, on: screen) + bottom
            if column.used <= screen.height { break }
            if !screen.isLandscape, content.hasReroute, plan.rerouteNameLines > 1 {
                plan.rerouteNameLines = 1
            } else if plan.titleLines > 1 {
                plan.titleLines -= 1
            } else {
                break
            }
        }

        let asideFits = edges + cardsHeight(content, nameLines: plan.rerouteNameLines, on: screen) + pill
            + nextHeight(on: screen) <= screen.height
        let staysAside = screen.isLandscape && content.nextStaysAside && asideFits
        plan.showsNext = content.hasNext && !staysAside && column.take(nextHeight(on: screen))
        plan.showsToward = content.hasToward && column.take(towardHeight(on: screen))
        guard screen.isLandscape else {
            plan.showsTrip = content.hasTrip && column.take(tripHeight(on: screen))
            plan.showsStreet = content.hasStreet && column.take(streetHeight(on: screen))
            // The card needs the room between the sign and the car.
            plan.showsBadge = content.hasBadge && !content.hasReroute && column.take(badgeHeight(on: screen))
            plan.showsNowPlaying = content.hasNowPlaying && !content.hasReroute && column.take(nowPlayingHeight)
            plan.used = column.used
            return plan
        }

        let cards = cardsHeight(content, nameLines: plan.rerouteNameLines, on: screen)
        var aside = Column(used: edges + cards + pill, limit: screen.height)
        plan.showsNextAside = content.hasNext && !plan.showsNext && aside.take(nextHeight(on: screen))
        plan.showsTrip = content.hasTrip && aside.take(tripHeight(on: screen))
        plan.showsStreet = content.hasStreet && aside.take(streetHeight(on: screen))
        plan.showsBadge = content.hasBadge && !content.hasReroute && aside.take(badgeHeight(on: screen))
        plan.showsWeather = content.hasWeather && aside.take(weatherHeight(on: screen) + 8)
        plan.showsNowPlaying = content.hasNowPlaying && !content.hasReroute && aside.take(nowPlayingAsideHeight)
        plan.used = max(column.used, aside.used)
        return plan
    }

    private struct Column {
        var used: Double
        let limit: Double

        mutating func take(_ height: Double) -> Bool {
            guard used + height <= limit else { return false }
            used += height
            return true
        }
    }

    /// The five round buttons take a column when there is room and fold up when there is not.
    static func controls(height: Double, button: Double) -> NavControlsShape {
        if height >= 5 * button + 4 * controlGap { return .column }
        return height >= 2 * button + controlGap ? .grid : .row
    }

    /// The shape the round buttons keep for the whole drive, whatever comes and goes around them. It
    /// leaves room for a two-line banner with the rows most drives have, and for every card at once.
    static func buttons(on screen: NavScreen) -> NavControlsShape {
        let around = screen.top + screen.bottom + controlGap + barHeight(on: screen)
        let usual = around + bannerHeight(NavContent(), titleLines: 2, on: screen)
            + nextHeight(on: screen) + streetHeight(on: screen) + nowPlayingHeight
        let tightest = around + bannerHeight(NavContent(), titleLines: 1, on: screen)
        let cards = 2 * screen.line(.card) + 20 + 8 + rerouteHeight(nameLines: 1, on: screen)
        let shape = controls(height: screen.height - usual, button: screen.buttonSize)
        let shapes: [NavControlsShape] = shape == .column ? [.column, .grid] : shape == .grid ? [.grid] : []
        return shapes.first { tightest + trayHeight($0, cards: cards, on: screen) <= screen.height } ?? .row
    }

    static func buttonsHeight(_ shape: NavControlsShape, on screen: NavScreen) -> Double {
        switch shape {
        case .column: return 5 * screen.buttonSize + 4 * controlGap
        case .grid: return 2 * screen.buttonSize + controlGap
        case .row: return screen.rowButtonSize
        }
    }

    /// The round buttons with the cards: beside a column, above anything wider.
    private static func trayHeight(_ shape: NavControlsShape, cards: Double, on screen: NavScreen) -> Double {
        let buttons = buttonsHeight(shape, on: screen)
        return shape == .column ? max(buttons, cards) : buttons + cards
    }

    /// From the bottom bar up to the top of the cards, while the faster route card is one of them. Upright only.
    static func rerouteCover(_ content: NavContent, _ plan: NavPlan, on screen: NavScreen) -> Double {
        guard content.hasReroute else { return 0 }
        let buttons = plan.buttons == .column ? 0 : buttonsHeight(plan.buttons, on: screen) + 8
        return controlGap / 2 + buttons + cardsHeight(content, nameLines: plan.rerouteNameLines, on: screen)
    }

    static func cardWidth(beside shape: NavControlsShape, on screen: NavScreen) -> Double {
        shape == .column ? screen.bannerWidth - screen.buttonSize - controlGap : screen.bannerWidth
    }

    /// In portrait the weather takes the corner across from the round buttons, above the cards.
    static func fitsWeather(_ shape: NavControlsShape, height: Double, taken: Double, on screen: NavScreen) -> Bool {
        shape != .row && height >= weatherHeight(on: screen) + taken
    }

    /// Upright only; sideways the cards have a column to themselves. The next turn is never covered or pushed off:
    /// the camera card goes first, because the car's screen shows that camera too.
    static func companion(_ content: NavContent, on screen: NavScreen) -> CompanionPlan {
        var plan = CompanionPlan(showsTrip: content.hasTrip)
        guard !screen.isLandscape else { return plan }
        let room = screen.height - Double(screen.insets.top) - Double(screen.insets.bottom)
        let times = 24 + max(30, screen.line(.card) + 2 + 12 * screen.typeScale * 1.2) + 8 + screen.line(.street)
        let bar = 20 + max(min(screen.speedometer, 64) + 8, screen.companionButtonSize, screen.line(.button) + 24)
        func fits() -> Bool {
            var cards = content
            if !plan.showsCamera { cards.ahead = nil }
            let toward = content.hasToward && plan.showsToward ? screen.line(.detail) + 6 : 0
            let trip = plan.showsTrip ? 12 + screen.line(.street) : 0
            plan.used = 16 + bannerHeight(content, titleLines: plan.titleLines, on: screen) + toward + trip
                + 12 + cardsHeight(cards, nameLines: plan.offerNameLines, on: screen) + 12 + times + 12 + bar
            return plan.used <= room
        }
        if fits() { return plan }
        if plan.showsTrip {
            plan.showsTrip = false
            if fits() { return plan }
        }
        if content.hasReroute {
            plan.offerNameLines = 1
            if fits() { return plan }
            plan.showsCamera = false
            if fits() { return plan }
        }
        while plan.titleLines > 1 {
            plan.titleLines -= 1
            if fits() { return plan }
        }
        plan.showsToward = false
        _ = fits()
        return plan
    }

    static func bannerHeight(_ content: NavContent, titleLines: Int, on screen: NavScreen) -> Double {
        let title = Double(titleLines) * screen.line(.title) + 4
        let body = screen.isStacked
            ? max(screen.bannerIcon, screen.line(.distance)) + title
            : max(screen.bannerIcon, screen.line(.distance) + title)
        let notice = content.hasNotice ? screen.line(.detail) + gap : 0
        return 2 * screen.bannerPadding + body + notice
    }

    static func cardsHeight(_ content: NavContent, nameLines: Int = 2, on screen: NavScreen) -> Double {
        var height = 0.0
        if let ahead = content.ahead {
            let lines = Double(aheadLines(ahead, on: screen))
            height += lines * screen.line(.card) + (ahead.isCompact ? 20 : 24) + 8
            if ahead.canDismiss { height += notThereHeight + 8 }
        }
        if content.hasReroute {
            height += rerouteHeight(nameLines: nameLines, on: screen)
        }
        return height
    }

    private static func rerouteHeight(nameLines: Int, on screen: NavScreen) -> Double {
        Double(nameLines) * screen.line(.savings) + screen.line(.card) + rerouteButtonHeight(on: screen) + 52 + 8
    }

    /// Beside the wide banner of large text, a one-line card would cut its own distance off.
    static func aheadLines(_ card: NavAheadCard, on screen: NavScreen) -> Int {
        guard card.isCompact else { return 2 }
        let column = screen.isLandscape
            ? min(sideColumnWidth, screen.width - screen.leading - screen.trailing - screen.bannerWidth - 12)
            : cardWidth(beside: buttons(on: screen), on: screen)
        let room = column - 28 - screen.points(.card) * 1.4 - 12
        let text = Double(card.line.count) * screen.points(.card) * 0.55
        return text * 0.65 <= room ? 1 : 2
    }

    static func rerouteButtonHeight(on screen: NavScreen) -> Double { max(52, screen.line(.button) + 24) }

    /// The low version of the bar.
    static let nowPlayingAsideHeight: Double = 44 + 8

    private static func nextHeight(on screen: NavScreen) -> Double { 2 * screen.line(.detail) + 16 + gap }
    /// The second of two quick turns has to be seen at a glance, in the same row as the small line.
    static func closeTurnIcon(on screen: NavScreen) -> Double {
        max(32, min(32 * screen.iconScale, closeTurnHeight(on: screen)))
    }
    static func closeTurnHeight(on screen: NavScreen) -> Double { max(36, 2 * screen.line(.detail)) }
    private static func towardHeight(on screen: NavScreen) -> Double { screen.line(.detail) + 4 }
    private static func tripHeight(on screen: NavScreen) -> Double { screen.line(.street) + 18 + gap }
    private static func streetHeight(on screen: NavScreen) -> Double { screen.line(.street) + 14 + 8 }
    static func weatherHeight(on screen: NavScreen) -> Double { screen.line(.street) + 14 }
    private static func badgeHeight(on screen: NavScreen) -> Double { screen.line(.street) + 14 + 8 }

    private static func barHeight(on screen: NavScreen) -> Double {
        let trip = screen.line(.eta) + screen.line(.arrival) + screen.line(.trip) + 4
        return (screen.isLandscape ? 20 : 24) + max(screen.speedometer + 8, trip)
    }
}
