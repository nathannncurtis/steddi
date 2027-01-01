import SwiftUI
import UIKit

/// How much of the phone's map is under a panel for good, in points from the screen's edges.
/// Apple's Maps and Legal label sits beside or above it, because it may move but never be covered.
struct MapCover: Equatable {
    /// What the label keeps free of the panel.
    static let labelGap: CGFloat = 10
    static let labelWidth: CGFloat = 90
    static let edge: CGFloat = 8

    var leading: CGFloat = 0
    var bottom: CGFloat = 0

    /// Margins for a map that reaches past the screen by `overhang`. During a drive opposite sides are equal, so
    /// the map's middle stays where the driving camera expects it, whatever the panels do.
    func margins(mapSize: CGSize, overhang: UIEdgeInsets, isDriving: Bool) -> UIEdgeInsets {
        let left = overhang.left + (leading > 0 ? leading + Self.labelGap : Self.edge)
        let low = bottom > 0 ? bottom + Self.labelGap : Self.edge
        guard isDriving else {
            return UIEdgeInsets(
                top: overhang.top + Self.edge, left: left, bottom: low, right: overhang.right + Self.edge
            )
        }
        let side = min(left, max(Self.edge, (mapSize.width - Self.labelWidth) / 2))
        let end = min(low, max(Self.edge, (mapSize.height - Self.labelWidth) / 2))
        return UIEdgeInsets(top: end, left: side, bottom: end, right: side)
    }

    /// Sideways the label goes beside the driving screen's left column. Where equal margins leave no room
    /// for it there, it goes above the round buttons.
    static func besideDrive(on screen: NavScreen, controlsTop: CGFloat) -> MapCover {
        let column = CGFloat(screen.leading + screen.bannerWidth)
        guard CGFloat(screen.width) - 2 * (column + labelGap) < labelWidth else { return MapCover(leading: column) }
        return MapCover(leading: CGFloat(screen.leading), bottom: max(0, CGFloat(screen.height) - controlsTop))
    }
}
