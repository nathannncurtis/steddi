import UIKit

/// The speed and the limit on the car's map, before iOS 27 lets the arrival card carry them.
/// Plain UIKit, because SwiftUI may not redraw inside the car's window.
final class CarPlaySpeedometer: UIView {
    static let size: CGFloat = 68
    private static let dial: CGFloat = 60
    private static let sign: CGFloat = 28

    let value = UILabel()
    let limit = UILabel()
    private let unit = UILabel()
    private let housing = UIView()
    private let engine: @MainActor () -> NavigationEngine?
    private let location: @MainActor () -> LocationService?
    private var warning = SpeedWarning()
    private var clock: Task<Void, Never>?

    init(
        engine: @escaping @MainActor () -> NavigationEngine?,
        location: @escaping @MainActor () -> LocationService?
    ) {
        self.engine = engine
        self.location = location
        super.init(frame: CGRect(x: 0, y: 0, width: Self.size, height: Self.size))
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        let colors = PanelColors.car

        housing.backgroundColor = colors.surface.uiColor
        housing.layer.cornerRadius = Self.dial / 2
        housing.layer.borderWidth = 3
        housing.frame = CGRect(x: 0, y: Self.size - Self.dial, width: Self.dial, height: Self.dial)
        addSubview(housing)

        value.font = .monospacedDigitSystemFont(ofSize: 25, weight: .semibold)
        value.frame = CGRect(x: 6, y: 10, width: Self.dial - 12, height: 28)
        unit.font = .systemFont(ofSize: 11)
        unit.textColor = colors.secondaryText.uiColor
        unit.frame = CGRect(x: 6, y: 37, width: Self.dial - 12, height: 14)
        for label in [value, unit] {
            label.textAlignment = .center
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.5
            housing.addSubview(label)
        }

        limit.font = .systemFont(ofSize: 14, weight: .bold)
        limit.textAlignment = .center
        limit.adjustsFontSizeToFitWidth = true
        limit.minimumScaleFactor = 0.5
        limit.textColor = colors.text.uiColor
        limit.backgroundColor = colors.surface.uiColor
        limit.layer.cornerRadius = Self.sign / 2
        limit.layer.borderWidth = 1.5
        limit.layer.borderColor = colors.secondaryText.uiColor.cgColor
        limit.layer.masksToBounds = true
        limit.frame = CGRect(x: Self.size - Self.sign, y: 0, width: Self.sign, height: Self.sign)
        addSubview(limit)

        refresh()
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                if !self.isHidden { self.refresh() }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit { clock?.cancel() }

    func refresh() {
        let engine = engine()
        show(
            engine.map { NavReadout(engine: $0, session: nil) } ?? NavReadout(),
            gps: engine.map { NavGPS.current(engine: $0, location: location()) } ?? .waiting
        )
    }

    func show(_ readout: NavReadout, gps: NavGPS) {
        if let speed = readout.speedMph {
            warning.update(
                speedMph: speed, limitMph: readout.limitMph, isEstimated: readout.limitIsEstimated,
                at: readout.measuredAt ?? Date()
            )
        } else {
            warning = SpeedWarning()
        }
        let level = gps.isStale ? .none : warning.level
        let speed = NavSpeed.display(readout, gps: gps, level: level)
        value.text = speed.value
        unit.text = speed.unit
        limit.text = speed.limit
        limit.isHidden = speed.limit == nil
        accessibilityLabel = speed.spoken

        let color: UIColor
        switch level {
        case .none: color = PanelColors.car.text.uiColor
        case .over: color = .systemOrange
        case .wellOver: color = .systemRed
        }
        value.textColor = color
        housing.layer.borderColor = color.withAlphaComponent(level == .none ? 0.3 : 1).cgColor
    }
}
