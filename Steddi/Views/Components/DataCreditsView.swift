import SwiftUI
import WeatherKit

/// The credits OpenStreetMap and Apple Weather require wherever their data is used.
struct DataCreditsView: View {
    static let openStreetMapURL = URL(string: "https://www.openstreetmap.org/copyright")!
    static let weatherSourcesURL = URL(string: "https://developer.apple.com/weatherkit/data-source-attribution/")!

    @Environment(\.colorScheme) private var colorScheme
    @State private var weather: WeatherAttribution?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            credit("Roads, speed limits, cameras and tunnels") {
                Link("© OpenStreetMap contributors", destination: Self.openStreetMapURL)
            }
            credit("Weather") {
                weatherMark
                if let error = WeatherKitService.shared.lastError as NSError? {
                    Text("Apple Weather didn't answer (\(error.domain) \(error.code)).")
                }
                Link("Weather data sources", destination: weather?.legalPageURL ?? Self.weatherSourcesURL)
            }
        }
        .font(SteddiTheme.body(15))
        .task { weather = try? await WeatherService.shared.attribution }
    }

    private func credit<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(SteddiTheme.body(13))
                .foregroundStyle(SteddiTheme.textSecondary)
            content()
        }
    }

    @ViewBuilder
    private var weatherMark: some View {
        if let weather {
            AsyncImage(url: colorScheme == .dark ? weather.combinedMarkDarkURL : weather.combinedMarkLightURL) { image in
                image.resizable().scaledToFit()
            } placeholder: {
                Text(weather.serviceName)
            }
            .frame(height: 16)
            .accessibilityLabel(weather.serviceName)
        } else {
            Text("Apple Weather")
        }
    }
}
