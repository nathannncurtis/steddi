import SwiftUI

/// The phone's speedometer on the car's map.
struct CarPlaySpeedometer: View {
    let engine: @MainActor () -> NavigationEngine?
    let location: @MainActor () -> LocationService?

    @State private var gps = NavGPS.ok
    @State private var themeRevision = 0

    var body: some View {
        Group {
            if let engine = engine() {
                NavSpeedometer(
                    readout: NavReadout(engine: engine, session: nil), gps: gps, size: 60,
                    highContrast: DisplayModeService.shared.useHighContrast
                )
            }
        }
        .environment(\.glassRevision, themeRevision)
        .onReceive(NotificationCenter.default.publisher(for: .steddiDynamicThemeUpdated)) { _ in themeRevision += 1 }
        .task {
            while !Task.isCancelled {
                let state = engine().map { NavGPS.current(engine: $0, location: location()) } ?? .ok
                if gps != state { gps = state }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

struct CarPlayWeather: View {
    @State private var themeRevision = 0

    var body: some View {
        WeatherChip(highContrast: DisplayModeService.shared.useHighContrast)
            .environment(\.glassRevision, themeRevision)
            .onReceive(NotificationCenter.default.publisher(for: .steddiDynamicThemeUpdated)) { _ in themeRevision += 1 }
    }
}
