import SwiftUI
import SwiftData
import MapKit
import CoreLocation

struct PostArrivalSheet: View {
    let recordedPoints: [GPSPoint]
    let commute: Commute?
    let direction: CommuteDirection?
    let onEditRoute: () -> Void
    var drive: DriveRecord? = nil
    /// Ignored: a route is only ever built from the driver's own points.
    var preMatchedPolyline: String? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx = ThemeModeEx.dynamic.rawValue

    @State private var phase: Phase = .matching
    @State private var matcher = MapMatchingService(roads: RoadAheadCache.shared)
    @State private var saveFailed = false
    @State private var lineToConfirm: MatchedRoute?
    @State private var routeName = ""
    /// Drives the staggered fade-in of the review state's rows.
    @State private var reviewAppeared = false

    // Road-condition report step (optional, skippable, never nags).
    @State private var reportSectionExpanded = false
    @State private var selectedConditionKind: RoadConditionKind?
    @State private var pinnedConditionCoordinate: CLLocationCoordinate2D?

    var body: some View {
        let _ = accentColor // force SwiftUI re-render on accent change
        NavigationStack {
            VStack(spacing: 0) {
                switch phase {
                case .matching: matchingState
                case .review(let matched): reviewState(matched)
                case .failed(let problem): errorState(problem)
                }
            }
            .background(SteddiTheme.surfacePrimary)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Discard") { dismiss() }
                        .foregroundStyle(SteddiTheme.textMuted)
                }
            }
        }
        .preferredColorScheme(resolvedColorScheme)
        .task { await matchTrace() }
        .alert(
            "Is this line right?",
            isPresented: Binding(get: { lineToConfirm != nil }, set: { if !$0 { lineToConfirm = nil } }),
            presenting: lineToConfirm
        ) { matched in
            Button("Yes, use it") { saveRoute(matched, lineConfirmed: true) }
            Button("Let me look again", role: .cancel) {}
        } message: { matched in
            Text((matched.coverageNote ?? "") + " Steddi will guide you along it on this commute.")
        }
        .alert("Couldn't save the route", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Nothing was lost. Try saving again.")
        }
    }

    private enum Phase {
        case matching
        case review(MatchedRoute)
        case failed(RecordedRouteProblem)
    }

    private var trimmedPoints: [GPSPoint] {
        CommuteRouteCheck.trimmed(
            recordedPoints,
            target: direction.flatMap { commute?.targetPlace(for: $0) }?.coordinate
        )
    }

    /// Routes already saved for this commute and direction, which settle a tie between two roads.
    private var plannedLines: [[CLLocationCoordinate2D]] {
        guard let commute, let direction else { return [] }
        return commute.orderedRoutes(for: direction).map { PolylineEncoder.decode($0.encodedPolyline, precision: 6) }
    }

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    // MARK: - Loading State

    private var matchingState: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
                .tint(SteddiTheme.accent)
                .scaleEffect(x: 1.5, y: 1.5)
            Text("Building your route")
                .font(SteddiTheme.heading(16))
                .foregroundStyle(SteddiTheme.textPrimary)
            Text("Following the roads you drove")
                .font(SteddiTheme.body(14))
                .foregroundStyle(SteddiTheme.textMuted)
            Spacer()
        }
    }

    // MARK: - Review State (matched route)

    private func reviewState(_ matched: MatchedRoute) -> some View {
        ScrollView {
            VStack(spacing: 0) {
            RoutePreviewMap(
                coordinates: matched.coordinates,
                pinnedCoordinate: selectedConditionKind == nil ? nil : pinnedConditionCoordinate,
                pinIcon: selectedConditionKind?.icon,
                allowsTapToPin: selectedConditionKind != nil,
                onTap: { coordinate in pinnedConditionCoordinate = coordinate }
            )
                .frame(maxWidth: .infinity)
                .frame(height: 300)
                .clipShape(RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium))
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .opacity(reviewAppeared ? 1 : 0)
                .animation(TransitionKit.cardStagger(index: 0), value: reviewAppeared)

            // Stats — fades in after the map.
            HStack(spacing: 24) {
                HStack(spacing: 6) {
                    Image(systemName: "road.lanes")
                        .font(.caption)
                        .foregroundStyle(SteddiTheme.accent)
                    Text(MeasurementUnit.current.formatDistance(meters: matched.distanceMeters))
                        .font(SteddiTheme.mono(16))
                        .foregroundStyle(SteddiTheme.textPrimary)
                }
                .opacity(reviewAppeared ? 1 : 0)
                .animation(TransitionKit.cardStagger(index: 1), value: reviewAppeared)

                if let commuteName = commute?.name {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.swap")
                            .font(.caption)
                            .foregroundStyle(SteddiTheme.accent)
                        Text(commuteName)
                            .font(SteddiTheme.body(14))
                            .foregroundStyle(SteddiTheme.textSecondary)
                    }
                    .opacity(reviewAppeared ? 1 : 0)
                    .animation(TransitionKit.cardStagger(index: 2), value: reviewAppeared)
                }

                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            if let note = matched.coverageNote {
                Text(note)
                    .font(SteddiTheme.body(13))
                    .foregroundStyle(SteddiTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
            }

            TextField("Route name (optional)", text: $routeName)
                .font(SteddiTheme.body(15))
                .padding(12)
                .background(SteddiTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .opacity(reviewAppeared ? 1 : 0)
                .animation(TransitionKit.cardStagger(index: 3), value: reviewAppeared)

            conditionReportSection
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 12)
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                Button {
                    if matched.needsConfirmation {
                        lineToConfirm = matched
                    } else {
                        saveRoute(matched, lineConfirmed: false)
                    }
                } label: {
                    Text("Looks good — save it")
                        .font(SteddiTheme.heading(16))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.steddiPrimary)

                Button {
                    dismiss()
                    // Small delay so sheet dismisses before presenting planner
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        onEditRoute()
                    }
                } label: {
                    Text("Not quite — let me plan it")
                        .font(SteddiTheme.body(15))
                        .foregroundStyle(SteddiTheme.textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 20)
            .background(SteddiTheme.surfacePrimary)
            .opacity(reviewAppeared ? 1 : 0)
            .animation(TransitionKit.cardStagger(index: 4), value: reviewAppeared)
        }
        .onAppear {
            if SteddiMotion.shouldAnimate {
                reviewAppeared = true
            } else {
                var txn = Transaction()
                txn.disablesAnimations = true
                withTransaction(txn) { reviewAppeared = true }
            }
        }
    }

    // MARK: - Condition Report Step

    private var conditionReportSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    reportSectionExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.bubble")
                        .font(.caption)
                        .foregroundStyle(SteddiTheme.accent)
                    Text("Anything to report about this drive?")
                        .font(SteddiTheme.body(14))
                        .foregroundStyle(SteddiTheme.textSecondary)
                    Spacer()
                    Image(systemName: reportSectionExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(SteddiTheme.textMuted)
                }
            }

            if reportSectionExpanded {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 96), spacing: 8)],
                    spacing: 8
                ) {
                    ForEach(RoadConditionKind.allCases) { kind in
                        conditionChip(kind)
                    }
                }
                .padding(.top, 12)

                if selectedConditionKind != nil {
                    Text(pinnedConditionCoordinate == nil
                         ? "Tap the map to pin the spot (optional)"
                         : "Pinned — tap again to adjust")
                        .font(SteddiTheme.body(12))
                        .foregroundStyle(SteddiTheme.textMuted)
                        .padding(.top, 8)
                }
            }
        }
    }

    private func conditionChip(_ kind: RoadConditionKind) -> some View {
        let isSelected = selectedConditionKind == kind
        return Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                if isSelected {
                    selectedConditionKind = nil
                    pinnedConditionCoordinate = nil
                } else {
                    selectedConditionKind = kind
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: kind.icon)
                    .font(.caption)
                Text(kind.displayName)
                    .font(SteddiTheme.body(13))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
            .foregroundStyle(isSelected ? kind.selectedChipForeground : SteddiTheme.textSecondary)
            .background(
                isSelected ? kind.selectedChipFill : SteddiTheme.surfaceSecondary,
                in: RoundedRectangle(cornerRadius: 10)
            )
        }
    }

    // MARK: - Error State

    private func errorState(_ problem: RecordedRouteProblem) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40))
                .foregroundStyle(SteddiTheme.warmRed)
            Text(problem.title)
                .font(SteddiTheme.heading(16))
                .foregroundStyle(SteddiTheme.textPrimary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Text(problem.detail)
                .font(SteddiTheme.body(14))
                .foregroundStyle(SteddiTheme.textMuted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()

            VStack(spacing: 10) {
                if problem.canRetry {
                    Button {
                        Task { await matchTrace() }
                    } label: {
                        Text("Try again")
                            .font(SteddiTheme.heading(16))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.steddiPrimary)
                }

                Button {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        onEditRoute()
                    }
                } label: {
                    Text("Plan it on the map")
                        .font(SteddiTheme.body(15))
                        .foregroundStyle(SteddiTheme.textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }

                Button("Discard") { dismiss() }
                    .font(SteddiTheme.body(15))
                    .foregroundStyle(SteddiTheme.textMuted)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 20)
        }
    }

    // MARK: - Map Matching

    private func matchTrace() async {
        phase = .matching
        let points = trimmedPoints
        if let problem = RecordedRouteProblem(points: points, commute: commute, direction: direction) {
            phase = .failed(problem)
            return
        }
        do {
            phase = .review(try await matcher.matchTrace(
                points, hints: plannedLines, evidence: DriveTraceStore.shared.evidence(for: points)
            ))
        } catch is CancellationError {
            return
        } catch {
            phase = .failed(RecordedRouteProblem(error))
        }
    }

    // MARK: - Save Route

    private func saveRoute(_ matched: MatchedRoute, lineConfirmed: Bool) {
        let route: Route
        do {
            route = try RecordedRouteSaver.save(
                matched,
                points: recordedPoints,
                commute: commute,
                direction: direction,
                name: routeName.isEmpty ? nil : routeName,
                drive: drive,
                lineConfirmed: lineConfirmed,
                in: modelContext
            )
        } catch let refused as RecordedRouteSaver.Refused {
            phase = .failed(.incomplete(refused.verdict))
            return
        } catch {
            saveFailed = true
            return
        }

        if let kind = selectedConditionKind {
            let coordinate = pinnedConditionCoordinate
                ?? Self.midpoint(of: matched.coordinates)
                ?? matched.coordinates.first
            if let coordinate {
                let condition = RoadCondition(kind: kind, coordinate: coordinate, route: route)
                modelContext.insert(condition)
                if route.roadConditions == nil { route.roadConditions = [] }
                route.roadConditions?.append(condition)
                try? modelContext.save()
            }
        }

        dismiss()
    }

    private static func midpoint(of coordinates: [CLLocationCoordinate2D]) -> CLLocationCoordinate2D? {
        guard !coordinates.isEmpty else { return nil }
        return coordinates[coordinates.count / 2]
    }
}

extension PostArrivalSheet {
    /// Offers a drive from history as the commute's route.
    init(drive: DriveRecord, onEditRoute: @escaping () -> Void) {
        let points = drive.rawGPSPoints
        let commute = drive.associatedCommute
        self.init(
            recordedPoints: points,
            commute: commute,
            direction: commute.flatMap { CommuteRouteCheck.likelyDirection(of: points, commute: $0) },
            onEditRoute: onEditRoute,
            drive: drive
        )
    }
}

// MARK: - Route Preview Map (read-only)

private struct RoutePreviewMap: UIViewRepresentable {
    let coordinates: [CLLocationCoordinate2D]
    /// Pin to render for a reported condition, if any.
    var pinnedCoordinate: CLLocationCoordinate2D? = nil
    /// SF Symbol shown on the pin glyph.
    var pinIcon: String? = nil
    /// When true a tap on the map drops/moves the condition pin.
    var allowsTapToPin: Bool = false
    var onTap: ((CLLocationCoordinate2D) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap) }

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
        mapView.overrideUserInterfaceStyle = SteddiTheme.currentThemeMode.mapInterfaceStyle
        mapView.delegate = context.coordinator

        mapView.preferredConfiguration = SteddiTheme.mapConfiguration(traffic: false)

        mapView.showsCompass = false
        mapView.showsScale = false
        mapView.isScrollEnabled = false
        mapView.isZoomEnabled = false
        mapView.isRotateEnabled = false
        mapView.isPitchEnabled = false

        // Tap-to-pin recognizer; enabled/disabled in updateUIView per state.
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        context.coordinator.mapView = mapView
        context.coordinator.tapRecognizer = tap
        mapView.addGestureRecognizer(tap)

        // Add route immediately if we have coordinates
        if !coordinates.isEmpty {
            let polyline = MKPolyline(coordinates: coordinates, count: coordinates.count)
            mapView.addOverlay(polyline, level: .aboveRoads)
            // Fit to route after layout
            DispatchQueue.main.async {
                mapView.setVisibleMapRect(
                    polyline.boundingMapRect,
                    edgePadding: UIEdgeInsets(top: 40, left: 40, bottom: 40, right: 40),
                    animated: false
                )
            }
        }

        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.tapRecognizer?.isEnabled = allowsTapToPin

        // Draw the route once.
        if !coordinates.isEmpty, !context.coordinator.didAddRoute {
            context.coordinator.didAddRoute = true
            let polyline = MKPolyline(coordinates: coordinates, count: coordinates.count)
            mapView.addOverlay(polyline, level: .aboveRoads)
            mapView.setVisibleMapRect(
                polyline.boundingMapRect,
                edgePadding: UIEdgeInsets(top: 40, left: 40, bottom: 40, right: 40),
                animated: false
            )
        }

        // Sync the condition pin annotation with current state.
        syncPin(on: mapView, context: context)
    }

    private func syncPin(on mapView: MKMapView, context: Context) {
        let existing = mapView.annotations.compactMap { $0 as? ConditionPinAnnotation }
        guard let pinnedCoordinate else {
            mapView.removeAnnotations(existing)
            return
        }
        // Reuse the existing annotation, just move it, to avoid a flash.
        if let annotation = existing.first {
            if annotation.coordinate.latitude != pinnedCoordinate.latitude
                || annotation.coordinate.longitude != pinnedCoordinate.longitude {
                annotation.coordinate = pinnedCoordinate
            }
            annotation.iconName = pinIcon
            mapView.removeAnnotations(Array(existing.dropFirst()))
        } else {
            let annotation = ConditionPinAnnotation()
            annotation.coordinate = pinnedCoordinate
            annotation.iconName = pinIcon
            mapView.addAnnotation(annotation)
        }
    }

    final class ConditionPinAnnotation: NSObject, MKAnnotation {
        @objc dynamic var coordinate = CLLocationCoordinate2D()
        var iconName: String?
    }

    class Coordinator: NSObject, MKMapViewDelegate {
        var didAddRoute = false
        weak var mapView: MKMapView?
        weak var tapRecognizer: UITapGestureRecognizer?
        var onTap: ((CLLocationCoordinate2D) -> Void)?

        init(onTap: ((CLLocationCoordinate2D) -> Void)?) {
            self.onTap = onTap
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard let mapView else { return }
            let point = recognizer.location(in: mapView)
            let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
            onTap?(coordinate)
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
            guard let pin = annotation as? ConditionPinAnnotation else { return nil }
            let id = "conditionPin"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView
                ?? MKMarkerAnnotationView(annotation: pin, reuseIdentifier: id)
            view.annotation = pin
            view.markerTintColor = UIColor(red: 0.91, green: 0.30, blue: 0.24, alpha: 1.0) // SteddiTheme.warmRed
            view.glyphImage = pin.iconName.flatMap { UIImage(systemName: $0) }
            return view
        }
    }
}
