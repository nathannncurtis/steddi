import SwiftUI
import MapKit

struct RoutePreviewView: View {
    let route: MKRoute
    let destinationName: String
    let alternateRoutes: [MKRoute]
    var preferences = RoutePreferences(avoidsTolls: false, avoidsHighways: false)
    let onStart: (MKRoute) -> Void
    let onCancel: () -> Void

    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue
    @State private var selectedRoute: MKRoute?

    private var activeRoute: MKRoute { selectedRoute ?? route }

    private var highContrast: Bool { DisplayModeService.shared.useHighContrast }

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    var body: some View {
        let _ = accentColor // force SwiftUI re-render on accent change
        ZStack {
            // Map showing the route
            NavigationPreviewMap(
                route: activeRoute,
                alternateRoutes: alternateRoutes.filter { $0 !== activeRoute }
            )
            .ignoresSafeArea()

            // Bottom card with route info and controls
            VStack {
                Spacer()

                VStack(spacing: 16) {
                    Text(destinationName)
                        .font(SteddiTheme.body(16, highContrast: highContrast))
                        .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)

                    HStack(spacing: 24) {
                        VStack(spacing: 4) {
                            Text(travelTime.value)
                                .font(SteddiTheme.mono(36))
                                .foregroundStyle(SteddiTheme.textPrimary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                            Text(travelTime.unit)
                                .font(SteddiTheme.body(14, highContrast: highContrast))
                                .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                        }

                        Rectangle()
                            .fill(SteddiTheme.textMuted.opacity(0.3))
                            .frame(width: 1, height: 40)

                        VStack(spacing: 4) {
                            Text(NavigationEngine.formatDistance(activeRoute.distance))
                                .font(SteddiTheme.mono(36))
                                .foregroundStyle(SteddiTheme.textPrimary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                            Text("distance")
                                .font(SteddiTheme.body(14, highContrast: highContrast))
                                .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                        }
                    }

                    // Route-content + active-preference indicators
                    if !routeIndicators.isEmpty {
                        HStack(spacing: 8) {
                            ForEach(routeIndicators) { indicator in
                                indicatorChip(indicator)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }

                    // Route options (if alternates exist)
                    if !alternateRoutes.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                routeChip(route, label: "Primary", isSelected: activeRoute === route)
                                ForEach(Array(alternateRoutes.enumerated()), id: \.offset) { index, alt in
                                    routeChip(alt, label: "Alt \(index + 1)", isSelected: activeRoute === alt)
                                }
                            }
                            .padding(.horizontal, 4)
                        }
                    }

                    // Action buttons
                    HStack(spacing: 12) {
                        Button(action: onCancel) {
                            Text("Cancel")
                                .font(.body.weight(.medium))
                                .frame(maxWidth: .infinity, minHeight: 24)
                                .padding(.vertical, 14)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.steddiGlass)

                        Button {
                            onStart(activeRoute)
                        } label: {
                            Text("Start")
                                .font(.body.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 24)
                                .padding(.vertical, 14)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.steddiPrimary)
                    }
                }
                .padding(24)
                .mapGlassScrim(in: UnevenRoundedRectangle(topLeadingRadius: 24, topTrailingRadius: 24))
                .steddiGlass(
                    tint: nil,
                    interactive: false,
                    in: UnevenRoundedRectangle(topLeadingRadius: 24, topTrailingRadius: 24)
                )
            }
        }
        .preferredColorScheme(resolvedColorScheme)
    }

    private var travelTime: NavTrip {
        var readout = NavReadout()
        readout.etaMinutes = Int(ceil(activeRoute.expectedTravelTime / 60))
        return NavDisplay.trip(readout)
    }

    // MARK: - Route Indicators

    private var routeIndicators: [RoutePreviewIndicator] {
        preferences.labels(hasTolls: activeRoute.hasTolls, hasHighways: activeRoute.hasHighways).map {
            RoutePreviewIndicator(
                symbol: SteddiRoutePrefBadge.symbol(for: $0),
                label: $0,
                tone: $0.hasPrefix("Avoiding") ? .active : .content
            )
        }
    }

    private func indicatorChip(_ indicator: RoutePreviewIndicator) -> some View {
        let isActive = indicator.tone == .active
        return HStack(spacing: 6) {
            Image(systemName: indicator.symbol)
                .font(.system(size: 12, weight: .semibold))
            Text(indicator.label)
                .font(SteddiTheme.body(13, highContrast: highContrast))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .foregroundStyle(isActive ? SteddiTheme.textPrimary : SteddiTheme.textSecondary(highContrast: highContrast))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            Capsule()
                .fill(isActive ? SteddiTheme.accentSubtle : SteddiTheme.surfaceSecondary)
        )
        .overlay(
            Capsule()
                .stroke(isActive ? SteddiTheme.accent.opacity(0.25) : .clear, lineWidth: 1)
        )
    }

    private func routeChip(_ route: MKRoute, label: String, isSelected: Bool) -> some View {
        Button {
            selectedRoute = route
        } label: {
            VStack(spacing: 4) {
                Text(label)
                    .font(SteddiTheme.body(12, highContrast: highContrast))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(NavigationAttributes.ContentState.duration(minutes: Int(ceil(route.expectedTravelTime / 60))))
                    .font(SteddiTheme.mono(14))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .foregroundStyle(isSelected ? SteddiTheme.textPrimary : SteddiTheme.textMuted(highContrast: highContrast))
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(isSelected ? SteddiTheme.accentSubtle : SteddiTheme.surfaceSecondary)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(isSelected ? SteddiTheme.accent.opacity(0.3) : .clear, lineWidth: 1)
            )
        }
    }
}

private struct RoutePreviewIndicator: Identifiable {
    enum Tone: Equatable { case content, active }

    let symbol: String
    let label: String
    let tone: Tone

    var id: String { "\(label)-\(tone)" }
}

/// Map view for route preview — shows the full route fitted to screen.
struct NavigationPreviewMap: UIViewRepresentable {
    let route: MKRoute
    let alternateRoutes: [MKRoute]

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView()
        mapView.delegate = context.coordinator
        mapView.preferredConfiguration = SteddiTheme.mapConfiguration(traffic: true, poiFilter: .excludingAll)
        mapView.showsUserLocation = true
        mapView.showsCompass = false
        mapView.showsScale = false
        mapView.overrideUserInterfaceStyle = SteddiTheme.currentThemeMode.mapInterfaceStyle
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        // Remove old overlays
        mapView.removeOverlays(mapView.overlays)

        // Set before adding overlays: MapKit may ask for the renderer inside addOverlay.
        context.coordinator.primaryPolyline = route.polyline

        // Add alternate routes (dimmed)
        for alt in alternateRoutes {
            mapView.addOverlay(alt.polyline, level: .aboveRoads)
        }
        // Add primary route on top
        mapView.addOverlay(route.polyline, level: .aboveRoads)

        // Fit map to show entire route with padding
        let rect = route.polyline.boundingMapRect
        let insets = UIEdgeInsets(top: 80, left: 40, bottom: 280, right: 40)
        mapView.setVisibleMapRect(rect, edgePadding: insets, animated: true)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    class Coordinator: NSObject, MKMapViewDelegate {
        var primaryPolyline: MKPolyline?

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let polyline = overlay as? MKPolyline {
                let renderer = CasedPolylineRenderer(polyline: polyline)
                if polyline === primaryPolyline {
                    renderer.strokeColor = SteddiTheme.accentUIColor
                    renderer.lineWidth = 6
                } else {
                    renderer.strokeColor = SteddiTheme.accentUIColor.withAlphaComponent(0.25)
                    renderer.lineWidth = 4
                    renderer.casingColor = RouteCasing.current.withAlphaComponent(0.35)
                }
                renderer.lineCap = .round
                renderer.lineJoin = .round
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }
    }
}
