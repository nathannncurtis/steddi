import MapKit

/// The car's map, with Apple's name and legal link moved to the right. They have to stay visible.
final class CarPlayMapView: MKMapView {
    /// Where the label ends, from the left edge. Nil leaves it where MapKit puts it.
    var labelEnd: CGFloat? {
        didSet { if labelEnd != oldValue { setNeedsLayout() } }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        moveLabel()
    }

    /// MapKit offers no setting for the side, and margins would move the middle of the map too.
    private func moveLabel() {
        let parts = labelParts
        guard let labelEnd, let end = parts.map({ $0.center.x + $0.bounds.width / 2 }).max() else { return }
        let move = CGAffineTransform(translationX: labelEnd - end, y: 0)
        for part in parts where part.transform != move { part.transform = move }
    }

    var labelParts: [UIView] {
        subviews.filter {
            let name = String(describing: type(of: $0))
            return name.contains("Attribution") || name.contains("AppleLogo")
        }
    }
}
