import UIKit
import Observation

/// The weather outside, over the car's map. Dark day and night, like the turn card.
final class CarPlayWeather: UIView {
    /// Hidden until there is a real and recent reading.
    let card = UIView()
    let symbol = UIImageView()
    let temperature = UILabel()
    private let mark = UILabel()
    private let service: WeatherKitService
    private var clock: Task<Void, Never>?

    init(service: WeatherKitService = .shared) {
        self.service = service
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        let colors = ThemePalette.dark

        card.backgroundColor = CarPlayScreen.cardColor.uiColor
        card.layer.cornerRadius = SteddiTheme.radiusMedium
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        symbol.tintColor = colors.textPrimary.uiColor
        symbol.contentMode = .scaleAspectFit
        temperature.font = .systemFont(ofSize: 15, weight: .semibold)
        temperature.textColor = colors.textPrimary.uiColor
        // Apple requires its mark where its weather is shown.
        mark.text = "\u{F8FF} Weather"
        mark.font = .systemFont(ofSize: 10, weight: .medium)
        mark.textColor = colors.textSecondary.uiColor

        let reading = UIStackView(arrangedSubviews: [symbol, temperature])
        reading.spacing = 5
        reading.alignment = .center
        let lines = UIStackView(arrangedSubviews: [reading, mark])
        lines.axis = .vertical
        lines.alignment = .center
        lines.spacing = 1
        lines.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(lines)
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            card.topAnchor.constraint(equalTo: topAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),
            lines.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            lines.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            lines.topAnchor.constraint(equalTo: card.topAnchor, constant: 6),
            lines.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -6),
        ])

        observe()
        // A reading grows too old without any change to observe.
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                self.refresh()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit { clock?.cancel() }

    private func observe() {
        withObservationTracking {
            refresh()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observe() }
        }
    }

    func refresh() { show(service.getCachedCondition()) }

    private func show(_ weather: WeatherConditionSnapshot?) {
        guard let weather, let name = weather.symbol else {
            card.isHidden = true
            return
        }
        let size = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        symbol.image = UIImage(systemName: "\(name).fill", withConfiguration: size)
            ?? UIImage(systemName: name, withConfiguration: size)
        let text = weather.temperatureText()
        temperature.text = text
        temperature.isHidden = text == nil
        accessibilityLabel = [weather.summary, text].compactMap { $0 }.joined(separator: ", ")
        card.isHidden = false
    }
}
