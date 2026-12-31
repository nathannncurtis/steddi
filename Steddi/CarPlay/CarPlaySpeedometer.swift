import SwiftUI

/// The phone's speedometer on the car's map, before iOS 27 lets the arrival card carry the speed.
struct CarPlaySpeedometer: View {
    let engine: @MainActor () -> NavigationEngine?
    let location: @MainActor () -> LocationService?

    @State private var themeRevision = 0

    var body: some View {
        // The car is often connected before a drive exists, so this looks again every second and keeps its size.
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let engine = engine()
            NavSpeedometer(
                readout: engine.map { NavReadout(engine: $0, session: nil) } ?? NavReadout(),
                gps: engine.map { NavGPS.current(engine: $0, location: location()) } ?? .waiting, size: 60,
                highContrast: DisplayModeService.shared.useHighContrast
            )
        }
        .environment(\.glassRevision, themeRevision)
        .onReceive(NotificationCenter.default.publisher(for: .steddiDynamicThemeUpdated)) { _ in themeRevision += 1 }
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
