import SwiftUI
import SwiftData
import MapKit
import CoreLocation

/// Full-screen route planner — map takes priority, details in a bottom card.
struct RoutePlannerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    @State private var model: RoutePlannerModel
    @State private var routeName = ""
    @State private var saveAsPreferred = true
    @State private var showDetails = false
    @State private var plannerMapView: MKMapView?
    @State private var pickingEnd: CommuteEnd?
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    init(commute: Commute) {
        _model = State(initialValue: RoutePlannerModel(commute: commute))
    }

    var body: some View {
        let _ = accentColor // force SwiftUI re-render on accent change
        ZStack {
            // Full-screen map
            RoutePlannerMap(
                origin: model.start?.coordinate,
                destination: model.target?.coordinate,
                waypoints: model.waypoints,
                polyline: model.route?.encodedPolyline,
                onTapMap: { model.addWaypoint($0) },
                mapViewRef: $plannerMapView
            )
            .ignoresSafeArea()

            VStack(spacing: 8) {
                Button {
                    guard let mv = plannerMapView else { return }
                    var region = mv.region
                    region.span.latitudeDelta /= 2
                    region.span.longitudeDelta /= 2
                    mv.setRegion(region, animated: true)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .frame(width: 44, height: 44)
                        .mapGlassScrim(in: RoundedRectangle(cornerRadius: 12))
                        .steddiGlass(interactive: true, in: RoundedRectangle(cornerRadius: 12))
                }

                Button {
                    guard let mv = plannerMapView else { return }
                    var region = mv.region
                    region.span.latitudeDelta = min(region.span.latitudeDelta * 2, 180)
                    region.span.longitudeDelta = min(region.span.longitudeDelta * 2, 360)
                    mv.setRegion(region, animated: true)
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .frame(width: 44, height: 44)
                        .mapGlassScrim(in: RoundedRectangle(cornerRadius: 12))
                        .steddiGlass(interactive: true, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            .padding(.trailing, 16)
            .padding(.top, verticalSizeClass == .compact ? 64 : 180)

            bottomCard
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)

            // Pinned on its own, so a card taller than a landscape screen can't push Cancel off it.
            VStack {
                HStack {
                    Button("Cancel") { dismiss() }
                        .font(.body.weight(.medium))
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .padding(10)
                        .mapGlassScrim(in: Capsule())
                        .steddiGlass(interactive: true, in: Capsule())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Capsule())

                    Spacer()

                    // Direction toggle
                    Button {
                        model.flipDirection()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.left.arrow.right")
                                .font(.caption)
                            Text("\(model.start?.name ?? "A") → \(model.target?.name ?? "B")")
                                .font(SteddiTheme.body(13))
                                .lineLimit(1)
                        }
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .mapGlassScrim(in: Capsule())
                        .steddiGlass(interactive: true, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Capsule())
                    }

                    Spacer()

                    Button("Save") {
                        if model.save(name: routeName, preferred: saveAsPreferred, in: modelContext) {
                            if let route = model.savedRoute { Task { await SavedRouteTurns.live.update(route) } }
                            dismiss()
                        }
                    }
                        .font(.body.weight(.semibold))
                        .foregroundStyle(model.canSave ? SteddiTheme.accent : SteddiTheme.textMuted)
                        .padding(10)
                        .mapGlassScrim(in: Capsule())
                        .steddiGlass(interactive: true, in: Capsule())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Capsule())
                        .disabled(!model.canSave)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

                Spacer()
            }

            if model.isCalculating {
                ProgressView()
                    .tint(SteddiTheme.accent)
                    .scaleEffect(x: 1.2, y: 1.2)
                    .frame(width: 56, height: 56)
                    .mapGlassScrim(in: RoundedRectangle(cornerRadius: 14))
                    .steddiGlass(in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .preferredColorScheme(resolvedColorScheme)
        .task { model.calculate() }
        .sheet(item: $pickingEnd) { end in
            LocationPickerView(title: end.pickerTitle) { model.pick($0, for: end, in: modelContext) }
        }
    }

    private func remedyTitle(_ remedy: RoutePlannerModel.Remedy) -> String {
        switch remedy {
        case .retry: return "Try again"
        case .pick(let end): return end.pickerTitle
        }
    }

    // MARK: - Bottom Card

    /// Top-rounded shape shared by the bottom card's glass surface and its clip.
    private var bottomCardShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: SteddiTheme.radiusLarge, topTrailingRadius: SteddiTheme.radiusLarge)
    }

    private var bottomCard: some View {
        VStack(spacing: 12) {
            // Stats row
            if let route = model.route {
                HStack(spacing: 24) {
                    HStack(spacing: 6) {
                        Image(systemName: "road.lanes")
                            .font(.caption)
                            .foregroundStyle(SteddiTheme.accent)
                        Text(MeasurementUnit.current.formatNavDistance(meters: route.distance))
                            .font(SteddiTheme.mono(16))
                            .foregroundStyle(SteddiTheme.textPrimary)
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "clock")
                            .font(.caption)
                            .foregroundStyle(SteddiTheme.accent)
                        Text(NavigationAttributes.ContentState.duration(minutes: NavigationAttributes.ContentState.minutes(seconds: route.duration)))
                            .font(SteddiTheme.mono(16))
                            .foregroundStyle(SteddiTheme.textPrimary)
                    }

                    Spacer()

                    // Waypoint count
                    if !model.waypoints.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "mappin.and.ellipse")
                                .font(.caption2)
                            Text("\(model.waypoints.count) waypoint\(model.waypoints.count == 1 ? "" : "s")")
                                .font(SteddiTheme.body(12))
                        }
                        .foregroundStyle(SteddiTheme.textMuted)
                    }
                }
            }

            if let warning = model.zoneWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(SteddiTheme.body(14))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .multilineTextAlignment(.center)
            }

            if let message = model.message {
                VStack(spacing: 4) {
                    Text(message)
                        .font(SteddiTheme.body(14))
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .multilineTextAlignment(.center)
                    if let remedy = model.remedy {
                        Button {
                            switch remedy {
                            case .retry: model.calculate()
                            case .pick(let end): pickingEnd = end
                            }
                        } label: {
                            Text(remedyTitle(remedy))
                                .font(SteddiTheme.body(14))
                                .foregroundStyle(SteddiTheme.accent)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                    }
                }
            }

            if model.waypoints.isEmpty && model.route != nil {
                Text("Tap the map to add waypoints and shape your route")
                    .font(SteddiTheme.body(13))
                    .foregroundStyle(SteddiTheme.textMuted)
            }

            // Expandable details
            if showDetails {
                VStack(spacing: 10) {
                    TextField("Route name (optional)", text: $routeName)
                        .font(SteddiTheme.body(15))
                        .padding(10)
                        .background(SteddiTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 10))

                    HStack {
                        Text("Set as preferred")
                            .font(SteddiTheme.body(15))
                            .foregroundStyle(SteddiTheme.textPrimary)
                        Spacer()
                        Toggle("", isOn: $saveAsPreferred)
                            .tint(SteddiTheme.accent)
                            .labelsHidden()
                    }
                }
            }

            HStack {
                if !model.waypoints.isEmpty {
                    Button {
                        model.undoWaypoint()
                    } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                            .font(SteddiTheme.body(13))
                            .foregroundStyle(SteddiTheme.textSecondary)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }

                Spacer()

                Button {
                    showDetails.toggle()
                } label: {
                    Text(showDetails ? "Less" : "More options")
                        .font(SteddiTheme.body(13))
                        .foregroundStyle(SteddiTheme.accent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .mapGlassScrim(in: bottomCardShape)
        .steddiGlass(in: bottomCardShape)
        .clipShape(bottomCardShape)
        .shadow(color: .black.opacity(0.3), radius: 16, y: -4)
    }
}

// MARK: - Route Planner Map

struct RoutePlannerMap: UIViewRepresentable {
    let origin: CLLocationCoordinate2D?
    let destination: CLLocationCoordinate2D?
    let waypoints: [CLLocationCoordinate2D]
    let polyline: String?
    let onTapMap: (CLLocationCoordinate2D) -> Void
    @Binding var mapViewRef: MKMapView?

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
        mapView.overrideUserInterfaceStyle = SteddiTheme.currentThemeMode.mapInterfaceStyle
        mapView.delegate = context.coordinator

        mapView.preferredConfiguration = SteddiTheme.mapConfiguration(traffic: false)

        mapView.showsCompass = false
        mapView.showsScale = false

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        mapView.addGestureRecognizer(tap)
        context.coordinator.mapView = mapView

        DispatchQueue.main.async { mapViewRef = mapView }

        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.onTapMap = onTapMap

        // Clean previous overlays and annotations
        mapView.removeOverlays(mapView.overlays)
        let waypointAnnotations = mapView.annotations.filter { $0 is WaypointAnnotation }
        mapView.removeAnnotations(waypointAnnotations)

        // Draw route
        if let polyline {
            let coords = PolylineEncoder.decode(polyline, precision: 6)
            guard !coords.isEmpty else { return }

            let overlay = MKPolyline(coordinates: coords, count: coords.count)
            mapView.addOverlay(overlay, level: .aboveRoads)

            // Only fit camera on initial route, not after adding waypoints
            if waypoints.isEmpty, context.coordinator.fittedLine != polyline {
                context.coordinator.fittedLine = polyline
                let padding = UIEdgeInsets(top: 80, left: 40, bottom: 200, right: 40)
                mapView.setVisibleMapRect(overlay.boundingMapRect, edgePadding: padding, animated: false)
            }
        } else if let origin, context.coordinator.fittedLine == nil {
            let region = MKCoordinateRegion(center: origin, latitudinalMeters: 5000, longitudinalMeters: 5000)
            mapView.setRegion(region, animated: false)
        }

        // Draw waypoint markers
        for (i, coord) in waypoints.enumerated() {
            let annotation = WaypointAnnotation()
            annotation.coordinate = coord
            annotation.title = "\(i + 1)"
            mapView.addAnnotation(annotation)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    class WaypointAnnotation: MKPointAnnotation {}

    class Coordinator: NSObject, MKMapViewDelegate {
        weak var mapView: MKMapView?
        var onTapMap: ((CLLocationCoordinate2D) -> Void)?
        /// The camera moves once per new route, never under the driver's finger.
        var fittedLine: String?

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let mapView, gesture.state == .ended else { return }
            let point = gesture.location(in: mapView)
            let coord = mapView.convert(point, toCoordinateFrom: mapView)
            onTapMap?(coord)
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let polyline = overlay as? MKPolyline {
                let renderer = MKPolylineRenderer(polyline: polyline)
                renderer.strokeColor = SteddiTheme.accentUIColor
                renderer.lineWidth = 6
                renderer.lineCap = .round
                renderer.lineJoin = .round
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let waypoint = annotation as? WaypointAnnotation else { return nil }
            let identifier = "WaypointPin"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier) ?? MKAnnotationView(annotation: waypoint, reuseIdentifier: identifier)
            view.annotation = waypoint

            // Draw a colored circle
            let size: CGFloat = 20
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
            view.image = renderer.image { ctx in
                let rect = CGRect(x: 0, y: 0, width: size, height: size)
                ctx.cgContext.setFillColor(SteddiTheme.accentUIColor.cgColor)
                ctx.cgContext.fillEllipse(in: rect)
                ctx.cgContext.setStrokeColor(UIColor.white.cgColor)
                ctx.cgContext.setLineWidth(2)
                ctx.cgContext.strokeEllipse(in: rect.insetBy(dx: 1, dy: 1))
            }
            view.centerOffset = .zero
            return view
        }
    }
}
