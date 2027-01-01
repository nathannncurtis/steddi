import UIKit
import Observation

/// Says on the car's map that the arrival time knows nothing of traffic.
final class CarPlayTrafficNote: UIView {
    private let isShown: @MainActor () -> Bool

    init(isShown: @escaping @MainActor () -> Bool) {
        self.isShown = isShown
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        backgroundColor = CarPlayScreen.cardColor.uiColor
        layer.cornerRadius = SteddiTheme.radiusMedium
        layer.cornerCurve = .continuous

        let label = UILabel()
        label.text = SteddiRoutePrefBadge.noTraffic
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = ThemePalette.dark.textPrimary.uiColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
        ])
        observe()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func observe() {
        withObservationTracking {
            isHidden = !isShown()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observe() }
        }
    }
}
