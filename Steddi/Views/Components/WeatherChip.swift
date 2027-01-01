import SwiftUI

/// The weather outside, over the map. Empty until there is a real and recent reading.
struct WeatherChip: View {
    var textSize: CGFloat = 15
    var highContrast = false
    /// Set where the weather sits on a card of its own instead of the theme's glass.
    var card: PanelColors?
    var service = WeatherKitService.shared

    var body: some View {
        TimelineView(.everyMinute) { _ in
            if let weather = service.getCachedCondition(), let symbol = weather.symbol {
                chip(weather, symbol: symbol)
            }
        }
    }

    /// One line on the phone, as tall as the street name. The car's card has the height and not the width.
    private var layout: AnyLayout {
        card == nil ? AnyLayout(HStackLayout(spacing: 7)) : AnyLayout(VStackLayout(spacing: 1))
    }

    private func chip(_ weather: WeatherConditionSnapshot, symbol: String) -> some View {
        layout {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .symbolVariant(.fill)
                if let temperature = weather.temperatureText() { Text(temperature) }
            }
            .font(SteddiTheme.body(textSize, highContrast: highContrast).weight(.semibold))
            .foregroundStyle(card?.text.color ?? SteddiTheme.textPrimary)
            // Apple requires its mark where its weather is shown.
            Text("\u{F8FF} Weather")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(card?.secondaryText.color ?? SteddiTheme.textSecondary(highContrast: highContrast))
        }
        .legibleOverMap()
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 12)
        .padding(.vertical, card == nil ? 7 : 6)
        .modifier(WeatherPanel(card: card))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([weather.summary, weather.temperatureText()].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint("From Apple Weather")
    }
}

private struct WeatherPanel: ViewModifier {
    let card: PanelColors?

    func body(content: Content) -> some View {
        if let card {
            content.background(card.surface.color, in: SteddiGlass.mediumShape)
        } else {
            content
                .mapGlassScrim(in: Capsule())
                .steddiGlass(tint: nil, interactive: false, in: Capsule())
        }
    }
}
