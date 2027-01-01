import SwiftUI
import SwiftData
import MapKit
import CoreLocation

/// Makes a no-go zone from a pin, tapped points, a drawn line, a shape or a road name.
struct NoGoZoneEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(LocationService.self) private var locationService
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue

    @Query private var savedZones: [NoGoZone]

    @State private var draft = ZoneDraft()
    @State private var name = ""
    @State private var snapTask: Task<Void, Never>?
    @State private var isSnapping = false
    @State private var drawError: String?

    @State private var roadName = ""
    @State private var roadStart = ""
    @State private var roadEnd = ""

    // Time window
    @State private var hasTimeWindow = false
    @State private var selectedDays: Set<Int> = [2, 3, 4, 5, 6]  // Mon–Fri
    @State private var startHour = 7
    @State private var endHour = 18

    // Map + search
    @State private var mapViewRef: MKMapView?
    @State private var startCoordinate: CLLocationCoordinate2D?
    @State private var hasChosenPlace = false
    @State private var showSearch = false
    @State private var searchQuery = ""
    @State private var search = PlaceSearch()

    private var searchResults: [GeocodingResult] { search.results }
    private let drawingService = ZoneDrawingService()

    var body: some View {
        let _ = accentColor // force re-render on accent change
        ZStack {
            NoGoZoneMapV2(
                previewGeometry: draft.preview,
                savedZones: savedZones.map(\.geometry),
                mode: draft.mode,
                inProgressPoints: guidePoints,
                startCoordinate: startCoordinate,
                followsFirstFix: !hasChosenPlace,
                onTapMap: handleMapTap,
                onDrawStroke: handleDrawStroke,
                mapViewRef: $mapViewRef
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                modePickerBar
                if showSearch { searchOverlay }
                Spacer()
                if isSnapping { snappingIndicator }
                if let drawError { errorBanner(drawError) }
                bottomControlCard
            }
        }
        .preferredColorScheme(resolvedColorScheme)
        .interactiveDismissDisabled(draft.keepsEditorOpen)
        .onAppear { startCoordinate = locationService.currentLocation?.coordinate }
        .onDisappear { snapTask?.cancel() }
    }

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    // MARK: - Top bar

    private var topBar: some View {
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

            Button { showSearch.toggle() } label: {
                Image(systemName: "magnifyingglass")
                    .font(.body.weight(.medium))
                    .foregroundStyle(SteddiTheme.accent)
                    .padding(10)
                    .mapGlassScrim(in: Circle())
                    .steddiGlass(interactive: true, in: Circle())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Circle())
            }

            Spacer()

            Button("Save") { saveZone() }
                .font(.body.weight(.semibold))
                .foregroundStyle(canSave ? SteddiTheme.accent : SteddiTheme.textMuted)
                .padding(10)
                .mapGlassScrim(in: Capsule())
                .steddiGlass(interactive: true, in: Capsule())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Capsule())
                .disabled(!canSave)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    // MARK: - Mode picker

    private var modePickerBar: some View {
        HStack(spacing: 8) {
            modeButton(.circlePin, "Pin", "location.circle.fill")
            modeButton(.dotToDot, "Route", "mappin.and.ellipse")
            modeButton(.freehandDraw, "Draw", "pencil")
            modeButton(.polygonDraw, "Shape", "pentagon.fill")
            modeButton(.namedRoad, "Road", "signpost.right.fill")
        }
        .padding(10)
        .mapGlassScrim(in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
        .steddiGlass(in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    private func modeButton(_ mode: ZoneEditorMode, _ title: String, _ symbol: String) -> some View {
        Button {
            cancelSnap()
            if draft.mode == .namedRoad, mode != .namedRoad { name = "" }
            draft.select(mode)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 16))
                Text(title)
            }
        }
        .buttonStyle(ModeButtonStyle(isSelected: draft.mode == mode))
    }

    // MARK: - Bottom card

    /// Top-rounded shape shared by the bottom card's glass surface and its clip.
    private var bottomCardShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: SteddiTheme.radiusLarge, topTrailingRadius: SteddiTheme.radiusLarge)
    }

    private var bottomControlCard: some View {
        VStack(spacing: 14) {
            Text(modeHint)
                .font(SteddiTheme.body(13))
                .foregroundStyle(SteddiTheme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            if draft.mode == .circlePin && !draft.taps.isEmpty {
                radiusSlider
            }

            if draft.mode == .namedRoad {
                namedRoadInputs
            } else {
                TextField("Zone name (optional)", text: $name)
                    .font(SteddiTheme.body(15))
                    .padding(10)
                    .background(SteddiTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))
            }

            timeWindowControls

            if draft.mode == .dotToDot || draft.mode == .polygonDraw {
                actionButtons
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .mapGlassScrim(in: bottomCardShape)
        .steddiGlass(in: bottomCardShape)
        .clipShape(bottomCardShape)
        .floatingShadow(rising: true)
    }

    private var radiusSlider: some View {
        VStack(spacing: 6) {
            HStack {
                Text("Radius").font(SteddiTheme.body(15)).foregroundStyle(SteddiTheme.textPrimary)
                Spacer()
                Text(MeasurementUnit.current.formatNavDistance(meters: draft.radiusMeters))
                    .font(SteddiTheme.mono(15))
                    .foregroundStyle(SteddiTheme.textSecondary)
            }
            Slider(value: $draft.radiusMeters, in: 100...2000, step: 50)
                .tint(SteddiTheme.warmRed)
        }
    }

    private var namedRoadInputs: some View {
        VStack(spacing: 10) {
            TextField("Road name (e.g. 'I-87')", text: $roadName)
                .font(SteddiTheme.body(15))
                .padding(10)
                .background(SteddiTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))
            HStack(spacing: 10) {
                TextField("From (e.g. 'Main St')", text: $roadStart)
                    .font(SteddiTheme.body(14))
                    .padding(10)
                    .background(SteddiTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))
                TextField("To (e.g. 'Route 17')", text: $roadEnd)
                    .font(SteddiTheme.body(14))
                    .padding(10)
                    .background(SteddiTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))
            }
            Button {
                resolveNamedRoad()
            } label: {
                Text(isSnapping ? "Finding road…" : "Find road")
                    .font(SteddiTheme.body(15).weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: SteddiTheme.mainButtonHeight)
            }
            .buttonStyle(.steddiPrimary)
            .disabled(roadName.isEmpty || roadStart.isEmpty || roadEnd.isEmpty || isSnapping)
        }
    }

    private var timeWindowControls: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Time window")
                    .font(SteddiTheme.body(15))
                    .foregroundStyle(SteddiTheme.textPrimary)
                Spacer()
                Toggle("", isOn: $hasTimeWindow)
                    .labelsHidden()
                    .tint(SteddiTheme.accent)
            }
            if hasTimeWindow {
                DaysOfWeekPicker(selected: $selectedDays)
                HourRangePicker(start: $startHour, end: $endHour)
                if selectedDays.isEmpty {
                    Text("Pick at least one day.")
                        .font(SteddiTheme.body(12))
                        .foregroundStyle(SteddiTheme.warmRedText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 12) {
            Button {
                cancelSnap()
                draft.clear()
            } label: {
                Text("Clear")
                    .font(SteddiTheme.body(15).weight(.medium))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: SteddiTheme.mainButtonHeight)
                    .background(SteddiTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))
            }
            if draft.mode == .polygonDraw {
                Button {
                    draft.closePolygon()
                } label: {
                    Text("Close shape")
                        .font(SteddiTheme.body(15).weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: SteddiTheme.mainButtonHeight)
                }
                .buttonStyle(.steddiPrimary)
                .disabled(!draft.canClosePolygon)
            }
        }
    }

    private var snappingIndicator: some View {
        HStack(spacing: 8) {
            ProgressView().tint(SteddiTheme.accent)
            Text("Snapping to roads…")
                .font(SteddiTheme.body(13))
                .foregroundStyle(SteddiTheme.textPrimary)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .mapGlassScrim(in: Capsule())
        .steddiGlass(in: Capsule())
        .padding(.bottom, 8)
    }

    private func errorBanner(_ message: String) -> some View {
        Text(message)
            .font(SteddiTheme.body(13))
            .foregroundStyle(SteddiTheme.warmRedText)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .mapGlassScrim(in: Capsule())
            .steddiGlass(in: Capsule())
            .padding(.bottom, 8)
    }

    // MARK: - Search overlay

    private var searchOverlay: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(SteddiTheme.accent)
                TextField("Search a location", text: $searchQuery)
                    .font(SteddiTheme.body(15))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .autocorrectionDisabled()
                    .onChange(of: searchQuery) { _, newValue in
                        search.search(newValue, near: locationService.currentLocation?.coordinate) {
                            PlaceSearch.kept(in: modelContext)
                        }
                    }
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""; search.clear()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(SteddiTheme.textMuted)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }
            }
            .padding(12)
            .mapGlassScrim(in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
            .steddiGlass(in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
            .padding(.horizontal, 16)
            .padding(.top, 8)

            if searchResults.isEmpty, search.status == .searching {
                ProgressView().padding(.top, 8)
            } else if searchResults.isEmpty, let message = search.message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .mapGlassScrim(in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
                    .steddiGlass(in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
            }
            if !searchResults.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        if let message = search.message {
                            Text(message).font(.caption).foregroundStyle(SteddiTheme.textSecondary).padding(.top, 10)
                        }
                        ForEach(searchResults) { result in
                            Button { selectSearchResult(result) } label: {
                                HStack {
                                    Image(systemName: "mappin").foregroundStyle(SteddiTheme.warmRedText).frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(result.name).font(.body).foregroundStyle(SteddiTheme.textPrimary)
                                        if !result.address.isEmpty && result.address != result.name {
                                            Text(result.address).font(.caption).foregroundStyle(SteddiTheme.textSecondary).lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 16).padding(.vertical, 10)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                        }
                    }
                }
                .frame(maxHeight: 200)
                .mapGlassScrim(in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
                .steddiGlass(in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
                .padding(.horizontal, 16)
                .padding(.top, 4)
            }
        }
    }

    // MARK: - Derived

    private var modeHint: String {
        switch draft.mode {
        case .circlePin: return "Tap the map to avoid everything around that spot."
        case .dotToDot: return "Tap along a road to avoid driving that stretch."
        case .freehandDraw: return "Drag along a road to avoid driving that stretch."
        case .polygonDraw: return "Tap the corners of an area, then close the shape."
        case .namedRoad: return "Name a road and two cross streets to avoid that stretch."
        }
    }

    private var guidePoints: [CLLocationCoordinate2D] {
        draft.mode == .dotToDot || draft.mode == .polygonDraw ? draft.taps : []
    }

    private var timeWindow: TimeWindow? {
        hasTimeWindow ? TimeWindow(daysOfWeek: selectedDays, startHour: startHour, endHour: endHour) : nil
    }

    private var canSave: Bool { draft.canSave(timeWindow: timeWindow) }

    // MARK: - Drawing

    private func handleMapTap(_ coordinate: CLLocationCoordinate2D) {
        hasChosenPlace = true
        cancelSnap()
        if case .needsRoute(let points) = draft.tap(coordinate) {
            snap { try await drawingService.dotToDotCorridor(waypoints: points) }
        }
    }

    private func handleDrawStroke(_ path: [CLLocationCoordinate2D]) {
        guard draft.mode == .freehandDraw else { return }
        hasChosenPlace = true
        cancelSnap()
        draft.invalidate()
        snap { try await drawingService.snapFreehandStroke(path) }
    }

    private func resolveNamedRoad() {
        cancelSnap()
        draft.invalidate()
        let road = roadName, from = roadStart, to = roadEnd
        let proximity = locationService.currentLocation?.coordinate
        snap {
            try await drawingService.namedRoadCorridor(
                roadName: road, startLocation: from, endLocation: to, proximity: proximity
            )
        } then: { geometry in
            name = "\(road), \(from) to \(to)"
            if case .corridor(let polyline, _) = geometry {
                frameCoordinates(PolylineEncoder.decode(polyline, precision: 6))
            }
        }
    }

    private func snap(
        _ lookUp: @escaping () async throws -> ZoneGeometry,
        then finish: @escaping (ZoneGeometry) -> Void = { _ in }
    ) {
        isSnapping = true
        let revision = draft.revision
        snapTask = Task {
            do {
                let geometry = try await lookUp()
                guard draft.accept(geometry, for: revision) else { return }
                isSnapping = false
                finish(geometry)
            } catch {
                guard draft.revision == revision, !Task.isCancelled else { return }
                isSnapping = false
                drawError = (error as? ZoneDrawingError)?.errorDescription
                    ?? "Couldn't reach the road service. Check your connection and try again."
            }
        }
    }

    private func cancelSnap() {
        snapTask?.cancel()
        snapTask = nil
        isSnapping = false
        drawError = nil
    }

    // MARK: - Save

    private func saveZone() {
        guard let geometry = draft.geometry, canSave else { return }
        let zone = NoGoZone(geometry: geometry, name: name.isEmpty ? nil : name, timeWindow: timeWindow)
        modelContext.insert(zone)
        do {
            try modelContext.save()
            dismiss()
        } catch {
            modelContext.delete(zone)
            drawError = "Couldn't save this zone. Try again."
        }
    }

    // MARK: - Search helpers

    private func selectSearchResult(_ result: GeocodingResult) {
        hasChosenPlace = true
        showSearch = false
        searchQuery = ""
        search.clear()
        if draft.mode == .circlePin {
            _ = draft.tap(result.coordinate)
        }
        if let mv = mapViewRef {
            mv.setRegion(MKCoordinateRegion(center: result.coordinate, latitudinalMeters: 2000, longitudinalMeters: 2000), animated: true)
        }
    }

    private func frameCoordinates(_ coords: [CLLocationCoordinate2D]) {
        guard let mv = mapViewRef, !coords.isEmpty else { return }
        hasChosenPlace = true
        let rect = coords.reduce(MKMapRect.null) { acc, coord in
            let point = MKMapPoint(coord)
            return acc.union(MKMapRect(x: point.x, y: point.y, width: 0, height: 0))
        }
        mv.setVisibleMapRect(
            rect,
            edgePadding: UIEdgeInsets(top: 120, left: 60, bottom: 240, right: 60),
            animated: true
        )
    }
}
