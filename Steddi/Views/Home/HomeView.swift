import SwiftUI
import SwiftData
import MapKit
import CoreLocation

/// Home's top row in portrait. Setup's last animation lands on its search field.
enum HomeTopBar {
    static let statusBar: CGFloat = 54
    static let inset: CGFloat = 8
    static let margin: CGFloat = 16
    static let gap: CGFloat = 12
    static let button: CGFloat = 44

    /// From the top edge of the screen.
    static let fieldTop = statusBar + inset
    static let buttonsWidth = 2 * (button + gap)
}

/// The Grey theme has a light map and a white clock on top of it.
private struct StatusBarFade: View {
    var body: some View {
        LinearGradient(colors: [.black.opacity(0.5), .black.opacity(0)], startPoint: .top, endPoint: .bottom)
            .frame(height: 76)
            .frame(maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

struct HomeView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(LocationService.self) private var locationService
    @Environment(NavigationStateManager.self) private var navStateManager
    @Environment(PendingCommuteStartStore.self) private var pendingCommuteStart
    @Environment(PendingUIRouteStore.self) private var pendingUIRoute
    @Query(sort: \PinnedLocation.sortOrder) private var pinnedLocations: [PinnedLocation]
    @Query(sort: \Commute.createdAt) private var commutes: [Commute]
    @Query private var commuteTrips: [CommuteTrip]
    @Query(sort: \Trip.createdAt) private var trips: [Trip]

    // Accent color — triggers re-render of entire home + children when changed
    @AppStorage("accentColor") private var accentColor = "lavender"

    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx = ThemeModeEx.dynamic.rawValue

    // Bottom sheet tab
    @State private var sheetTab: SheetTab = .commutes
    /// Flips true on first commutes-tab appearance to stagger the cards in.
    @State private var commuteCardsAppeared = false
    /// Namespace for the moving accent-glass pill behind the active sheet tab.
    @Namespace private var sheetTabNamespace

    enum SheetTab: String, CaseIterable {
        case commutes = "Commutes"
        case places = "Places"
        case trips = "Trips"
    }

    @Environment(DriveSession.self) private var session
    @Environment(\.savedDataIsClosed) private var savedDataIsClosed

    private var isNavigating: Bool { session.isDriving }
    /// Between two stops the driving screen stays up while the next route is found.
    private var isCalculatingRoute: Bool { session.isCalculatingRoute && !session.isDriving }
    private var activeCommute: Commute? {
        guard let id = session.drive?.context.commuteID else { return nil }
        return commutes.first { $0.id == id }
    }
    private var activeDirection: CommuteDirection? { session.drive?.context.direction }
    private var activeTrip: Trip? {
        guard let id = session.activeTripID else { return nil }
        return trips.first { $0.id == id }
    }

    @State private var activeRoadConditions: [RoadCondition] = []
    /// The saved route just driven, kept past the end for the reconfirm prompt.
    @State private var drivenSavedRouteID: UUID?
    /// The recorded drive has the drive's id. Kept after the drive ends, to ask about the road it took.
    @State private var lastDriveID: UUID?
    @State private var syncedDriveID: UUID?
    @State private var reconfirmConditions: [RoadCondition] = []
    @State private var showRoadConditionReconfirm = false

    private var preview: DrivePreview? { session.openPreview?.preview }
    // Camera state
    @State private var is3DNav = true

    // UI state
    @State private var showSettings = false
    @State private var showSearch = false
    /// Seeds the expanded search field's query when search is opened from a deep
    /// link (`steddi://search?q=`). Empty for a manual tap. Consumed once when
    /// `ExpandedSearchView` appears.
    @State private var searchSeedQuery = ""
    @State private var showAddLocation = false
    // Add Place save flow — seeds AddLocationSheet from a search result or
    // the current location (reverse-geocoded).
    @State private var addPlaceCoordinate: CLLocationCoordinate2D?
    @State private var addPlaceName: String?
    @State private var addPlaceAddress: String?
    @State private var addPlaceCategory: PlaceCategory = .other
    @State private var showAddPlaceFlow = false
    @State private var isResolvingCurrentLocation = false
    @State private var openedList: OpenedList?
    @State private var showTripPlanner = false
    @State private var tripDeletion: DeletionRequest?
    @State private var postArrivalDrive: DriveRecord?
    @State private var placeDeletion: DeletionRequest?
    @State private var longPressCoordinate: CLLocationCoordinate2D?

    @State private var homeMap = HomeMapState()

    @State private var emergency = DriveEmergencyScreen.shared
    /// True from when Emergency slides in until it has slid out again.
    @State private var emergencyIsOnScreen = false

    @State private var forms = OpenForms.shared
    /// True from when Settings or a list slides in until it has slid out again.
    @State private var pageIsUp = false
    @State private var closesPagesAfterForm = false

    private var isEmergencyShowing: Bool { emergency.visit != nil || emergencyIsOnScreen }

    private func itemAfterEmergency<Item>(_ presented: Binding<Item?>) -> Binding<Item?> {
        presented.waiting { isEmergencyShowing }
    }

    private func afterEmergency(_ presented: Binding<Bool>) -> Binding<Bool> {
        presented.waiting { isEmergencyShowing }
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var isLandscape: Bool { verticalSizeClass == .compact }

    @AppStorage("steddi.showNowPlayingBar") private var showNowPlayingBar = true
    @AppStorage("steddi.units") private var units = MeasurementUnit.miles.rawValue

    private func formattedDistance(to coord: CLLocationCoordinate2D) -> String? {
        guard let location = locationService.currentLocation else { return nil }
        let meters = location.distance(from: CLLocation(latitude: coord.latitude, longitude: coord.longitude))
        return (MeasurementUnit(rawValue: units) ?? .miles).formatDistance(meters: meters)
    }

    // Direction picker for ambiguous commutes
    @State private var showDirectionPicker = false
    @State private var directionPickerCommute: Commute?

    // Post-arrival → route planner handoff
    @State private var showRoutePlanner = false
    @State private var routePlannerCommute: Commute?

    // Donation milestone prompts
    @AppStorage("appInstalledAt") private var appInstalledAt: Double = 0
    @AppStorage("lastMilestoneShown") private var lastMilestoneShown: Double = 0
    @AppStorage("milestoneDonationDismissCount") private var milestoneDonationDismissCount: Int = 0
    @State private var showMilestoneDonation = false

    @State private var problem: HomeProblem?

    /// Ids, not models: reading a trip after its delete is saved crashes.
    private enum OpenedList: Identifiable, Hashable {
        case commutes, newCommute, trips, trip(UUID)
        var id: Self { self }
    }

    /// High-contrast promotion source — the app's Accessibility mode or the
    /// system "Increase Contrast" setting. Mirrors `SteddiNavOverlay`.
    private var highContrast: Bool { DisplayModeService.shared.useHighContrast }

    var body: some View {
        let _ = accentColor // force SwiftUI re-render on accent change
        withRoutePages
    }

    /// One chain with every page takes the compiler too long, so it comes in parts.
    private var screens: some View {
        ZStack {
            mainScreen
                // Under a part-height Emergency the map and the turn card are there to be seen, not touched.
                .allowsHitTesting(emergency.visit?.leavesTurnInView != true)
            if showsCompanion {
                PhoneCompanionView(tripContext: session.drive.flatMap { tripNavContext(engine: $0.engine) }, onSwitchRoute: { routeID in
                    _ = session.switchRoute(to: routeID)
                })
                .transition(.opacity)
            }
        }
        .animation(TransitionKit.standardEntrance, value: session.isDriving)
        .animation(TransitionKit.standardEntrance, value: showsCompanion)
        .modifier(ClearsPagesForDrive(close: closePages))
        .modifier(SpotifyReconnectQuestion(isBlocked: { isBusy }))
        .onChange(of: forms.isOpen) { _, isOpen in
            if !isOpen, closesPagesAfterForm { closePages() }
        }
    }

    private var withWatchers: some View {
        screens
        .onAppear {
            locationService.startUpdating()
            migrateExistingPinsToCategories()
            checkMilestoneDonation()
            syncDrivePresentation()
            consumePresentationRoute()
        }
        .onChange(of: PendingRouteSaveStore.shared.version) { _, _ in
            presentRouteSave()
        }
        .onChange(of: pendingUIRoute.version) { _, _ in
            consumePresentationRoute()
        }
        .onChange(of: session.drive?.id) { _, _ in
            syncDrivePresentation()
        }
        .onChange(of: session.drive?.plan.savedRouteID) { _, _ in
            syncDrivePresentation()
        }
        .task(id: session.isParked ? session.tripArrival?.id : nil) {
            guard session.isParked, let notice = session.tripArrival, notice.tripCompleted else { return }
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { session.dismissTripArrival() }
        }
        .modifier(FailedStartAlert(isHidden: { session.awaitingNextLeg || isEmergencyShowing || pageIsUp }) { run($0, preview: $1) })
    }

    private var withRouteChoice: some View {
        withWatchers
        .confirmationDialog(
            session.directionQuestion?.commuteName ?? "",
            isPresented: afterEmergency(Binding(
                get: { session.directionQuestion != nil },
                set: { if !$0 { session.dismissDirectionQuestion() } }
            )).waiting(while: { pageIsUp }),
            titleVisibility: .visible,
            presenting: session.directionQuestion
        ) { question in
            ForEach(question.choices, id: \.direction) { choice in
                Button("To \(choice.destinationName)") {
                    run(.commute(id: question.commuteID, direction: choice.direction), preview: .never)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .fullScreenCover(isPresented: afterEmergency(Binding(
            get: { preview != nil },
            set: { if !$0 { session.closePreview() } }
        ))) {
            if let preview, !preview.routes.isEmpty {
                RoutePreviewView(
                    routes: preview.routes,
                    destinationName: preview.context.destinationName,
                    preferences: preview.preferences,
                    onSelect: { session.selectPreviewed($0) },
                    onStart: { selected in
                        beginPreviewed(selected, from: preview)
                    },
                    onCancel: {
                        session.closePreview()
                    }
                )
            }
        }
    }

    private var withPages: some View {
        withRouteChoice
        .sheet(isPresented: afterEmergency($showSettings), onDismiss: pageClosed) {
            SettingsView()
                .onAppear { pageIsUp = true }
        }
        .sheet(isPresented: afterEmergency($showMilestoneDonation), onDismiss: {
            milestoneDonationDismissCount += 1
            lastMilestoneShown = Date().timeIntervalSince1970
        }) {
            DonationView()
        }
        .sheet(isPresented: afterEmergency($showAddLocation)) {
            AddLocationSheet(coordinate: longPressCoordinate)
                .presentationDetents([.medium])
        }
        .sheet(isPresented: afterEmergency($showAddPlaceFlow)) {
            AddLocationSheet(
                coordinate: addPlaceCoordinate,
                prefilledAddress: addPlaceAddress,
                prefilledName: addPlaceName,
                initialCategory: addPlaceCategory
            )
            .presentationDetents([.medium, .large])
        }
        .sheet(item: itemAfterEmergency($openedList), onDismiss: pageClosed) { list in
            Group {
                switch list {
                case .commutes: NavigationStack { CommuteListView() }
                case .newCommute: NewCommuteSheet().keepsPageOpen()
                case .trips: NavigationStack { TripListView() }
                case .trip(let id):
                    if let trip = trips.first(where: { $0.id == id }) {
                        NavigationStack { TripEditorView(trip: trip, showsDone: true) }
                    }
                }
            }
            .onAppear { pageIsUp = true }
        }
        .fullScreenCover(isPresented: afterEmergency($showTripPlanner)) {
            TripPlannerView()
        }
    }

    private var withTripPages: some View {
        withPages
        .sheet(isPresented: afterEmergency(Binding(
            get: { session.awaitingNextLeg },
            set: { if !$0, session.awaitingNextLeg { _ = session.end(.tripPaused) } }
        ))) {
            if let trip = activeTrip, let nextStop = trip.currentStop {
                TripArrivalPromptSheet(
                    arrivedStopName: session.tripArrival?.arrivedStopName,
                    nextStop: nextStop,
                    legIndex: trip.legNumber,
                    totalLegs: trip.orderedStops.count,
                    onNextLeg: {
                        session.continueTrip()
                    },
                    onSwitchToContinuous: {
                        trip.flowMode = .continuous
                        session.continueTrip()
                    },
                    distance: formattedDistance(to: nextStop.coordinate),
                    stopsLeft: trip.remainingStops.count + 1,
                    onPause: { _ = session.end(.tripPaused) },
                    onEndTrip: {
                        _ = session.end(.userEnded)
                        trip.endHere()
                        do {
                            try modelContext.save()
                        } catch {
                            modelContext.rollback()
                            problem = .notEnded
                        }
                    }
                )
                .modifier(FailedStartAlert(isHidden: { isEmergencyShowing }))
                .presentationDetents([.medium, .large])
            }
        }
        .confirmationDialog(
            "Where are you headed?",
            isPresented: afterEmergency($showDirectionPicker),
            titleVisibility: .visible
        ) {
            if let commute = directionPickerCommute {
                Button(commute.origin?.name ?? "Origin") {
                    startCommute(commute, direction: .destinationToOrigin)
                }
                Button(commute.destination?.name ?? "Destination") {
                    startCommute(commute, direction: .originToDestination)
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private var withRoutePages: some View {
        withTripPages
        .sheet(item: itemAfterEmergency(savePageDrive), onDismiss: {
            presentRoadConditionReconfirmIfNeeded()
        }) { drive in
            let commute = drive.associatedCommute
            PostArrivalSheet(drive: drive, answers: .shared, onEditRoute: {
                guard let commute else { return }
                routePlannerCommute = commute
                showRoutePlanner = true
            })
            .presentationDetents([.large])
        }
        .sheet(isPresented: afterEmergency($showRoadConditionReconfirm)) {
            RoadConditionReconfirmSheet(conditions: reconfirmConditions)
                .presentationDetents([.medium])
        }
        .fullScreenCover(isPresented: afterEmergency($showRoutePlanner)) {
            if let commute = routePlannerCommute {
                RoutePlannerView(commute: commute)
            }
        }
        .alert(
            problem?.title ?? "",
            isPresented: afterEmergency(Binding(
                get: { problem != nil },
                set: { if !$0 { problem = nil } }
            )),
            presenting: problem
        ) { problem in
            if problem.isFixedInSettings, let settings = URL(string: UIApplication.openSettingsURLString) {
                Button("Open Settings") { UIApplication.shared.open(settings) }
            }
            Button("OK", role: .cancel) {}
        } message: { problem in
            Text(problem.message)
        }
        .sheet(
            item: Binding(get: { emergency.visit }, set: { if $0 == nil { emergency.close() } }),
            onDismiss: { emergencyIsOnScreen = false }
        ) { visit in
            EmergencyView()
                .onAppear { emergencyIsOnScreen = true }
                .presentationDetents([
                    visit.leavesTurnInView ? .fraction(DriveEmergencyScreen.partHeight) : .large
                ])
                .presentationBackgroundInteraction(
                    visit.leavesTurnInView
                        ? .enabled(upThrough: .fraction(DriveEmergencyScreen.partHeight)) : .automatic
                )
        }
    }

    /// While CarPlay shows the map, the phone lists the turns instead.
    private var showsCompanion: Bool { navStateManager.isCarPlayActive && session.isDriving }

    private var mainScreen: some View {
        ZStack(alignment: .bottom) {
            // Background behind safe area — dark so no white gaps in landscape
            Color.black.ignoresSafeArea()

            // Unified map — same instance for home + navigation
            SteddiMapView(
                isNavigating: Binding(get: { session.isDriving }, set: { _ in }),
                is3DView: $is3DNav,
                navigationRoute: session.drive?.plan.mkRoute,
                savedRoutePolyline: session.drive.flatMap { $0.plan.mkRoute == nil ? $0.plan.polyline : nil },
                engine: session.drive?.engine,
                roadConditions: activeRoadConditions,
                home: homeMap,
                opensAt: locationService.currentLocation?.coordinate,
                onLongPress: { coord in
                    guard !session.isDriving else { return }
                    longPressCoordinate = coord
                    showAddLocation = true
                }
            )
            .ignoresSafeArea() // map fills everything, UI floats on top

            if themeModeEx == ThemeModeEx.grey.rawValue { StatusBarFade() }

            if let drive = session.drive, !showsCompanion {
                SteddiNavOverlay(
                    engine: drive.engine,
                    onEndNavigation: { _ = session.end(.userEnded) },
                    onToggleView: { is3D in
                        is3DNav = is3D
                    },
                    onSwitchRoute: { routeID in
                        _ = session.switchRoute(to: routeID)
                    },
                    onReportCameraHeading: { kind, coordinate, heading in
                        session.reportCamera(kind, at: coordinate, heading: heading)
                    },
                    commute: activeCommute,
                    direction: activeDirection,
                    tripContext: tripNavContext(engine: drive.engine)
                )
                .transition(TransitionKit.steddiSheet)
            }

            if let notice = session.tripArrival, !session.awaitingNextLeg {
                GeometryReader { space in
                    let screen = NavScreen.live(size: space.size)
                    let spot = arrivalCardSpot(notice, on: screen)
                    TripArrivalCard(
                        stopName: notice.arrivedStopName,
                        nextStopName: notice.nextStopName,
                        isFindingRoute: session.isCalculatingRoute,
                        onTap: { tripArrivalCardTapped(notice) }
                    )
                    .frame(width: spot.width)
                    .offset(x: spot.leading, y: spot.top)
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            // Home UI — hides during navigation
            if !isNavigating && !isCalculatingRoute {
                if isLandscape {
                    landscapeLayout
                } else {
                    portraitLayout
                }
            }

            // Loading overlay — centered in the ZStack rather than pinned to the
            // bottom alignment guide. Wrapping just the overlay keeps the rest of
            // the bottom-aligned content (sheet, controls) in place.
            if isCalculatingRoute {
                routeLoadingOverlay
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
        }
        .ignoresSafeArea()
    }

    // MARK: - Donation Milestone

    private func checkMilestoneDonation() {
        let now = Date().timeIntervalSince1970

        // Set install date on first launch
        if appInstalledAt == 0 {
            appInstalledAt = now
            return
        }

        // Stop prompting after 3 dismissals
        if milestoneDonationDismissCount >= 3 { return }

        // Suppress re-prompt within 30 days
        let thirtyDays: Double = 30 * 24 * 60 * 60
        if now - lastMilestoneShown < thirtyDays { return }

        // Trigger if 30+ days since install or 50+ trips
        let daysSinceInstall = now - appInstalledAt
        let startPending = session.phase != .idle
            || pendingCommuteStart.pending != nil
            || pendingUIRoute.pending != nil
        if !startPending, daysSinceInstall >= thirtyDays || commuteTrips.count >= 50 {
            showMilestoneDonation = true
        }
    }

    // MARK: - Navigation

    /// A drive, a page or a question of its own is up, or the car moves.
    private var isBusy: Bool {
        if session.phase != .idle || session.drive != nil { return true }
        if session.tripArrival != nil || session.failedStart != nil || session.directionQuestion != nil { return true }
        if isEmergencyShowing || pageIsUp || preview != nil || postArrivalDrive != nil { return true }
        return (locationService.currentLocation?.speed ?? 0) > 1
    }

    /// Nothing may lie over a drive that starts, except a form that is half filled in.
    private func closePages() {
        showSearch = false
        searchSeedQuery = ""
        showDirectionPicker = false
        showMilestoneDonation = false
        closesPagesAfterForm = forms.isOpen
        guard !closesPagesAfterForm else { return }
        showSettings = false
        openedList = nil
    }

    private func pageClosed() {
        pageIsUp = false
        closesPagesAfterForm = false
    }

    private func run(_ request: DriveStartRequest, preview policy: DrivePreviewPolicy) {
        Task {
            switch await session.start(request, preview: policy) {
            case .needsPreview(let routes):
                session.showPreview(routes)
            case .started, .busy, .needsDirection, .failed:
                break
            }
        }
    }

    private func navigateTo(name: String, coordinate: CLLocationCoordinate2D, address: String? = nil) {
        run(.place(name: name, coordinate: coordinate, address: address), preview: .always)
    }

    private func startCommute(_ commute: Commute, direction: CommuteDirection) {
        run(.commute(id: commute.id, direction: direction), preview: .whenCommuteAsks)
    }

    private func startTrip(_ trip: Trip) {
        run(.trip(id: trip.id), preview: .never)
    }

    private func beginPreviewed(_ chosen: FetchedRoute, from preview: DrivePreview) {
        session.closePreview()
        var context = preview.context
        context.preferences = preview.preferences
        let isPicked = preview.routes.first?.mkRoute !== chosen.mkRoute
        session.begin(plan: chosen.plan(isPicked: isPicked), context: context)
    }

    /// Only the driver closes the page through this. A page already answered has no question left to count.
    private var savePageDrive: Binding<DriveRecord?> {
        Binding(
            get: { postArrivalDrive },
            set: { drive in
                if drive == nil, let closed = postArrivalDrive { RouteSaveAnswers.shared.swipedAway(driveID: closed.id) }
                postArrivalDrive = drive
            }
        )
    }

    /// Mirrors the session's drive into what only this screen shows: map
    /// badges, the camera mode and the save-route sheet.
    private func syncDrivePresentation() {
        guard let drive = session.drive else {
            syncedDriveID = nil
            activeRoadConditions = []
            is3DNav = true
            let saveSheetIsUp = presentRouteSave()
            // After a drive that closed by itself, the road is asked about the next time the driver passes.
            if !session.wasEndedByDriver { drivenSavedRouteID = nil }
            if Self.asksAboutRoad(phase: session.phase, saveSheetIsUp: saveSheetIsUp) {
                presentRoadConditionReconfirmIfNeeded()
            }
            return
        }
        postArrivalDrive = nil
        showRoadConditionReconfirm = false
        if lastDriveID != drive.id {
            lastDriveID = drive.id
            drivenSavedRouteID = nil
        }
        guard let routeID = drive.plan.savedRouteID,
              let route = NavigationStateManager.fetchLiveRoute(id: routeID, in: modelContext) else {
            activeRoadConditions = []
            return
        }
        activeRoadConditions = RoadConditionService.shared.fetchConditionsOnRoute(route)
        drivenSavedRouteID = routeID
        if syncedDriveID != drive.id {
            syncedDriveID = drive.id
            migrateInflatedPlannedDuration(route, coords: drive.plan.polyline)
        }
    }

    /// The offer from the drive that just ended, or the one a tapped notification names. A tap counts once.
    /// True while the save-route sheet is up or coming.
    @discardableResult
    private func presentRouteSave() -> Bool {
        let tapped = PendingRouteSaveStore.shared.consume()
        guard let id = Self.routeSaveDrive(
            tapped: tapped, offered: session.routeSaveOffer?.recordID, shown: postArrivalDrive?.id, phase: session.phase
        ) else { return false }
        if id != postArrivalDrive?.id {
            guard let drive = record(of: id) else { return postArrivalDrive != nil }
            postArrivalDrive = drive
        }
        session.clearRouteSaveOffer()
        return true
    }

    /// The drive the save-route sheet should be about, nil for no sheet.
    static func routeSaveDrive(tapped: UUID?, offered: UUID?, shown: UUID?, phase: DrivePhase) -> UUID? {
        guard phase == .idle || phase == .arrived else { return nil }
        return tapped ?? shown ?? offered
    }

    private func record(of id: UUID) -> DriveRecord? {
        try? modelContext.fetch(FetchDescriptor<DriveRecord>(predicate: #Predicate { $0.id == id })).first
    }

    /// A drive on the preferred route has no save-route sheet whose closing could bring the question up.
    static func asksAboutRoad(phase: DrivePhase, saveSheetIsUp: Bool) -> Bool {
        (phase == .idle || phase == .arrived) && !saveSheetIsUp
    }

    /// Runs when a drive ends, after the save-route sheet if there is one.
    private func presentRoadConditionReconfirmIfNeeded() {
        guard Self.asksAboutRoad(phase: session.phase, saveSheetIsUp: false),
              let routeID = drivenSavedRouteID, let driveID = lastDriveID else { return }
        drivenSavedRouteID = nil
        guard let route = NavigationStateManager.fetchLiveRoute(id: routeID, in: modelContext),
              let drive = record(of: driveID) else { return }
        let stale = RoadConditionService.shared.staleConditions(on: route, passedBy: drive)
        guard !stale.isEmpty else { return }
        reconfirmConditions = stale
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard session.drive == nil else { return }
            showRoadConditionReconfirm = true
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        // Search pill + gear grouped as one floating glass cluster over the map.
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: HomeTopBar.gap) {
                Button {
                    showSearch = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .font(.body.weight(.medium))
                            .foregroundStyle(SteddiTheme.accent)
                            .legibleOverMap()
                        Text("Where to?")
                            .font(SteddiTheme.heading(17))
                            .foregroundStyle(SteddiTheme.textPrimary)
                            .legibleOverMap()
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    // Over-map scrim behind the glass — the shared nav-chrome
                    // hardening (theme-aware: near-opaque dark in dark theme, faint
                    // wash in light) so the near-white "Where to?" label never
                    // washes out on a bright/snow tile, matching the maneuver
                    // banner and street-name capsule that carry the same scrim.
                    .mapGlassScrim(in: Capsule())
                    // Neutral glass — the accent lives in the leading icon. Soft
                    // per-glyph shadow so the pill copy holds over bright cartography,
                    // matching the floating nav glyphs in the same over-map cluster.
                    .steddiGlass(tint: nil, interactive: true, in: Capsule())
                }

                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.body.weight(.medium))
                        // Inactive floating-control glyph over the moving map — matches
                        // the nav floating-button tier (textSecondary + soft shadow) so
                        // it holds above the 3:1 non-text floor on any tile and promotes
                        // under Increase Contrast.
                        .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
                        .legibleOverMap()
                        .frame(width: HomeTopBar.button, height: HomeTopBar.button)
                        // Over-map scrim behind the glass — the same nav-chrome
                        // hardening the adjacent search pill carries (theme-aware:
                        // near-opaque dark in dark theme). Without it the neutral
                        // glass over a dark map composites to a LIGHT frost and the
                        // mid-grey gear glyph muddies; the scrim makes it read in
                        // dark theme, matching the over-map speedometer housing.
                        .mapGlassScrim(in: .circle)
                        .steddiGlass(tint: nil, interactive: true, in: .circle)
                }
                .accessibilityLabel("Settings")

                emergencyButton
                    .buttonStyle(MapCircleButtonStyle(diameter: HomeTopBar.button, font: .body.weight(.medium)))
            }
        }
        .padding(.horizontal, HomeTopBar.margin)
        .padding(.top, HomeTopBar.inset)
    }

    private var emergencyButton: some View {
        Button { emergency.open() } label: {
            Label("Emergency", systemImage: "sos")
        }
        .accessibilityHint("Share your location or call for help.")
    }

    private var showsRecenter: Bool {
        homeMap.isAway && !showSearch && locationService.currentLocation != nil
    }

    private var recenterButton: some View {
        Button { homeMap.recenter() } label: {
            Label("Recenter map", systemImage: "location.fill")
        }
        .buttonStyle(MapCircleButtonStyle(diameter: 44, font: .body.weight(.medium), color: SteddiTheme.accent))
    }

    // MARK: - Portrait Layout

    private var portraitLayout: some View {
        Group {
            VStack {
                if showSearch {
                    ExpandedSearchView(
                        currentLocation: locationService.currentLocation?.coordinate,
                        initialQuery: searchSeedQuery,
                        onSelectResult: { result in
                            showSearch = false
                            searchSeedQuery = ""
                            navigateTo(name: result.name, coordinate: result.coordinate, address: result.address)
                        },
                        onPinResult: { result in
                            showSearch = false
                            searchSeedQuery = ""
                            pinLocation(from: result)
                        },
                        onDismiss: { showSearch = false; searchSeedQuery = "" }
                    )
                } else {
                    topBar
                    WeatherChip(highContrast: highContrast)
                        .padding(.leading, 16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer()
            }
            .padding(.top, isLandscape ? 0 : HomeTopBar.statusBar) // keep UI below status bar in portrait only

            VStack(spacing: 10) {
                if showsRecenter {
                    recenterButton
                        .padding(.trailing, 16)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                if let trip = resumableTrip {
                    resumeTripBanner(trip)
                }
                bottomSheet
            }
            .padding(.bottom, isLandscape ? 0 : 34) // keep sheet above home indicator in portrait only
        }
    }

    // MARK: - Landscape Layout

    private var landscapeLayout: some View {
        HStack(spacing: 0) {
            // Side panel on the left
            VStack(spacing: 0) {
                // Search bar compact
                if showSearch {
                    ExpandedSearchView(
                        currentLocation: locationService.currentLocation?.coordinate,
                        initialQuery: searchSeedQuery,
                        onSelectResult: { result in
                            showSearch = false
                            searchSeedQuery = ""
                            navigateTo(name: result.name, coordinate: result.coordinate, address: result.address)
                        },
                        onPinResult: { result in
                            showSearch = false
                            searchSeedQuery = ""
                            pinLocation(from: result)
                        },
                        onDismiss: { showSearch = false; searchSeedQuery = "" }
                    )
                } else {
                    // Search + settings row — grouped glass cluster.
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            Button { showSearch = true } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "magnifyingglass")
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(SteddiTheme.accent)
                                        // Per-glyph over-map shadow, matching the
                                        // portrait pill — holds the icon over bright
                                        // cartography in landscape too.
                                        .legibleOverMap()
                                    Text("Where to?")
                                        .font(SteddiTheme.heading(15))
                                        .foregroundStyle(SteddiTheme.textPrimary)
                                        // Same per-glyph shadow as portrait so the
                                        // label never washes out on a bright tile.
                                        .legibleOverMap()
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                // Over-map scrim behind the glass — same nav-chrome
                                // hardening as the portrait pill, so the "Where to?"
                                // label holds over any tile in landscape too.
                                .mapGlassScrim(in: Capsule())
                                .steddiGlass(
                                    tint: nil,
                                    interactive: true,
                                    in: Capsule(),
                                    fallbackFill: SteddiTheme.surfaceSecondary
                                )
                            }

                            Button { showSettings = true } label: {
                                Image(systemName: "gearshape.fill")
                                    .font(.caption)
                                    // Inactive floating-control glyph over the moving
                                    // map — matches the nav floating-button tier
                                    // (textSecondary + soft shadow) so it holds above
                                    // the 3:1 non-text floor on any tile and promotes
                                    // under Increase Contrast.
                                    .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
                                    .legibleOverMap()
                                    .frame(width: 36, height: 36)
                                    // Over-map scrim behind the glass — same
                                    // nav-chrome hardening as the portrait gear and
                                    // the adjacent landscape search pill, so the
                                    // gear glyph reads in dark theme instead of
                                    // muddying on a light-frost circle.
                                    .mapGlassScrim(in: .circle)
                                    .steddiGlass(
                                        tint: nil,
                                        interactive: true,
                                        in: .circle,
                                        fallbackFill: SteddiTheme.surfaceSecondary
                                    )
                                    // Keep the 36pt glass visual but expand the
                                    // hit area to the 44pt minimum tap target.
                                    .frame(width: 44, height: 44)
                                    .contentShape(Circle())
                            }
                            .accessibilityLabel("Settings")

                            emergencyButton
                                .buttonStyle(MapCircleButtonStyle(diameter: 36, font: .caption))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)

                    // Tabs
                    HStack(spacing: 0) {
                        ForEach(SheetTab.allCases, id: \.self) { tab in
                            Button { withAnimation(TransitionKit.quickFade) { sheetTab = tab } } label: {
                                // Inactive tabs are primary nav, not decoration:
                                // textSecondary keeps them readable (textMuted fails
                                // contrast on the sheet) while still reading as
                                // inactive next to the accent label. No active pill
                                // in the sidebar — just the 44pt hit-target expansion.
                                HomeSheetTabLabel(
                                    title: tab.rawValue,
                                    font: SteddiTheme.heading(12),
                                    color: sheetTab == tab ? SteddiTheme.accent : SteddiTheme.textSecondary
                                ) { EmptyView() }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 6)

                    SteadyLine(color: SteddiTheme.accent, height: 1)
                        .padding(.horizontal, 20)

                    // Content — compact, crossfades between tabs.
                    ScrollView {
                        Group {
                            switch sheetTab {
                            case .commutes:
                                commutesTab
                            case .places:
                                placesTab
                            case .trips:
                                tripsTab
                            }
                        }
                        .id(sheetTab)
                        .transition(.opacity)
                    }
                }
            }
            .frame(width: 280)
            .padding(.leading, 44) // shift content right to clear notch
            .background(
                SteddiTheme.surfacePrimary
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 0, bottomTrailingRadius: SteddiTheme.radiusLarge, topTrailingRadius: SteddiTheme.radiusLarge))
                    .shadow(color: .black.opacity(0.3), radius: 12, x: 4)
            )

            VStack(spacing: 10) {
                WeatherChip(highContrast: highContrast)
                    .padding(.top, 8)
                    .padding(.trailing, 16)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                Spacer(minLength: 0)
                if showsRecenter {
                    recenterButton
                        .padding(.trailing, 16)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                if !showSearch, let trip = resumableTrip {
                    resumeTripBanner(trip).frame(maxWidth: 440)
                }
            }
            .padding(.trailing, NavScreen.live(size: .zero).insets.trailing)
            .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    // MARK: - Bottom Sheet (portrait only)

    private var bottomSheet: some View {
        // No grabber handle: this sheet is a fixed inline view (not a presented
        // .sheet, and it has no DragGesture/detents), so a drag-indicator capsule
        // would be a false affordance — it signals drag-to-resize that does not
        // exist. The inner tab lists scroll internally for overflow.
        VStack(spacing: 0) {
            // Tab selector — the bar itself is a floating Liquid Glass capsule,
            // with a moving accent-glass pill sliding under the active tab
            // (matchedGeometry morph). Bar + pill share one GlassEffectContainer
            // so they compose into a single glass cluster rather than stacking
            // two separate glass layers. The list content below stays on the
            // solid sheet surface for legibility (no glass-on-glass).
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 0) {
                    ForEach(SheetTab.allCases, id: \.self) { tab in
                        Button {
                            withAnimation(TransitionKit.quickFade) { sheetTab = tab }
                        } label: {
                            // Active label rides on the accent pill, so it needs the
                            // on-accent foreground (textPrimary is ~white and washed
                            // out on the light accent fill). The pill is tinted with
                            // accentBrand (the unshifted brand hue) — onAccent is
                            // computed to clear AA against accentBrand, not the
                            // surface-adaptive text-safe accent. Inactive labels use
                            // textSecondary (textMuted fails on the bar).
                            HomeSheetTabLabel(
                                title: tab.rawValue,
                                font: SteddiTheme.heading(14),
                                color: sheetTab == tab ? SteddiTheme.onAccent : SteddiTheme.textSecondary
                            ) {
                                if sheetTab == tab {
                                    Capsule()
                                        .fill(.clear)
                                        // fallbackFill: accentBrand so the selected pill keeps a
                                        // SOLID accent fill when glass is off (Reduce Transparency
                                        // / high contrast). Without it the default surfacePrimary
                                        // fallback drops the lavender tint: the active-vs-inactive
                                        // cue flattens, and in dark mode near-black onAccent text
                                        // on a near-black surfacePrimary pill is an AA failure. The
                                        // accent fill also keeps onAccent (computed against
                                        // accentBrand) legible on any background. Mirrors
                                        // SteddiPrimaryButtonStyle, which passes fallbackFill: tint.
                                        .steddiGlass(tint: SteddiTheme.accentBrand, interactive: false, in: Capsule(), fallbackFill: SteddiTheme.accentBrand)
                                        .glassEffectID("sheet.tab.active", in: sheetTabNamespace)
                                        .glassEffectTransition(.matchedGeometry)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                // The bar surface — a single subtle neutral glass layer behind
                // the whole tab row so the nav menu reads as floating glass.
                .steddiGlass(
                    tint: nil,
                    interactive: false,
                    in: Capsule(),
                    fallbackFill: SteddiTheme.surfaceSecondary
                )
            }
            .padding(.horizontal, 16)
            // Top inset that the removed grabber used to provide.
            .padding(.top, 14)
            .padding(.bottom, 4)

            SteadyLine(color: SteddiTheme.accent, height: 1)
                .padding(.horizontal, 32)
                .padding(.top, 4)

            // Content — crossfades between tabs.
            Group {
                switch sheetTab {
                case .commutes:
                    commutesTab
                case .places:
                    placesTab
                case .trips:
                    tripsTab
                }
            }
            .id(sheetTab)
            .transition(.opacity)
        }
        .background(SteddiTheme.surfacePrimary)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: SteddiTheme.radiusLarge, topTrailingRadius: SteddiTheme.radiusLarge))
        .floatingShadow(rising: true)
        .overlay(alignment: .bottom) {
            // Solid color strip below the clipped sheet to fill the safe area gap
            SteddiTheme.surfacePrimary
                .frame(height: 60)
                .offset(y: 60)
        }
    }

    // MARK: - Commutes Tab

    private var commutesTab: some View {
        Group {
            if commutes.isEmpty, savedDataIsClosed {
                SavedDataNotice(isDriving: isNavigating)
            } else if commutes.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.swap")
                        .font(.title2)
                        .foregroundStyle(SteddiTheme.accent)
                    Text("No commutes yet")
                        .font(SteddiTheme.heading(16))
                        .foregroundStyle(SteddiTheme.textPrimary)
                    Text("Add the drive you make most.")
                        .font(SteddiTheme.body(14))
                        .foregroundStyle(SteddiTheme.textSecondary)
                    Button {
                        openedList = .newCommute
                    } label: {
                        Label("New Commute", systemImage: "plus")
                            .font(SteddiTheme.heading(14))
                            // Legible on-fill pairing — accentBrand fill + onAccent
                            // label — matching TripCard/RoutePreview. Avoids the
                            // low-contrast accent-on-accentSubtle the rest of the
                            // app deliberately rejects.
                            .foregroundStyle(SteddiTheme.onAccent)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(SteddiTheme.accentBrand, in: Capsule())
                            // Keep the pill's visual size but expand the tappable
                            // area to the 44pt minimum (the capsule is ~34pt tall).
                            .frame(minHeight: 44)
                            .contentShape(Capsule())
                    }
                    .padding(.top, 4)
                }
                .padding(.vertical, 24)
                .padding(.horizontal, 20)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        if savedDataIsClosed { SavedDataNotice(isDriving: isNavigating) }
                        ForEach(Array(commutes.enumerated()), id: \.element.id) { index, commute in
                            commuteRows(commute)
                                .opacity(commuteCardsAppeared ? 1 : 0)
                                .offset(x: commuteCardsAppeared ? 0 : -24)
                                .animation(TransitionKit.cardStagger(index: index), value: commuteCardsAppeared)
                        }
                        HStack(spacing: 0) {
                            listLink("New Commute", icon: "plus") { openedList = .newCommute }
                            listLink("All Commutes", icon: "list.bullet") { openedList = .commutes }
                        }
                        .padding(.top, 4)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .frame(maxHeight: isLandscape ? .infinity : 160)
                .onAppear {
                    guard !commuteCardsAppeared else { return }
                    if SteddiMotion.shouldAnimate {
                        commuteCardsAppeared = true
                    } else {
                        // Reduce Motion: show cards instantly, no stagger.
                        var txn = Transaction()
                        txn.disablesAnimations = true
                        withTransaction(txn) { commuteCardsAppeared = true }
                    }
                }
            }
        }
    }

    private func listLink(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(SteddiTheme.heading(13))
                .foregroundStyle(SteddiTheme.accent)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
    }

    /// Which way a tap on the card goes, or that it has to ask.
    static func cardResult(
        _ commute: Commute, at location: CLLocation?, now: Date = Date()
    ) -> CommuteDirectionResolver.Result {
        CommuteDirectionResolver.resolve(commute: commute, currentLocation: location, now: now)
    }

    /// Routes that only change what this screen shows. Starts are the session's.
    private func consumePresentationRoute() {
        guard let route = pendingUIRoute.consumePresentation() else { return }
        switch route {
        case .showPlaces:
            withAnimation(TransitionKit.quickFade) { sheetTab = .places }
        case .search(let query):
            guard !isNavigating else { return }
            searchSeedQuery = query
            withAnimation(TransitionKit.quickFade) { showSearch = true }
        case .navigate:
            break
        }
    }

    /// The old planner added up its legs and saved times far too long. One that fails the sanity
    /// bound gets Apple's time along the saved line.
    private func migrateInflatedPlannedDuration(_ savedRoute: Route, coords: [CLLocationCoordinate2D]) {
        guard savedRoute.source == .planned,
              let saved = savedRoute.typicalDurationSeconds, saved > 0,
              let origin = coords.first, let destination = coords.last else { return }

        let id = savedRoute.id
        let planned = DirectionsRoute(
            encodedPolyline: savedRoute.encodedPolyline, distance: savedRoute.distanceMeters ?? 0, duration: saved, legs: []
        )
        Task {
            let service = DirectionsService()
            guard let direct = try? await service.fetchDirectETA(from: origin, to: destination),
                  NavigationEngine.exceedsSanityBound(saved: saved, directEstimate: direct) else { return }

            guard let timed = await service.withTrafficTime(planned),
                  timed.duration > 0, timed.duration < saved,
                  let route = NavigationStateManager.fetchLiveRoute(id: id, in: modelContext),
                  route.encodedPolyline == planned.encodedPolyline else { return }
            route.typicalDurationSeconds = timed.duration
            try? modelContext.save()
        }
    }

    /// Produces one or two rows for a commute depending on direction resolution.
    /// When ambiguous (not near either endpoint), shows two rows — one per direction.
    @ViewBuilder
    private func commuteRows(_ commute: Commute) -> some View {
        commuteCard(commute)
    }

    private func commuteCard(_ commute: Commute) -> some View {
        let result = Self.cardResult(commute, at: locationService.currentLocation)
        let isConfident: Bool
        let confidentDirection: CommuteDirection?

        switch result {
        case .confident(let dir, _):
            isConfident = true
            confidentDirection = dir
        case .ambiguous:
            isConfident = false
            confidentDirection = nil
        }

        return Button {
            HapticService.shared.fire(.uiToggle)
            // Tapping the card body — if confident, go directly; if ambiguous, show picker
            if isConfident, let dir = confidentDirection {
                startCommute(commute, direction: dir)
            } else {
                directionPickerCommute = commute
                showDirectionPicker = true
            }
        } label: {
            VStack(spacing: 0) {
                // Commute name header + ETA summary
                HStack {
                    Text(commute.name)
                        .font(SteddiTheme.heading(15))
                        .foregroundStyle(SteddiTheme.textPrimary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(SteddiTheme.textMuted)
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 6)

                // Direction rows with ETAs
                if isConfident, let dir = confidentDirection {
                    let dest = dir == .originToDestination ? commute.destination : commute.origin
                    commuteDistanceRow(destName: dest?.name ?? "—", coord: dest?.coordinate)
                        .padding(.bottom, 10)
                } else {
                    if let dest = commute.destination {
                        commuteDistanceRow(destName: dest.name, coord: dest.coordinate)
                    }
                    if let origin = commute.origin {
                        commuteDistanceRow(destName: origin.name, coord: origin.coordinate)
                    }
                    Spacer().frame(height: 10)
                }
            }
            .background {
                RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium)
                    .fill(SteddiTheme.surfaceSecondary.opacity(0.6))
                    .overlay(
                        RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium)
                            .stroke(SteddiTheme.accent.opacity(0.06), lineWidth: 1)
                    )
            }
        }
        .buttonStyle(.steddiPress)
    }

    /// Distance display row within a commute card
    private func commuteDistanceRow(destName: String, coord: CLLocationCoordinate2D?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(SteddiTheme.accent)

            Text(destName)
                .font(SteddiTheme.body(13))
                .foregroundStyle(SteddiTheme.textSecondary)
                .lineLimit(1)

            Spacer()

            if let coord, let dist = formattedDistance(to: coord) {
                Text(dist)
                    .font(SteddiTheme.mono(13))
                    .foregroundStyle(SteddiTheme.sageText)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 3)
    }

    // MARK: - Places Tab

    private var placesTab: some View {
        Group {
            if pinnedLocations.isEmpty, savedDataIsClosed {
                SavedDataNotice(isDriving: isNavigating)
            } else if pinnedLocations.isEmpty {
                VStack(spacing: 14) {
                    emptyState
                    addPlaceMenu(compact: false)
                }
                .padding(.vertical, 24)
                .padding(.horizontal, 20)
            } else {
                VStack(spacing: 8) {
                    if savedDataIsClosed { SavedDataNotice(isDriving: isNavigating) }
                    List {
                        ForEach(pinnedLocations) { location in
                            LocationCardView(
                                name: location.name,
                                icon: location.icon,
                                etaMinutes: nil,
                                delayMinutes: nil,
                                category: location.resolvedCategory,
                                onTap: {
                                    navigateTo(
                                        name: location.name,
                                        coordinate: location.coordinate,
                                        address: location.address
                                    )
                                },
                                trailingMenu: { placeCardMenu(location) }
                            )
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                        }
                        .onMove(perform: movePlaces)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .frame(maxHeight: isLandscape ? .infinity : 160)

                    addPlaceMenu(compact: true)
                        .padding(.bottom, 8)
                }
            }
        }
        .confirmsDeletion(of: $placeDeletion, delete: deletePlace)
    }

    /// "Add Place" entry point on the Places tab. Mirrors the Commutes tab's
    /// New Commute affordance but offers a menu: Search opens the search flow,
    /// Use Current Location reverse-geocodes and opens the category picker.
    @ViewBuilder
    private func addPlaceMenu(compact: Bool) -> some View {
        Menu {
            Button {
                showSearch = true
            } label: {
                Label("Search", systemImage: "magnifyingglass")
            }
            Button {
                startCurrentLocationAddFlow()
            } label: {
                Label("Use Current Location", systemImage: "location.fill")
            }
        } label: {
            let title = isResolvingCurrentLocation ? "Finding your location…" : "Add Place"
            let icon = isResolvingCurrentLocation ? "location.fill" : "plus"
            if compact {
                Label(title, systemImage: icon)
                    .font(SteddiTheme.heading(13))
                    .foregroundStyle(SteddiTheme.accent)
                    // Bare text link is only ~22pt tall; expand the hit area to
                    // the 44pt minimum without changing the type (matches the
                    // Commutes tab's inline "New Commute" link).
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            } else {
                Label(title, systemImage: icon)
                    .font(SteddiTheme.heading(14))
                    // Legible on-fill pairing — accentBrand fill + onAccent label
                    // — matching TripCard/RoutePreview, not accent-on-accentSubtle.
                    .foregroundStyle(SteddiTheme.onAccent)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(SteddiTheme.accentBrand, in: Capsule())
                    // Keep the pill's visual size but expand the tappable area
                    // to the 44pt minimum (the capsule is ~34pt tall).
                    .frame(minHeight: 44)
                    .contentShape(Capsule())
            }
        }
        .disabled(isResolvingCurrentLocation)
    }

    @ViewBuilder
    private func placeCardMenu(_ location: PinnedLocation) -> some View {
        Button {
            openReviewURL(for: location, target: "Yelp", link: ReviewURLs.yelpSearchURL)
        } label: {
            Label("View Reviews (Yelp)", systemImage: "star.fill")
        }
        Button {
            openReviewURL(for: location, target: "Google Maps", link: ReviewURLs.googleMapsURL)
        } label: {
            Label("View on Google Maps", systemImage: "map.fill")
        }
        Button {
            if !ReviewURLs.appleMapsItem(name: location.name, coordinate: location.coordinate).openInMaps() {
                problem = .link("Couldn’t open Apple Maps. Make sure the app is installed and try again.")
            }
        } label: {
            Label("View in Apple Maps", systemImage: "map")
        }
        Divider()
        Button(role: .destructive) {
            placeDeletion = location.deletionRequest
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    private func openReviewURL(
        for place: PinnedLocation, target: String, link: @escaping (String, String) -> URL?
    ) {
        let name = place.name
        let saved = place.address
        let coordinate = place.coordinate
        Task {
            guard let address = await ReviewURLs.address(saved: saved, name: name, coordinate: coordinate),
                  let url = link(name, address) else {
                problem = .link(
                    "Steddi couldn’t find an address for \(name) to look up in \(target). View in Apple Maps works without one."
                )
                return
            }
            UIApplication.shared.open(url) { success in
                if !success {
                    problem = .link("Couldn’t open \(target). Make sure the app is installed and try again.")
                }
            }
        }
    }

    private func movePlaces(from source: IndexSet, to destination: Int) {
        var items = pinnedLocations
        items.move(fromOffsets: source, toOffset: destination)
        for (index, item) in items.enumerated() {
            item.sortOrder = index
        }
    }

    // MARK: - Trips Tab

    private var activeTrips: [Trip] {
        trips.filter { !$0.isArchived }
    }

    private var tripsTab: some View {
        Group {
            if activeTrips.isEmpty, savedDataIsClosed {
                SavedDataNotice(isDriving: isNavigating)
            } else if activeTrips.isEmpty {
                let isAllArchived = !trips.isEmpty
                VStack(spacing: 10) {
                    Image(systemName: "map")
                        .font(.title2)
                        .foregroundStyle(SteddiTheme.accent)
                    Text(isAllArchived ? "No trips planned" : "No trips yet")
                        .font(SteddiTheme.heading(16))
                        .foregroundStyle(SteddiTheme.textPrimary)
                    Text(isAllArchived ? "All your trips are archived" : "Plan a multi-stop journey")
                        .font(SteddiTheme.body(14))
                        .foregroundStyle(SteddiTheme.textSecondary)
                    Button {
                        showTripPlanner = true
                    } label: {
                        Label("New Trip", systemImage: "plus")
                            .font(SteddiTheme.heading(14))
                            .foregroundStyle(SteddiTheme.onAccent)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(SteddiTheme.accentBrand, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Capsule())
                    }
                    .padding(.top, 4)
                    if !trips.isEmpty {
                        listLink("Archived Trips", icon: "archivebox") { openedList = .trips }
                    }
                }
                .padding(.vertical, 24)
                .padding(.horizontal, 20)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        if savedDataIsClosed { SavedDataNotice(isDriving: isNavigating) }
                        ForEach(activeTrips) { trip in
                            tripCard(trip)
                        }
                        HStack(spacing: 0) {
                            listLink("New Trip", icon: "plus") { showTripPlanner = true }
                            listLink("All Trips", icon: "list.bullet") { openedList = .trips }
                        }
                        .padding(.top, 4)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .frame(maxHeight: isLandscape ? .infinity : 160)
            }
        }
        .confirmsDeletion(of: $tripDeletion, delete: deleteTrip)
    }

    private func tripCard(_ trip: Trip) -> some View {
        TripCardView(
            trip: trip,
            distanceToNextStop: trip.nextStop.flatMap { formattedDistance(to: $0.coordinate) },
            onTap: { startTrip(trip) },
            onEdit: { openedList = .trip(trip.id) },
            onArchive: { trip.isArchived = true },
            onDelete: {
                tripDeletion = TripEditing.deletionRequest(for: trip, isDriving: session.activeTripID == trip.id)
            }
        )
    }

    private func deleteTrip(_ id: UUID) {
        guard let trip = trips.first(where: { $0.id == id }) else { return }
        do {
            try TripEditing.delete(trip, context: modelContext, session: session)
        } catch {
            problem = .notDeleted("trip")
        }
    }

    private func deletePlace(_ id: UUID) {
        guard let place = pinnedLocations.first(where: { $0.id == id }) else { return }
        modelContext.delete(place)
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            problem = .notDeleted("place")
        }
    }

    // MARK: - Trip Navigation

    /// The arrival card was tapped: a finished trip's card dismisses; between
    /// legs the driver takes over and gets the next-leg prompt.
    private func tripArrivalCardTapped(_ notice: TripArrivalNotice) {
        if notice.tripCompleted {
            withAnimation(.easeOut(duration: 0.25)) { session.dismissTripArrival() }
        } else {
            session.pauseForNextLegChoice()
        }
    }

    private func arrivalCardSpot(_ notice: TripArrivalNotice, on screen: NavScreen) -> TripArrivalCardSpot {
        guard let drive = session.drive, !showsCompanion else { return .overHome(on: screen) }
        let names = [notice.arrivedStopName, activeTrip?.currentStop?.name].compactMap { $0 }
        let lines = names.map { NavDisplay.lineCount($0, perLine: screen.titleCharacters) }.max() ?? 1
        let badges = RoutePreferences.resolve(commute: activeCommute)
            .labels(for: drive.plan, lacksLiveTraffic: session.lacksLiveTraffic)
        return .overDrive(
            NavContent(
                titleLines: min(lines, screen.titleLines), hasTrip: true, hasBadge: !badges.isEmpty,
                hasNowPlaying: showNowPlayingBar && NowPlayingService.shared.hasNowPlaying
            ),
            on: screen
        )
    }

    // MARK: - Trip Context (Overlay + Live Activity)

    /// Leg counter + trip-aware remaining summary for the nav overlay.
    private func tripNavContext(engine: NavigationEngine) -> TripNavContext? {
        // The trip has already moved on; the screen is still about the stop just reached.
        if engine.hasArrived, let context = session.drive?.context, let leg = context.leg {
            return TripNavContext(
                tripName: leg.tripName, legIndex: leg.legIndex, totalLegs: leg.totalLegs,
                nextStopName: context.destinationName, remainingSummary: nil
            )
        }
        guard let trip = activeTrip, let stop = trip.currentStop else { return nil }
        return TripNavContext(
            tripName: trip.name,
            legIndex: trip.legNumber,
            totalLegs: trip.orderedStops.count,
            nextStopName: stop.name,
            remainingSummary: tripRemainingSummary(trip: trip, currentStop: stop, engine: engine)
        )
    }

    /// Trip-aware ETA: the engine's live ETA for the current leg plus
    /// estimates for the legs after it — saved route durations when present,
    /// straight-line estimates otherwise. No extra direction requests fire.
    private func tripRemainingSummary(trip: Trip, currentStop: TripStop, engine: NavigationEngine) -> String? {
        let remaining = trip.remainingStops
        guard !remaining.isEmpty else { return nil }

        var legs: [TripProgression.LegEstimate] = []
        var previous = currentStop
        for stop in remaining {
            let meters = CLLocation(latitude: previous.latitude, longitude: previous.longitude)
                .distance(from: CLLocation(latitude: stop.latitude, longitude: stop.longitude))
            legs.append(TripProgression.LegEstimate(
                savedDurationSeconds: stop.savedRoute?.typicalDurationSeconds ?? liveSeconds(from: previous, to: stop),
                straightLineMeters: meters
            ))
            previous = stop
        }

        let total = TripProgression.remainingTripSeconds(
            currentLegSeconds: engine.etaSeconds,
            remainingLegs: legs
        )
        let stops = remaining.count == 1 ? "1 more stop" : "\(remaining.count) more stops"
        return "\(TripProgression.remainingText(seconds: total, legs: legs)) \u{00B7} \(stops)"
    }

    /// Apple's time for the next leg, once it has been asked for.
    private func liveSeconds(from: TripStop, to: TripStop) -> TimeInterval? {
        guard let leg = session.nextLeg, leg.to.latitude == to.latitude, leg.to.longitude == to.longitude,
              RouteGeometry.haversineDistance(from: leg.from, to: from.coordinate) <= KeptLeg.usableMeters
        else { return nil }
        return leg.seconds
    }

    // MARK: - Resume Trip Banner

    /// The trip driven last, offered for a week.
    private var resumableTrip: Trip? {
        guard !isNavigating, activeTrip == nil else { return nil }
        return trips.filter { $0.offersResume() }
            .max { ($0.lastNavigatedAt ?? .distantPast) < ($1.lastNavigatedAt ?? .distantPast) }
    }

    private func resumeTripBanner(_ trip: Trip) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "point.topleft.down.curvedto.point.bottomright.up.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(SteddiTheme.accent)

            VStack(alignment: .leading, spacing: 2) {
                Text("Resume \(trip.name)")
                    .font(SteddiTheme.heading(14))
                    .foregroundStyle(SteddiTheme.textPrimary)
                HStack(spacing: 4) {
                    Text("Next: stop \(trip.legNumber) of \(trip.orderedStops.count)")
                    if let last = trip.lastNavigatedAt {
                        Text("·")
                        Text(last.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                .font(SteddiTheme.body(12, highContrast: highContrast))
                .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
            }

            Spacer()

            Button {
                startTrip(trip)
            } label: {
                Text("Resume")
                    .font(SteddiTheme.heading(13))
                    .foregroundStyle(SteddiTheme.onAccent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    // onAccent is computed to clear AA against accentBrand (the
                    // raw brand hue), not the surface-adaptive text-safe accent —
                    // filling with accent would be onAccent-on-text-safe-accent,
                    // a ~3:1 dark-on-darkened pairing in light theme.
                    .background(SteddiTheme.accentBrand, in: Capsule())
                    // 13pt label + 2x7pt padding is ~31pt tall; floor the hit area
                    // to the 44pt minimum (matches the New Commute pill).
                    .frame(minHeight: 44)
                    .contentShape(Capsule())
            }
            .accessibilityLabel("Resume trip")

            Button {
                trip.resumeDismissedAt = Date()
                try? modelContext.save()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(SteddiTheme.textMuted)
                    .frame(width: 28, height: 28)
                    .background(SteddiTheme.surfaceSecondary, in: Circle())
                    // 28pt glyph, 44pt tap target.
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .accessibilityLabel("Dismiss resume banner")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium)
                .fill(SteddiTheme.surfacePrimary.opacity(0.95))
                .overlay(
                    RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium)
                        .stroke(SteddiTheme.accent.opacity(0.2), lineWidth: 1)
                )
                .floatingShadow()
        }
        .padding(.horizontal, 16)
    }

    // MARK: - Loading Overlay

    private var routeLoadingOverlay: some View {
        VStack(spacing: 16) {
            ProgressView()
                .tint(SteddiTheme.accent)
            Text(activeTrip?.currentStop.map { "Finding the route to \($0.name)" } ?? "Finding your route…")
                .font(SteddiTheme.heading(16))
                .foregroundStyle(SteddiTheme.textPrimary)
            Button("Cancel") { _ = session.end(.userEnded) }
                .font(SteddiTheme.body(16))
                .foregroundStyle(SteddiTheme.accent)
                .frame(minWidth: 88, minHeight: 44)
        }
        .padding(32)
        .background {
            RoundedRectangle(cornerRadius: SteddiTheme.radiusCard)
                .fill(SteddiTheme.surfacePrimary.opacity(0.95))
                .floatingShadow()
        }
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "mappin.and.ellipse")
                .font(.title2)
                .foregroundStyle(SteddiTheme.accent)
            Text("No pinned locations yet")
                .font(SteddiTheme.heading(16))
                .foregroundStyle(SteddiTheme.textPrimary)
            Text("Long press the map or search to save a place")
                .font(SteddiTheme.body(14))
                .foregroundStyle(SteddiTheme.textSecondary)
                .multilineTextAlignment(.center)
        }
    }

    /// Save a searched place: open the category + icon picker seeded from the
    /// result rather than inserting blindly, so every saved place gets a
    /// category.
    private func pinLocation(from result: GeocodingResult) {
        addPlaceCoordinate = result.coordinate
        addPlaceName = result.name
        addPlaceAddress = result.address.isEmpty ? nil : result.address
        addPlaceCategory = .other
        showAddPlaceFlow = true
    }

    private func startCurrentLocationAddFlow() {
        guard !isResolvingCurrentLocation else { return }
        isResolvingCurrentLocation = true
        Task {
            defer { isResolvingCurrentLocation = false }
            if locationService.wasNeverAsked { locationService.requestPermission() }
            guard let location = await locationService.freshLocation(maxAge: 60) else {
                problem = .noPosition(LocationProblem.access(
                    locationService.authorizationStatus, isReducedAccuracy: locationService.isReducedAccuracy
                ) ?? .waiting)
                return
            }

            let coord = location.coordinate
            var resolvedAddress: String?
            var resolvedName = "Current Location"
            if let placemark = try? await CLGeocoder().reverseGeocodeLocation(location).first {
                let parts = [
                    placemark.subThoroughfare, placemark.thoroughfare,
                    placemark.locality, placemark.administrativeArea
                ].compactMap { $0 }
                if !parts.isEmpty { resolvedAddress = parts.joined(separator: " ") }
                if let name = placemark.name, !name.isEmpty { resolvedName = name }
            }

            addPlaceCoordinate = coord
            addPlaceName = resolvedName
            addPlaceAddress = resolvedAddress
            addPlaceCategory = .other
            showAddPlaceFlow = true
        }
    }

    // MARK: - Category Migration

    /// One-time backfill: pins persisted before the `category` field existed are
    /// stamped with the property's declared default by SwiftData's lightweight
    /// migration. That default is "" (see `PinnedLocation.category`) precisely so
    /// this `.isEmpty` trigger is reachable — a non-empty default would migrate
    /// legacy pins to a concrete category and silently defeat the backfill. Infer
    /// a category from each empty pin's icon (falling back to "other"). Idempotent:
    /// once backfilled a pin's category is non-empty, so subsequent launches — and
    /// any category the user set themselves — are left untouched.
    private func migrateExistingPinsToCategories() {
        var changed = false
        for pin in pinnedLocations where pin.category.isEmpty {
            pin.category = PinnedLocationCategoryMigration.inferredKey(forIcon: pin.icon)
            changed = true
        }
        if changed { try? modelContext.save() }
    }
}

// MARK: - Sheet Tab Label (testable)

/// One Commutes/Places/Trips tab label, shared by the portrait bottom-sheet tab
/// bar and the landscape sidebar. Primary top-level navigation, so the tappable
/// area is expanded to Apple's 44×44pt HIG minimum WITHOUT growing the visible
/// label/pill — the `.frame(minHeight: 44).contentShape(Rectangle())` is applied
/// AFTER the optional active-pill background so the pill keeps its size. Lives
/// outside HomeView (which needs a full SwiftData/environment) so the 44pt hit
/// target is regression-testable in isolation, mirroring NowPlayingMiniBar's
/// `playPauseButton`.
struct HomeSheetTabLabel<Background: View>: View {
    let title: String
    let font: Font
    let color: Color
    /// Active-pill background layered behind the label before the hit-area
    /// expansion. `EmptyView` for the landscape tabs (no pill).
    @ViewBuilder var background: () -> Background

    var body: some View {
        Text(title)
            .font(font)
            .foregroundStyle(color)
            // Shrink-to-fit on one line so large Dynamic Type doesn't wrap/clip.
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background { background() }
            // Expand to the 44pt minimum tap target (after the pill background so
            // the visible pill keeps its size), matching the gear / New Commute
            // expansions elsewhere in HomeView.
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}

// MARK: - Category Migration (testable)

/// Pure mapping from a legacy pin's SF Symbol to a category key. Lives outside
/// the view so it can be unit-tested without a SwiftData context.
enum PinnedLocationCategoryMigration {
    /// Category key inferred from an icon, defaulting to "other" for unmapped
    /// symbols.
    static func inferredKey(forIcon icon: String) -> String {
        (PlaceCategory.inferred(fromIcon: icon) ?? .other).key
    }
}

// MARK: - Expanded Search

private struct ExpandedSearchView: View {
    let currentLocation: CLLocationCoordinate2D?
    /// Seeds the query field (e.g. from a `steddi://search?q=` deep link). Empty
    /// for a manual open. Applied once on appear.
    var initialQuery: String = ""
    let onSelectResult: (GeocodingResult) -> Void
    let onPinResult: (GeocodingResult) -> Void
    let onDismiss: () -> Void

    @Environment(\.modelContext) private var modelContext
    @State private var query = ""
    @State private var search = PlaceSearch()
    @State private var selectedResult: GeocodingResult?
    @FocusState private var isSearchFocused: Bool

    private var results: [GeocodingResult] { search.results }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: onDismiss) {
                    Image(systemName: "arrow.left")
                        .font(.body.weight(.medium))
                        .foregroundStyle(SteddiTheme.accent)
                        // Icon-only glyph is ~22pt; expand the hit area to the
                        // 44pt minimum while keeping the glyph's size (matches the
                        // clear button below). This is the only way out of search.
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Close search")

                TextField("Search an address", text: $query)
                    .font(SteddiTheme.body(17))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .focused($isSearchFocused)
                    .autocorrectionDisabled()
                    .onChange(of: query) { _, newValue in
                        look(for: newValue)
                    }

                if !query.isEmpty {
                    Button {
                        query = ""
                        search.clear()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(SteddiTheme.textMuted)
                            // Icon-only glyph is ~22pt; expand the hit area to
                            // the 44pt minimum while keeping the glyph's size.
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background {
                Capsule()
                    .fill(SteddiTheme.surfacePrimary)
                    .overlay(Capsule().stroke(SteddiTheme.accent.opacity(0.25), lineWidth: 1))
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)

            if let selected = selectedResult {
                SearchResultActionCard(
                    name: selected.name,
                    address: selected.address,
                    distanceText: formattedDistance(to: selected),
                    onNavigate: { onSelectResult(selected) },
                    onSave: { onPinResult(selected) },
                    onCancel: {
                        withAnimation(.easeOut(duration: 0.2)) { selectedResult = nil }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if !results.isEmpty {
                ScrollView {
                    VStack(spacing: 2) {
                        if let message = search.message {
                            Text(message)
                                .font(SteddiTheme.body(14))
                                .foregroundStyle(SteddiTheme.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                        }
                        ForEach(results) { result in
                            Button {
                                withAnimation(.easeOut(duration: 0.2)) { selectedResult = result }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "mappin")
                                        .font(.body)
                                        .foregroundStyle(SteddiTheme.accent)
                                        .frame(width: 32)

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(result.name)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(SteddiTheme.textPrimary)
                                        if !result.address.isEmpty && result.address != result.name {
                                            Text(result.address)
                                                .font(.caption)
                                                .foregroundStyle(SteddiTheme.textSecondary)
                                                .lineLimit(1)
                                        }
                                    }

                                    Spacer()

                                    if let distanceText = formattedDistance(to: result) {
                                        Text(distanceText)
                                            .font(SteddiTheme.mono(12))
                                            .foregroundStyle(SteddiTheme.textMuted)
                                    }

                                    Button { onPinResult(result) } label: {
                                        Image(systemName: "mappin.circle.fill")
                                            .font(.title3)
                                            .foregroundStyle(SteddiTheme.accent)
                                            // Icon-only glyph is ~20pt; expand the
                                            // hit area to the 44pt minimum so it's
                                            // tappable next to the row's own action.
                                            .frame(width: 44, height: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Pin location")
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                            }
                            .buttonStyle(.plain)

                            if result.id != results.last?.id {
                                Divider()
                                    .background(SteddiTheme.surfaceElevated)
                                    .padding(.leading, 60)
                            }
                        }
                    }
                    .padding(.top, 8)
                }
                .background {
                    RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium)
                        .fill(SteddiTheme.surfacePrimary.opacity(0.95))
                        .overlay(RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium).stroke(SteddiTheme.accent.opacity(0.08), lineWidth: 1))
                        .floatingShadow()
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .frame(maxHeight: 360)
                .transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .top)))
            } else if search.status == .searching {
                ProgressView()
                    .tint(SteddiTheme.accent)
                    .padding(.top, 24)
            } else if let message = search.message {
                // The empty-state string floats over the live map, so back it with
                // the same surface the results card uses (surfacePrimary wash +
                // hairline stroke + soft shadow) and draw it in textSecondary, which
                // clears AA on that solid surface — textMuted alone over bare
                // cartography washed out on bright tiles.
                Text(message)
                    .font(SteddiTheme.body(14))
                    .foregroundStyle(SteddiTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .background {
                        RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium)
                            .fill(SteddiTheme.surfacePrimary.opacity(0.95))
                            .overlay(RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium).stroke(SteddiTheme.accent.opacity(0.08), lineWidth: 1))
                            .floatingShadow()
                    }
                    .padding(.top, 24)
            }
        }
        .onAppear {
            // Seed from a deep link before focusing so the field opens pre-filled
            // and the results populate immediately. The `query` onChange fires the
            // debounced search; run it directly too so it isn't missed if the
            // assignment doesn't register as a change.
            if !initialQuery.isEmpty, query.isEmpty {
                query = initialQuery
                look(for: initialQuery)
            }
            DispatchQueue.main.async { isSearchFocused = true }
        }
    }

    private func look(for text: String) {
        search.search(text, near: currentLocation) { PlaceSearch.kept(in: modelContext) }
    }

    private func formattedDistance(to result: GeocodingResult) -> String? {
        guard let currentLocation else { return nil }
        let from = CLLocation(latitude: currentLocation.latitude, longitude: currentLocation.longitude)
        let to = CLLocation(latitude: result.coordinate.latitude, longitude: result.coordinate.longitude)
        return MeasurementUnit.current.formatNavDistance(meters: from.distance(from: to))
    }
}

// MARK: - Add Location Sheet

private struct AddLocationSheet: View {
    let coordinate: CLLocationCoordinate2D?
    /// Reverse-geocoded address shown as context (e.g. from current-location flow).
    var prefilledAddress: String? = nil
    /// Suggested name to seed the field (e.g. a search result's name).
    var prefilledName: String? = nil
    /// Pre-selected category (e.g. inferred from a search result or save flow).
    var initialCategory: PlaceCategory = .other

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue
    @State private var name = ""
    @State private var selectedIcon = "mappin.circle.fill"
    @State private var selectedCategory: PlaceCategory = .other
    @State private var didSeed = false

    /// A presented sheet gets its own presentation context and does not reliably
    /// inherit the presenter's `.preferredColorScheme`, so pin the app theme here
    /// too — otherwise this sheet renders in the device appearance and mismatches
    /// the rest of Steddi when the chosen theme differs from the device.
    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    var body: some View {
        NavigationStack {
            SteddiForm {
                Section { TextField("Location name", text: $name) }
                Section("Category") {
                    categoryPicker
                }
                Section("Icon") {
                    PlaceIconPickerView(selectedIcon: $selectedIcon, category: selectedCategory)
                }
                if let address = prefilledAddress, !address.isEmpty {
                    Section("Address") {
                        Text(address).foregroundStyle(.secondary)
                    }
                } else if let coord = coordinate {
                    Section {
                        HStack { Text("Latitude"); Spacer(); Text(String(format: "%.4f", coord.latitude)).foregroundStyle(.secondary) }
                        HStack { Text("Longitude"); Spacer(); Text(String(format: "%.4f", coord.longitude)).foregroundStyle(.secondary) }
                    }
                }
            }
            .navigationTitle("Pin Location")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") { save(); dismiss() }
                        .fontWeight(.semibold)
                        .disabled(name.isEmpty || coordinate == nil)
                }
            }
            .onAppear {
                guard !didSeed else { return }
                didSeed = true
                if let prefilledName, name.isEmpty { name = prefilledName }
                selectedCategory = initialCategory
                selectedIcon = initialCategory.symbol
            }
        }
        .preferredColorScheme(resolvedColorScheme)
    }

    private var categoryPicker: some View {
        Picker("Category", selection: $selectedCategory) {
            ForEach(PlaceCategory.allCategories) { category in
                Label(category.displayName, systemImage: category.symbol)
                    .tag(category)
            }
        }
        .onChange(of: selectedCategory) { _, newValue in
            // Default the icon to the category's symbol when the user hasn't
            // deliberately picked one outside the new category's set.
            selectedIcon = newValue.symbol
        }
    }

    private func save() {
        guard let coord = coordinate else { return }
        modelContext.insert(PinnedLocation(
            name: name,
            latitude: coord.latitude,
            longitude: coord.longitude,
            address: prefilledAddress,
            icon: selectedIcon,
            category: selectedCategory.key
        ))
        // Persist explicitly so the new pin is durable the moment the user
        // commits — relying on SwiftData autosave can lose it to suspension or
        // an OOM kill before the next run-loop tick. Matches the explicit save
        // for the same PinnedLocation type in LocationPickerView and the
        // other write paths in this view.
        do {
            try modelContext.save()
        } catch {
            print("[STEDDI] failed to save PinnedLocation: \(error.localizedDescription)")
        }
    }
}

#Preview {
    HomeView()
        .modelContainer(for: PinnedLocation.self, inMemory: true)
        .environment(LocationService())
        .environment(PendingCommuteStartStore())
}

extension Trip {
    /// Ends the trip for good. `completedAt` stays empty, because the stops left were never driven to.
    func endHere() {
        currentStopId = nil
        isArchived = true
    }
}

extension PinnedLocation {
    var deletionRequest: DeletionRequest {
        DeletionRequest(
            id: id, title: "Delete \u{201C}\(name)\u{201D}?",
            message: deletionWarning ?? "No commute uses it. You can add it again from search or the map."
        )
    }
}

/// Where the arrival card goes so that it covers neither the turn banner nor Home's search field.
struct TripArrivalCardSpot: Equatable {
    var leading = 0.0
    var top: Double
    var width: Double

    static func overHome(on screen: NavScreen) -> TripArrivalCardSpot {
        guard screen.isLandscape else { return TripArrivalCardSpot(top: 130, width: screen.width) }
        let sidePanel = 324.0
        return TripArrivalCardSpot(
            leading: sidePanel, top: 16, width: min(420, screen.width - sidePanel - Double(screen.insets.trailing))
        )
    }

    /// Portrait: under the banner and the rows below it. Landscape: under the rows of the other column.
    static func overDrive(_ content: NavContent, on screen: NavScreen) -> TripArrivalCardSpot {
        var bannerOnly = content
        bannerOnly.hasTrip = false
        bannerOnly.hasBadge = false
        bannerOnly.hasNowPlaying = false
        let plan = NavLayout.plan(content, on: screen)
        guard screen.isLandscape else {
            let rows = plan.used - NavLayout.plan(bannerOnly, on: screen).used
            let banner = NavLayout.bannerHeight(content, titleLines: plan.titleLines, on: screen)
            return TripArrivalCardSpot(top: screen.top + banner + rows + 8, width: screen.width)
        }
        let leading = screen.leading + screen.bannerWidth + 12
        let rows = (content.hasTrip ? screen.line(.street) + 26 : 0) + (content.hasBadge ? screen.line(.street) + 20 : 0)
        return TripArrivalCardSpot(
            leading: leading, top: screen.top + rows + 8, width: screen.width - screen.trailing - leading
        )
    }
}

/// Something asked for on Home that did not work.
struct HomeProblem: Equatable {
    let title: String
    let message: String
    var isFixedInSettings = false

    static func link(_ message: String) -> HomeProblem {
        HomeProblem(title: "Couldn’t Open Link", message: message)
    }

    static let notEnded = HomeProblem(
        title: "The trip wasn’t ended", message: "Steddi couldn’t save the change. The trip is paused."
    )

    static func noPosition(_ cause: LocationProblem) -> HomeProblem {
        HomeProblem(
            title: "Couldn’t Use Your Location", message: cause.phoneMessage,
            isFixedInSettings: cause == .off || cause == .approximate
        )
    }

    static func notDeleted(_ thing: String) -> HomeProblem {
        HomeProblem(title: "The \(thing) wasn’t deleted", message: "Steddi couldn’t save the change. Try again.")
    }
}

/// Something else is on screen: what is asked for now shows once that is gone, and is not taken as dismissed.
@MainActor
extension Binding {
    func waiting<Item>(while isBlocked: @escaping @MainActor () -> Bool) -> Binding<Item?> where Value == Item? {
        Binding<Item?>(
            get: { isBlocked() ? nil : wrappedValue },
            set: { if !isBlocked() { wrappedValue = $0 } }
        )
    }

    func waiting(while isBlocked: @escaping @MainActor () -> Bool) -> Binding<Bool> where Value == Bool {
        Binding<Bool>(
            get: { !isBlocked() && wrappedValue },
            set: { if !isBlocked() { wrappedValue = $0 } }
        )
    }
}

/// The round glass control beside the search field, for a button that brings its own label.
private struct MapCircleButtonStyle: ButtonStyle {
    let diameter: CGFloat
    let font: Font
    var color: Color?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.iconOnly)
            .font(font)
            .foregroundStyle(color ?? SteddiTheme.warmRedText)
            .legibleOverMap()
            .frame(width: diameter, height: diameter)
            .mapGlassScrim(in: .circle)
            .steddiGlass(tint: nil, interactive: true, in: .circle)
            .frame(width: 44, height: 44)
            .contentShape(Circle())
    }
}
