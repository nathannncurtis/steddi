import MapKit

/// A map that stays on the theme's light or dark side for as long as its page is open.
final class ThemedMapView: MKMapView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        tintColor = .systemBlue
        applyTheme()
        NotificationCenter.default.addObserver(
            self, selector: #selector(applyTheme), name: .steddiThemeModeChanged, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func applyTheme() {
        overrideUserInterfaceStyle = SteddiTheme.currentThemeMode.mapInterfaceStyle
    }
}
