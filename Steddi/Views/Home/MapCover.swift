import SwiftUI
import UIKit

/// What a card on the map adds to the map's top and bottom margins.
struct MapCardRoom: Equatable {
    var top: CGFloat = 0
    var bottom: CGFloat = 0
}

/// How much of the phone's map is under a panel for good, in points from the screen's edges.
/// Apple's Maps and Legal label sits beside or above it, because it may move but never be covered.
struct MapCover: Equatable {
    /// What the label keeps free of the panel.
    static let labelGap: CGFloat = 10
    static let labelWidth: CGFloat = 90
    static let edge: CGFloat = 8
    /// From the middle of the car's arrow to the card below it.
    static let carGap: CGFloat = 48

    var leading: CGFloat = 0
    var bottom: CGFloat = 0
    /// How far the faster route card, and what lies with it, reaches up from there. 0 without one.
    var card: CGFloat = 0

    /// Margins for a map that reaches past the screen by `overhang`. During a drive opposite sides are equal, so
    /// the map's middle stays where the driving camera expects it, whatever the panels do. Only `cardRoom` moves it.
    func margins(
        mapSize: CGSize, overhang: UIEdgeInsets, isDriving: Bool, cardRoom: MapCardRoom = MapCardRoom()
    ) -> UIEdgeInsets {
        let left = overhang.left + (leading > 0 ? leading + Self.labelGap : Self.edge)
        let low = bottom > 0 ? bottom + Self.labelGap : Self.edge
        guard isDriving else {
            return UIEdgeInsets(
                top: overhang.top + Self.edge, left: left, bottom: low, right: overhang.right + Self.edge
            )
        }
        let side = min(left, max(Self.edge, (mapSize.width - Self.labelWidth) / 2))
        let end = driveEnd(mapHeight: mapSize.height)
        return UIEdgeInsets(top: end + cardRoom.top, left: side, bottom: end + cardRoom.bottom, right: side)
    }

    private func driveEnd(mapHeight: CGFloat) -> CGFloat {
        let low = bottom > 0 ? bottom + Self.labelGap : Self.edge
        return min(low, max(Self.edge, (mapHeight - Self.labelWidth) / 2))
    }

    /// Unequal margins move the map's middle, and the car with it: as far up as the car needs to show above the card.
    func cardRoom(mapHeight: CGFloat) -> MapCardRoom? {
        guard card > 0 else { return nil }
        let end = driveEnd(mapHeight: mapHeight)
        let car = mapHeight * (1 + CGFloat(NavCameraPolicy.carDrop)) / 2
        let lift = min(car + Self.carGap - (mapHeight - bottom - card), (end + card - Self.edge) / 2)
        return MapCardRoom(top: card - 2 * max(0, lift), bottom: card)
    }

    /// Sideways the label goes beside the driving screen's left column. Where equal margins leave no room
    /// for it there, it goes above the round buttons.
    static func besideDrive(on screen: NavScreen, controlsTop: CGFloat) -> MapCover {
        let column = CGFloat(screen.leading + screen.bannerWidth)
        guard CGFloat(screen.width) - 2 * (column + labelGap) < labelWidth else { return MapCover(leading: column) }
        return MapCover(leading: CGFloat(screen.leading), bottom: max(0, CGFloat(screen.height) - controlsTop))
    }
}

/// Moves the map up with the faster route card and back after it.
struct MapCardSlide {
    static let seconds: TimeInterval = 0.8
    static let waitSeconds: TimeInterval = 1
    /// 500 feet.
    static let turnMeters = 152.4

    private(set) var room = MapCardRoom()
    private var from = MapCardRoom()
    private var goal = MapCardRoom()
    private var startedAt: TimeInterval?
    private var clearSince: TimeInterval?

    /// - Parameters:
    ///   - wanted: the room for the card on the map, nil without one.
    ///   - isHandled: the driver has moved the map by hand.
    /// - Returns: true when the map has to move.
    mutating func update(
        wanted: MapCardRoom?, isHandled: Bool, metersToTurn: Double?, animates: Bool, at now: TimeInterval
    ) -> Bool {
        guard !isHandled else {
            goal = room
            startedAt = nil
            clearSince = nil
            return false
        }
        if let wanted {
            clearSince = nil
            head(for: wanted, at: now)
        } else if goal != MapCardRoom() {
            if let metersToTurn, metersToTurn <= Self.turnMeters {
                clearSince = nil
            } else {
                let since = clearSince ?? now
                clearSince = since
                if now - since >= Self.waitSeconds { head(for: MapCardRoom(), at: now) }
            }
        }
        guard let startedAt else { return false }
        let progress = animates ? min(1, max(0, (now - startedAt) / Self.seconds)) : 1
        let eased = CGFloat(progress * progress * (3 - 2 * progress))
        room = MapCardRoom(
            top: from.top + (goal.top - from.top) * eased, bottom: from.bottom + (goal.bottom - from.bottom) * eased
        )
        if progress >= 1 {
            room = goal
            self.startedAt = nil
        }
        return true
    }

    private mutating func head(for next: MapCardRoom, at now: TimeInterval) {
        guard next != goal else { return }
        from = room
        goal = next
        startedAt = now
    }
}
