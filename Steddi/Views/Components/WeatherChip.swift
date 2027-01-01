import SwiftUI

/// The weather outside, over the map. Empty until there is a real and recent reading.
struct WeatherChip: View {
    var textSize: CGFloat = 15
    var highContrast = false
    var service = WeatherKitService.shared

    var body: some View {
        TimelineView(.everyMinute) { _ in
            if let weather = service.getCachedCondition(), let symbol = weather.symbol {
                chip(weather, symbol: symbol)
            }
        }
    }

    /// One line, as tall as the street name.
    private func chip(_ weather: WeatherConditionSnapshot, symbol: String) -> some View {
        HStack(spacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .symbolVariant(.fill)
                if let temperature = weather.temperatureText() { Text(temperature) }
            }
            .font(SteddiTheme.body(textSize, highContrast: highContrast).weight(.semibold))
            .foregroundStyle(SteddiTheme.textPrimary)
            // Apple requires its mark where its weather is shown.
            Text("\u{F8FF} Weather")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
        }
        .legibleOverMap()
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .mapGlassScrim(in: Capsule())
        .steddiGlass(tint: nil, interactive: false, in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([weather.summary, weather.temperatureText()].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint("From Apple Weather")
    }
}
