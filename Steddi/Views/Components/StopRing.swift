import UIKit

/// The edge of a stop on a map: one ring that shows on the accent fill, and a thin one outside it
/// that shows on the map, for every accent.
enum StopRing {
    static func stroke(in rect: CGRect, context: CGContext) {
        let inner = SteddiTheme.onAccentRGB
        let outer = ContrastRatio.contrastingForeground(on: inner)
        context.setStrokeColor(outer.uiColor.cgColor)
        context.setLineWidth(1)
        context.strokeEllipse(in: rect.insetBy(dx: 0.5, dy: 0.5))
        context.setStrokeColor(inner.uiColor.cgColor)
        context.setLineWidth(1.5)
        context.strokeEllipse(in: rect.insetBy(dx: 1.75, dy: 1.75))
    }
}
