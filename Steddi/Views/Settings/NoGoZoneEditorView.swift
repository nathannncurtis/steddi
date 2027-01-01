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
    @Query private var savedRoutes: [Route]

    /// The saved zone being changed; nil for a new one.
    private let zone: NoGoZone?

    @State private var draft: ZoneDraft
    @State private var name: String
    /// The name taken from a road search, which gives way to the next one.
    @State private var roadSearchName: String?
    @State private var snapTask: Task<Void, Never>?
    @State private var isSnapping = false
    @State private var problem: DrawProblem?
    @State private var coveredRoutes: String?
    @State private var asksBeforeLeaving = false
    @State private var cardHeight: CGFloat = 0
    @FocusState private var focus: Field?

    private enum Field { case search, name, road, from, to }

    private struct DrawProblem {
        let message: String
        /// Set when only the connection failed, so the same request can work.
        var retry: (() -> Void)?
    }

    @State private var roadName = ""
    @State private var roadStart = ""
    @State private var roadEnd = ""

    // Time window
    @State private var hasTimeWindow: Bool
    @State private var selectedDays: Set<Int>
    @State private var startHour: Int
    @State private var endHour: Int

    // Map + search
    @State private var mapViewRef: MKMapView?
    @State private var startCoordinate: CLLocationCoordinate2D?
    @State private var hasChosenPlace: Bool
    @State private var showSearch = false
    @State private var searchQuery = ""
    @State private var search = PlaceSearch()

    private var searchResults: [GeocodingResult] { search.results }
    private let drawingService = ZoneDrawingService()

    init(editing zone: NoGoZone? = nil) {
        self.zone = zone
        let hours = zone?.timeWindow ?? TimeWindow(daysOfWeek: [2, 3, 4, 5, 6], startHour: 7, endHour: 18)
        _draft = State(initialValue: zone.map { ZoneDraft(editing: $0.geometry) } ?? ZoneDraft())
        _name = State(initialValue: zone?.name ?? "")
        _hasTimeWindow = State(initialValue: zone?.timeWindow != nil)
        _selectedDays = State(initialValue: hours.daysOfWeek)
        _startHour = State(initialValue: hours.startHour)
        _endHour = State(initialValue: hours.endHour)
        _hasChosenPlace = State(initialValue: zone != nil)
    }

    var body: some View {
        let _ = accentColor // force re-render on accent change
        ZStack {
            NoGoZoneMapV2(
                previewGeometry: draft.preview,
                savedZones: savedZones.filter { $0.id != zone?.id }.map(\.geometry),
                mode: draft.mode,
                inProgressPoints: draft.taps,
                stroke: draft.stroke,
                strokeFailed: draft.strokeFailed,
                startCoordinate: startCoordinate,
                openingGeometry: zone?.geometry,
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
                Spacer(minLength: 0)
                if isSnapping { snappingIndicator }
                if let problem { problemBanner(problem) }
                // Its rows can outgrow a phone on its side; they scroll, so Cancel and Save stay put.
                bottomControlCard
                    .layoutPriority(1)
            }
        }
        .preferredColorScheme(resolvedColorScheme)
        .interactiveDismissDisabled(draft.keepsEditorOpen)
        .onAppear { startCoordinate = locationService.currentLocation?.coordinate }
        .onDisappear { snapTask?.cancel() }
        .task(id: ZoneOnRoutes.Question(geometry: draft.geometry, window: timeWindow)) { await findCoveredRoutes() }
        .confirmationDialog("Leave without saving?", isPresented: $asksBeforeLeaving, titleVisibility: .visible) {
            Button("Discard Drawing", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        }
    }

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    // MARK: - Top bar

    private var topBar: some View {
        HStack {
            Button("Cancel") {
                if draft.hasChanges { asksBeforeLeaving = true } else { dismiss() }
            }
                .font(.body.weight(.medium))
                .foregroundStyle(SteddiTheme.textPrimary)
                .padding(10)
                .mapGlassScrim(in: Capsule())
                .steddiGlass(interactive: true, in: Capsule())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Capsule())

            Spacer()

            Button {
                showSearch.toggle()
                focus = showSearch ? .search : nil
            } label: {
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
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Mode picker

    private var modePickerBar: some View {
        HStack(spacing: 8) {
            modeButton(.circlePin, "Pin", "location.circle.fill")
            modeButton(.dotToDot, "Points", "mappin.and.ellipse")
            modeButton(.freehandDraw, "Draw", "pencil")
            modeButton(.polygonDraw, "Shape", "pentagon.fill")
            modeButton(.namedRoad, "Road", "signpost.right.fill")
        }
        .padding(10)
        .mapGlassScrim(in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
        .steddiGlass(in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func modeButton(_ mode: ZoneEditorMode, _ title: String, _ symbol: String) -> some View {
        Button {
            problem = nil
            focus = nil
            draft.select(mode)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 16))
                Text(title)
            }
        }
        .buttonStyle(ModeButtonStyle(isSelected: draft.mode == mode))
        .accessibilityAddTraits(draft.mode == mode ? .isSelected : [])
    }

    // MARK: - Bottom card

    /// Top-rounded shape shared by the bottom card's glass surface and its clip.
    private var bottomCardShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: SteddiTheme.radiusLarge, topTrailingRadius: SteddiTheme.radiusLarge)
    }

    private var bottomControlCard: some View {
        ScrollView {
            cardRows
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: cardHeight)
        .mapGlassScrim(in: bottomCardShape)
        .steddiGlass(in: bottomCardShape)
        .clipShape(bottomCardShape)
        .floatingShadow(rising: true)
    }

    private var cardRows: some View {
        VStack(spacing: 14) {
            Text(modeHint)
                .font(SteddiTheme.body(13))
                .foregroundStyle(SteddiTheme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let coveredRoutes {
                Label(coveredRoutes, systemImage: "exclamationmark.triangle.fill")
                    .font(SteddiTheme.body(13))
                    .foregroundStyle(SteddiTheme.warmRedText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if draft.showsRadius {
                radiusSlider
            }

            if draft.mode == .namedRoad {
                namedRoadInputs
            } else {
                TextField("Zone name (optional)", text: $name)
                    .focused($focus, equals: .name)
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
    }

    private var radiusSlider: some View {
        VStack(spacing: 6) {
            HStack {
                Text("Radius").font(SteddiTheme.body(15)).foregroundStyle(SteddiTheme.textPrimary)
                Spacer()
                Text(MeasurementUnit.current.formatManeuverDistance(meters: draft.radiusMeters))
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
                .focused($focus, equals: .road)
                .font(SteddiTheme.body(15))
                .padding(10)
                .background(SteddiTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))
            HStack(spacing: 10) {
                TextField("From (e.g. 'Main St')", text: $roadStart)
                    .focused($focus, equals: .from)
                    .font(SteddiTheme.body(14))
                    .padding(10)
                    .background(SteddiTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))
                TextField("To (e.g. 'Route 17')", text: $roadEnd)
                    .focused($focus, equals: .to)
                    .font(SteddiTheme.body(14))
                    .padding(10)
                    .background(SteddiTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))
            }
            Button {
                resolveNamedRoad()
            } label: {
                Text("Find road")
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
                Text("Only at certain hours")
                    .font(SteddiTheme.body(15))
                    .foregroundStyle(SteddiTheme.textPrimary)
                Spacer()
                Toggle("Only at certain hours", isOn: $hasTimeWindow)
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
            actionButton("Undo", isEnabled: draft.canUndo) {
                cancelSnap()
                findRoad(for: draft.undo())
            }
            actionButton("Clear", isEnabled: !draft.isEmpty) {
                cancelSnap()
                draft.clear()
            }
        }
    }

    private func actionButton(
        _ title: String, isEnabled: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(SteddiTheme.body(15).weight(.medium))
                .foregroundStyle(isEnabled ? SteddiTheme.textPrimary : SteddiTheme.textMuted)
                .frame(maxWidth: .infinity, minHeight: SteddiTheme.mainButtonHeight)
                .background(SteddiTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))
        }
        .disabled(!isEnabled)
    }

    private var snappingIndicator: some View {
        HStack(spacing: 8) {
            ProgressView().tint(SteddiTheme.accent)
            Text("Finding the road…")
                .font(SteddiTheme.body(13))
                .foregroundStyle(SteddiTheme.textPrimary)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .mapGlassScrim(in: Capsule())
        .steddiGlass(in: Capsule())
        .padding(.bottom, 8)
    }

    private func problemBanner(_ problem: DrawProblem) -> some View {
        HStack(spacing: 12) {
            Text(problem.message)
                .font(SteddiTheme.body(13))
                .foregroundStyle(SteddiTheme.warmRedText)
            if let retry = problem.retry {
                Button("Try Again", action: retry)
                    .font(SteddiTheme.body(13).weight(.semibold))
                    .foregroundStyle(SteddiTheme.accent)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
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
                TextField("Search for a place or address", text: $searchQuery)
                    .focused($focus, equals: .search)
                    .font(SteddiTheme.body(15))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .autocorrectionDisabled()
                    .onChange(of: searchQuery) { _, newValue in
                        search.search(newValue, near: placeInView) {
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
        case .polygonDraw: return "Tap the corners of an area. Three are enough."
        case .namedRoad: return "Name a road and two cross streets to avoid that stretch."
        }
    }

    /// Where the map is looking, which is where the next zone goes.
    private var placeInView: CLLocationCoordinate2D? {
        mapViewRef?.centerCoordinate ?? locationService.currentLocation?.coordinate
    }

    private var timeWindow: TimeWindow? {
        hasTimeWindow ? TimeWindow(daysOfWeek: selectedDays, startHour: startHour, endHour: endHour) : nil
    }

    private var canSave: Bool { draft.canSave(timeWindow: timeWindow) }

    // MARK: - Drawing

    private func handleMapTap(_ coordinate: CLLocationCoordinate2D, metersPerPoint: Double) {
        // With the keyboard up, a tap beside it is meant to put it away.
        guard focus == nil else {
            focus = nil
            return
        }
        hasChosenPlace = true
        cancelSnap()
        dropRoadSearchName()
        findRoad(for: draft.tap(coordinate, metersPerPoint: metersPerPoint))
    }

    private func findRoad(for result: ZoneDraft.TapResult) {
        guard case .needsRoute(let points) = result else { return }
        snap(retry: { findRoad(for: result) }) { try await drawingService.dotToDotCorridor(waypoints: points) }
    }

    private func handleDrawStroke(_ path: [CLLocationCoordinate2D]) {
        guard draft.mode == .freehandDraw else { return }
        hasChosenPlace = true
        cancelSnap()
        dropRoadSearchName()
        draft.findRoad(under: path)
        snap(retry: { handleDrawStroke(path) }) { try await drawingService.snapFreehandStroke(path) }
    }

    private func resolveNamedRoad() {
        focus = nil
        cancelSnap()
        draft.findRoad()
        let road = roadName, from = roadStart, to = roadEnd
        let proximity = placeInView
        snap(retry: resolveNamedRoad) {
            try await drawingService.namedRoadCorridor(
                roadName: road, startLocation: from, endLocation: to, proximity: proximity
            )
        } then: { geometry in
            if name.isEmpty || name == roadSearchName {
                name = "\(road), \(from) to \(to)"
                roadSearchName = name
            }
            if case .corridor(let polyline, _) = geometry {
                frameCoordinates(PolylineEncoder.decode(polyline, precision: 6))
            }
        }
    }

    /// The road's name does not belong to what is drawn after it.
    private func dropRoadSearchName() {
        if let roadSearchName, name == roadSearchName { name = "" }
        roadSearchName = nil
    }

    private func snap(
        retry: @escaping () -> Void,
        _ lookUp: @escaping () async throws -> ZoneGeometry,
        then finish: @escaping (ZoneGeometry) -> Void = { _ in }
    ) {
        problem = nil
        isSnapping = true
        let revision = draft.revision
        snapTask = Task {
            do {
                let geometry = try await lookUp()
                guard draft.accept(geometry, for: revision) else { return }
                isSnapping = false
                finish(geometry)
            } catch {
                guard !Task.isCancelled, draft.roadNotFound(for: revision) else { return }
                isSnapping = false
                if let reason = (error as? ZoneDrawingError)?.errorDescription {
                    problem = DrawProblem(message: reason)
                } else {
                    problem = DrawProblem(
                        message: "Couldn't reach the road service. Check your connection.", retry: retry
                    )
                }
            }
        }
    }

    private func cancelSnap() {
        snapTask?.cancel()
        snapTask = nil
        isSnapping = false
        problem = nil
    }

    // MARK: - Saved routes

    private func findCoveredRoutes() async {
        guard let geometry = draft.geometry else {
            coveredRoutes = nil
            return
        }
        // The radius slider passes through many sizes on its way to one.
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        let routes = savedRoutes.map { ZoneOnRoutes.SavedRoute($0) }
        let snapshot = ZoneSnapshot(id: zone?.id ?? UUID(), name: nil, geometry: geometry, timeWindow: timeWindow)
        let found = await Task.detached { ZoneOnRoutes.message(for: snapshot, on: routes) }.value
        if !Task.isCancelled { coveredRoutes = found }
    }

    // MARK: - Save

    private func saveZone() {
        guard let geometry = draft.geometry, canSave else { return }
        let label = name.isEmpty ? nil : name
        if let zone {
            zone.geometry = geometry
            zone.name = label
            zone.timeWindow = timeWindow
        } else {
            modelContext.insert(NoGoZone(geometry: geometry, name: label, timeWindow: timeWindow))
        }
        do {
            try modelContext.save()
            dismiss()
        } catch {
            modelContext.rollback()
            problem = DrawProblem(message: "Couldn't save this zone. Try again.")
        }
    }

    // MARK: - Search helpers

    private func selectSearchResult(_ result: GeocodingResult) {
        hasChosenPlace = true
        showSearch = false
        searchQuery = ""
        search.clear()
        if draft.mode == .circlePin {
            cancelSnap()
            dropRoadSearchName()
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
