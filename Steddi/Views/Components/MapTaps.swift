import MapKit
import UIKit

extension MKMapView {
    /// The map's own double tap zooms, so a single tap waits to see if a second one follows.
    func addSingleTap(_ target: Any, action: Selector) {
        let doubleTap = UITapGestureRecognizer()
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delegate = AlongsideTheMap.shared
        let tap = UITapGestureRecognizer(target: target, action: action)
        tap.require(toFail: doubleTap)
        addGestureRecognizer(doubleTap)
        addGestureRecognizer(tap)
    }
}

/// Recognizers keep their delegate weakly, so this one stays.
private final class AlongsideTheMap: NSObject, UIGestureRecognizerDelegate {
    static let shared = AlongsideTheMap()

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }
}

/// The round pin with a number that marks a stop or a point on a planning map.
enum NumberedPin {
    static let size: CGFloat = 26

    static func image(_ number: Int) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { ctx in
            let rect = CGRect(x: 0, y: 0, width: size, height: size)
            ctx.cgContext.setFillColor(SteddiTheme.accentUIColor.cgColor)
            ctx.cgContext.fillEllipse(in: rect)

            // Two rings, one dark and one light, so the edge shows on any map and any accent.
            let innerEdge = SteddiTheme.onAccentRGB
            let outerEdge = ContrastRatio.contrastingForeground(on: innerEdge)
            ctx.cgContext.setStrokeColor(outerEdge.uiColor.cgColor)
            ctx.cgContext.setLineWidth(1)
            ctx.cgContext.strokeEllipse(in: rect.insetBy(dx: 0.5, dy: 0.5))
            ctx.cgContext.setStrokeColor(innerEdge.uiColor.cgColor)
            ctx.cgContext.setLineWidth(1.5)
            ctx.cgContext.strokeEllipse(in: rect.insetBy(dx: 1.75, dy: 1.75))

            let text = "\(number)" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold),
                .foregroundColor: SteddiTheme.onAccentRGB.uiColor
            ]
            let textSize = text.size(withAttributes: attributes)
            text.draw(
                at: CGPoint(x: (size - textSize.width) / 2, y: (size - textSize.height) / 2),
                withAttributes: attributes
            )
        }
    }
}
