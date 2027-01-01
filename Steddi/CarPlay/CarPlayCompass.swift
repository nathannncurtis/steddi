import UIKit

/// A small circle with the direction the car's map faces. Dark day and night, like the turn card.
final class CarPlayCompass: UILabel {
    static let size: CGFloat = 36
    private var sector: Int?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        textAlignment = .center
        font = .systemFont(ofSize: 15, weight: .bold)
        textColor = ThemePalette.dark.textPrimary.uiColor
        backgroundColor = CarPlayScreen.cardColor.uiColor
        layer.cornerRadius = Self.size / 2
        layer.masksToBounds = true
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.size),
            heightAnchor.constraint(equalToConstant: Self.size),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(degrees: Double) {
        let next = NavDisplay.compassSector(current: sector, degrees: degrees)
        guard next != sector else { return }
        sector = next
        text = NavDisplay.compassLetters[next]
    }
}
