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
    @State private var discarding: Discarding?
    @State private var cardHeight: CGFloat = 0
    @State private var plannerMapView: MKMapView?
    @State private var pickingEnd: CommuteEnd?
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private let onSaved: () -> Void

    /// What the driver was about to do that throws the placed points away.
    private enum Discarding {
        case leaving, flipping
    }

    /// `direction` is the way just driven, when there is one.
    init(commute: Commute, direction: CommuteDirection? = nil, onSaved: @escaping () -> Void = {}) {
        _model = State(initialValue: RoutePlannerModel(commute: commute, direction: direction))
        self.onSaved = onSaved
    }

    private var isLandscape: Bool { verticalSizeClass == .compact }

    /// Nothing is lost without points, so then it just happens.
    private func discard(_ action: Discarding) {
        if model.waypoints.isEmpty { finishDiscarding(action) } else { discarding = action }
    }

    private func finishDiscarding(_ action: Discarding) {
        switch action {
        case .leaving: dismiss()
        case .flipping: model.flipDirection()
        }
    }

    private func zoom(_ title: String, icon: String, by factor: Double) -> some View {
        Button {
            guard let map = plannerMapView else { return }
            var region = map.region
            region.span.latitudeDelta = min(region.span.latitudeDelta * factor, 180)
            region.span.longitudeDelta = min(region.span.longitudeDelta * factor, 360)
            (map.delegate as? RoutePlannerMap.Coordinator)?.camera.wasMoved = true
            map.setRegion(region, animated: true)
        } label: {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(SteddiTheme.textPrimary)
                .frame(width: 44, height: 44)
                .mapGlassScrim(in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
                .steddiGlass(interactive: true, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
        }
        .accessibilityLabel(title)
    }

    var body: some View {
        let _ = accentColor // force SwiftUI re-render on accent change
        ZStack {
            // Full-screen map
            RoutePlannerMap(
                origin: model.start?.coordinate,
                destination: model.target?.coordinate,
                destinationName: model.target?.name ?? "",
                waypoints: model.waypoints,
                polyline: model.route?.encodedPolyline,
                isLineOld: model.isLineOld,
                edges: RoutePlannerMap.edges(cardHeight: cardHeight, isLandscape: isLandscape),
                onTapMap: { model.addWaypoint($0) },
                mapViewRef: $plannerMapView
            )
            .ignoresSafeArea()

            VStack(spacing: 8) {
                zoom("Zoom in", icon: "plus", by: 0.5)
                zoom("Zoom out", icon: "minus", by: 2)
            }
            .floatingShadow()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            .padding(.trailing, 16)
            .padding(.top, isLandscape ? 64 : 180)

            bottomCard
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)

            // Pinned on its own, so a card taller than a landscape screen can't push Cancel off it.
            VStack {
                HStack {
                    Button("Cancel") { discard(.leaving) }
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
                        discard(.flipping)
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
                            onSaved()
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

            if model.isCalculating, model.route == nil {
                ProgressView()
                    .tint(SteddiTheme.accent)
                    .scaleEffect(x: 1.2, y: 1.2)
                    .frame(width: 56, height: 56)
                    .mapGlassScrim(in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
                    .steddiGlass(in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
            }
        }
        .preferredColorScheme(resolvedColorScheme)
        .task { model.calculate() }
        .interactiveDismissDisabled(!model.waypoints.isEmpty)
        .alert(
            "Discard this route?",
            isPresented: Binding(get: { discarding != nil }, set: { if !$0 { discarding = nil } }),
            presenting: discarding
        ) { action in
            Button("Discard", role: .destructive) { finishDiscarding(action) }
            Button("Keep Planning", role: .cancel) {}
        } message: { _ in
            Text("The points you placed are lost.")
        }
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
                    .opacity(model.isLineOld ? RoutePlannerMap.oldLineOpacity : 1)

                    if let seconds = model.seconds {
                        HStack(spacing: 6) {
                            Image(systemName: "clock")
                                .font(.caption)
                                .foregroundStyle(SteddiTheme.accent)
                            Text(NavigationAttributes.ContentState.duration(minutes: NavigationAttributes.ContentState.minutes(seconds: seconds)))
                                .font(SteddiTheme.mono(16))
                                .foregroundStyle(SteddiTheme.textPrimary)
                            if !model.hasLiveTime {
                                Text("No live traffic")
                                    .font(SteddiTheme.body(12))
                                    .foregroundStyle(SteddiTheme.textSecondary)
                            }
                        }
                        .opacity(model.isCalculating ? RoutePlannerMap.oldLineOpacity : 1)
                    } else if model.isCalculating {
                        ProgressView().controlSize(.small)
                    }

                    Spacer()

                    // Waypoint count
                    if !model.waypoints.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "mappin.and.ellipse")
                                .font(.caption2)
                            Text("\(model.waypoints.count) point\(model.waypoints.count == 1 ? "" : "s")")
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
                Text("Tap the map to add points and shape your route")
                    .font(SteddiTheme.body(13))
                    .foregroundStyle(SteddiTheme.textMuted)
            }

            if model.hasOtherRoutes, model.route != nil {
                Toggle("Make this the starred route", isOn: $saveAsPreferred)
                    .font(SteddiTheme.body(15))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .tint(SteddiTheme.accent)
            }

            // Expandable details
            if showDetails {
                TextField("Route name (optional)", text: $routeName)
                    .font(SteddiTheme.body(15))
                    .padding(10)
                    .background(SteddiTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))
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
        .floatingShadow(rising: true)
    }
}

// MARK: - Route Planner Map

/// Where the planning map goes by itself: to the start when it opens, to the first line when that
/// comes, and nowhere once the driver has moved it.
struct RoutePlannerCamera {
    enum Move {
        case start, line
    }

    var wasMoved = false
    private var ends: Set<String>?
    private var hasOpened = false
    private var hasFitted = false

    /// `ends` are the two places; picking another one starts over, and turning the way around does not.
    mutating func next(ends: Set<String>, hasLine: Bool) -> Move? {
        if ends != self.ends {
            self = RoutePlannerCamera()
            self.ends = ends
        }
        if hasLine {
            guard !hasFitted else { return nil }
            hasFitted = true
            hasOpened = true
            return wasMoved ? nil : .line
        }
        guard !hasOpened else { return nil }
        hasOpened = true
        return .start
    }
}

struct RoutePlannerMap: UIViewRepresentable {
    static let oldLineOpacity = 0.4
    /// A tap this close to a point means the point.
    static let pointTapRadius: CGFloat = 22

    let origin: CLLocationCoordinate2D?
    let destination: CLLocationCoordinate2D?
    let destinationName: String
    let waypoints: [CLLocationCoordinate2D]
    let polyline: String?
    let isLineOld: Bool
    let edges: UIEdgeInsets
    let onTapMap: (CLLocationCoordinate2D) -> Void
    @Binding var mapViewRef: MKMapView?

    /// Room for the buttons above the route and the card below it.
    static func edges(cardHeight: CGFloat, isLandscape: Bool) -> UIEdgeInsets {
        isLandscape
            ? UIEdgeInsets(top: 24, left: 40, bottom: min(cardHeight, 140) + 12, right: 76)
            : UIEdgeInsets(top: 120, left: 40, bottom: min(cardHeight, 320) + 48, right: 40)
    }

    static func isOnPoint(_ tap: CGPoint, points: [CGPoint]) -> Bool {
        points.contains { hypot($0.x - tap.x, $0.y - tap.y) <= pointTapRadius }
    }

    func makeUIView(context: Context) -> MKMapView {
        let mapView = ThemedMapView(frame: .zero)
        mapView.delegate = context.coordinator

        mapView.preferredConfiguration = SteddiTheme.mapConfiguration(traffic: false)

        mapView.showsCompass = false
        mapView.showsScale = false

        mapView.addSingleTap(context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        context.coordinator.mapView = mapView

        DispatchQueue.main.async { mapViewRef = mapView }

        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onTapMap = onTapMap

        mapView.removeOverlays(mapView.overlays)
        let line = polyline.map { PolylineEncoder.decode($0, precision: 6) } ?? []
        var drawn: PlannedLine?
        if line.count >= 2 {
            let overlay = PlannedLine(coordinates: line, count: line.count)
            overlay.isOld = isLineOld
            mapView.addOverlay(overlay, level: .aboveRoads)
            drawn = overlay
        }

        if let origin {
            let ends = Set([origin, destination].compactMap { $0 }.map { "\($0.latitude),\($0.longitude)" })
            switch coordinator.camera.next(ends: ends, hasLine: drawn != nil) {
            case .start:
                mapView.setRegion(
                    MKCoordinateRegion(center: origin, latitudinalMeters: 5000, longitudinalMeters: 5000),
                    animated: false
                )
            case .line:
                if let drawn { mapView.setVisibleMapRect(drawn.boundingMapRect, edgePadding: edges, animated: false) }
            case nil:
                break
            }
        }

        coordinator.showEnd(at: destination, name: destinationName)
        mapView.removeAnnotations(mapView.annotations.filter { $0 is WaypointAnnotation })
        for (index, coordinate) in waypoints.enumerated() {
            let annotation = WaypointAnnotation()
            annotation.coordinate = coordinate
            annotation.title = "Point \(index + 1)"
            annotation.number = index + 1
            mapView.addAnnotation(annotation)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    class WaypointAnnotation: MKPointAnnotation {
        var number = 0
    }

    private final class PlannedLine: MKPolyline {
        var isOld = false
    }

    class Coordinator: NSObject, MKMapViewDelegate {
        weak var mapView: MKMapView?
        var onTapMap: ((CLLocationCoordinate2D) -> Void)?
        var camera = RoutePlannerCamera()
        private let end = MKPointAnnotation()

        func showEnd(at coordinate: CLLocationCoordinate2D?, name: String) {
            guard let mapView else { return }
            guard let coordinate else {
                mapView.removeAnnotation(end)
                return
            }
            if end.title != name { end.title = name }
            if end.coordinate.latitude != coordinate.latitude || end.coordinate.longitude != coordinate.longitude {
                end.coordinate = coordinate
            }
            if !mapView.annotations.contains(where: { $0 === end }) { mapView.addAnnotation(end) }
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let mapView, gesture.state == .ended else { return }
            let point = gesture.location(in: mapView)
            let placed = mapView.annotations.filter { $0 is WaypointAnnotation }
                .map { mapView.convert($0.coordinate, toPointTo: mapView) }
            guard !RoutePlannerMap.isOnPoint(point, points: placed) else { return }
            onTapMap?(mapView.convert(point, toCoordinateFrom: mapView))
        }

        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            let touches = mapView.subviews.first?.gestureRecognizers ?? []
            if touches.contains(where: { [.began, .changed, .ended].contains($0.state) }) { camera.wasMoved = true }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let line = overlay as? PlannedLine else { return MKOverlayRenderer(overlay: overlay) }
            let renderer = MKPolylineRenderer(polyline: line)
            renderer.strokeColor = RouteLook.line(onDarkMap: mapView.isDark)
            renderer.lineWidth = 6
            renderer.lineCap = .round
            renderer.lineJoin = .round
            renderer.alpha = CGFloat(line.isOld ? RoutePlannerMap.oldLineOpacity : 1)
            return renderer
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let waypoint = annotation as? WaypointAnnotation else {
                guard annotation === end else { return nil }
                let marker = mapView.dequeueReusableAnnotationView(withIdentifier: "EndPin") as? MKMarkerAnnotationView
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: "EndPin")
                marker.annotation = annotation
                marker.markerTintColor = SteddiTheme.accentUIColor
                marker.glyphTintColor = SteddiTheme.onAccentRGB.uiColor
                marker.glyphImage = UIImage(systemName: "flag.checkered")
                marker.titleVisibility = .visible
                marker.displayPriority = .required
                return marker
            }
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: "WaypointPin")
                ?? MKAnnotationView(annotation: waypoint, reuseIdentifier: "WaypointPin")
            view.annotation = waypoint
            view.image = NumberedPin.image(waypoint.number)
            view.centerOffset = .zero
            return view
        }
    }
}
