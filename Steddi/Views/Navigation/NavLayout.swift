import SwiftUI
import UIKit

/// Text on the driving screen grows with the system and in-app settings up to a cap that still fits the screen.
enum NavText: CaseIterable {
    case distance, title, detail, street, eta, trip, card, savings, button

    var base: Double {
        switch self {
        case .distance: return 34
        case .title: return 20
        case .detail: return 15
        case .street: return 14
        case .eta: return 32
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
    /// Height of the fullest column, the controls at their smallest.
    var used: Double = 0
}

enum NavControlsShape: Equatable {
    case column, grid, row
}

enum NavLayout {
    static let gap = 6.0
    static let controlGap = 12.0
    static let pillHeight = 48.0

    static func plan(_ content: NavContent, on screen: NavScreen) -> NavPlan {
        var plan = NavPlan()
        plan.titleLines = max(1, content.titleLines)
        let cards = cardsHeight(content, on: screen)
        let pill = content.isFreeLook ? pillHeight + 8 : 0
        let edges = screen.top + screen.bottom
        let bottom = screen.buttonSize + controlGap + barHeight(on: screen) + (screen.isLandscape ? gap : pill + cards)

        var column = Column(used: 0, limit: screen.height)
        while true {
            column.used = edges + bannerHeight(content, titleLines: plan.titleLines, on: screen) + bottom
            if column.used <= screen.height || plan.titleLines == 1 { break }
            plan.titleLines -= 1
        }

        plan.showsNext = content.hasNext && column.take(nextHeight(on: screen))
        plan.showsToward = content.hasToward && column.take(towardHeight(on: screen))
        guard screen.isLandscape else {
            plan.showsTrip = content.hasTrip && column.take(tripHeight(on: screen))
            plan.showsStreet = content.hasStreet && column.take(streetHeight(on: screen))
            plan.showsBadge = content.hasBadge && column.take(badgeHeight(on: screen))
            plan.showsNowPlaying = content.hasNowPlaying && column.take(60)
            plan.used = column.used
            return plan
        }

        var aside = Column(used: edges + cards + pill, limit: screen.height)
        plan.showsNextAside = content.hasNext && !plan.showsNext && aside.take(nextHeight(on: screen))
        plan.showsTrip = content.hasTrip && aside.take(tripHeight(on: screen))
        plan.showsStreet = content.hasStreet && aside.take(streetHeight(on: screen))
        plan.showsBadge = content.hasBadge && aside.take(badgeHeight(on: screen))
        plan.showsWeather = content.hasWeather && aside.take(weatherHeight(on: screen) + 8)
        plan.showsNowPlaying = content.hasNowPlaying && aside.take(nowPlayingAsideHeight)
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
    static func controls(height: Double, button: Double, isFreeLook: Bool) -> NavControlsShape {
        if height >= 5 * button + 4 * controlGap { return .column }
        let pill = isFreeLook ? pillHeight + 8 : 0
        return height >= 2 * button + controlGap + pill ? .grid : .row
    }

    /// In portrait the weather takes the corner across from the round buttons, above the Recenter button.
    static func fitsWeather(_ shape: NavControlsShape, height: Double, isFreeLook: Bool, on screen: NavScreen) -> Bool {
        guard shape != .row else { return false }
        return height >= weatherHeight(on: screen) + (isFreeLook ? pillHeight + 8 : 0)
    }

    static func bannerHeight(_ content: NavContent, titleLines: Int, on screen: NavScreen) -> Double {
        let title = Double(titleLines) * screen.line(.title) + 4
        let body = screen.isStacked
            ? max(screen.bannerIcon, screen.line(.distance)) + title
            : max(screen.bannerIcon, screen.line(.distance) + title)
        let notice = content.hasNotice ? screen.line(.detail) + gap : 0
        return 2 * screen.bannerPadding + body + notice
    }

    static func cardsHeight(_ content: NavContent, on screen: NavScreen) -> Double {
        var height = 0.0
        if let ahead = content.ahead {
            let lines = Double(aheadLines(ahead, on: screen))
            height += lines * screen.line(.card) + (ahead.isCompact ? 20 : 24) + 8
        }
        if content.hasReroute {
            height += 2 * screen.line(.card) + screen.line(.savings) + rerouteButtonHeight(on: screen) + 52 + 8
        }
        return height
    }

    /// Beside the wide banner of large text, a one-line card would cut its own distance off.
    static func aheadLines(_ card: NavAheadCard, on screen: NavScreen) -> Int {
        guard card.isCompact else { return 2 }
        let column = screen.isLandscape
            ? min(380, screen.width - screen.leading - screen.trailing - screen.bannerWidth - 12)
            : screen.width - 32
        let room = column - 28 - screen.points(.card) * 1.4 - 12
        let text = Double("\(card.title), \(card.distance)".count) * screen.points(.card) * 0.55
        return text * 0.65 <= room ? 1 : 2
    }

    static func rerouteButtonHeight(on screen: NavScreen) -> Double { max(52, screen.line(.button) + 24) }

    /// The low version of the bar.
    static let nowPlayingAsideHeight: Double = 44 + 8

    private static func nextHeight(on screen: NavScreen) -> Double { 2 * screen.line(.detail) + 16 + gap }
    private static func towardHeight(on screen: NavScreen) -> Double { screen.line(.detail) + 4 }
    private static func tripHeight(on screen: NavScreen) -> Double { screen.line(.street) + 18 + gap }
    private static func streetHeight(on screen: NavScreen) -> Double { screen.line(.street) + 14 + 8 }
    static func weatherHeight(on screen: NavScreen) -> Double { screen.line(.street) + 26 }
    private static func badgeHeight(on screen: NavScreen) -> Double { screen.line(.street) + 12 + 8 }

    private static func barHeight(on screen: NavScreen) -> Double {
        let trip = screen.line(.eta) + 2 * screen.line(.trip) + 4
        return (screen.isLandscape ? 20 : 24) + max(screen.speedometer + 8, trip)
    }
}
