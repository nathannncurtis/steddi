import SwiftUI
import SwiftData
import MapKit
import CoreLocation

/// Home's top row in portrait. Setup's last animation lands on its search field.
enum HomeTopBar {
    static let inset: CGFloat = 8
    static let margin: CGFloat = 16
    static let gap: CGFloat = 12
    static let button: CGFloat = 44
    static let buttonsWidth = 2 * (button + gap)

    /// From the top edge of the screen. A phone without a notch still keeps its clock clear.
    static func top(below safeArea: CGFloat) -> CGFloat { max(safeArea, 20) }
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

/// Building the page reads the whole recorded drive, so it is built once and not each time Home is drawn.
private struct SaveRoutePage: View, Equatable {
    let id: UUID
    let drive: DriveRecord
    let builtLine: MatchedRoute?
    let onEditRoute: (MatchedRoute?) -> Void

    nonisolated static func == (a: SaveRoutePage, b: SaveRoutePage) -> Bool { a.id == b.id }

    var body: some View {
        PostArrivalSheet(drive: drive, builtLine: builtLine, answers: .shared, onEditRoute: onEditRoute)
    }
}

struct HomeView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(LocationService.self) private var locationService
    @Environment(NavigationStateManager.self) private var navStateManager
    @Environment(PendingCommuteStartStore.self) private var pendingCommuteStart
    @Environment(PendingUIRouteStore.self) private var pendingUIRoute
    @Query(sort: PinnedLocation.listOrder) private var pinnedLocations: [PinnedLocation]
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

    @State private var cameToFront = Date()
    /// When the app left the screen. Nil once something outside it has asked for a screen.
    @State private var leftAt: Date?
    @State private var cardTurns = CommuteCardTurns()
    /// The commute that was tapped while its card was still finding out which way.
    @State private var heldCommuteID: UUID?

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

    @State private var afterDriveHold = AfterDriveHold()
    private var preview: DrivePreview? { session.openPreview?.preview }
    // Camera state
    @State private var is3DNav = true

    // UI state
    @State private var showSettings = false
    @State private var search = HomeSearch()
    @State private var showAddLocation = false
    // Save Place flow — seeds AddLocationSheet from a search result or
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
    /// What the driving screen and the upright home panel cover of the map.
    @State private var driveCover = MapCover()
    @State private var panelHeight: CGFloat = 0
    /// The card that was just saved, outlined until it has been seen.
    @State private var newCard: HomeCard?
    /// What the drive being looked for was asked with, so its card can show that it is working.
    @State private var askedFor: DriveStartRequest?
    @State private var routeBoxShownAt: Date?
    /// Where the room above the keyboard ends, in screen points.
    @State private var keyboardTop: CGFloat = .infinity
    @State private var safeArea = EdgeInsets(top: 54, leading: 0, bottom: 34, trailing: 0)
    /// Two whole cards and the top of a third.
    @ScaledMetric(relativeTo: .body) private var scaledListHeight: CGFloat = 176

    private static let sidePanelWidth: CGFloat = 280
    private static let widestSideInset: CGFloat = 44
    /// Clears the notch or island; a phone without one needs nothing.
    private var sideInset: CGFloat { min(safeArea.leading, Self.widestSideInset) }
    private static let panelRowHeight: CGFloat = 60
    private var panelListHeight: CGFloat { min(max(scaledListHeight, 176), 280) }

    private var mapCover: MapCover {
        if session.isDriving { return driveCover }
        return isLandscape
            ? MapCover(leading: Self.sidePanelWidth + sideInset) : MapCover(bottom: panelHeight + safeArea.bottom)
    }

    @State private var emergency = DriveEmergencyScreen.shared
    /// True from when Emergency slides in until it has slid out again.
    @State private var emergencyIsOnScreen = false

    @State private var forms = OpenForms.shared
    /// True from when a page slides in until it has slid out again. iOS shows no alert or question meanwhile.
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
        return (MeasurementUnit(rawValue: units) ?? .miles).formatNavDistance(meters: meters)
    }

    // The question after a card was tapped and no position came
    @State private var showDirectionPicker = false
    @State private var directionPickerCommute: Commute?

    // Post-arrival → route planner handoff
    @State private var showRoutePlanner = false
    @State private var routePlannerCommute: Commute?
    @State private var routePlannerDirection: CommuteDirection?
    @State private var plannerSaved = false
    @State private var saveReturn = RouteSaveReturn()

    // Donation milestone prompts
    @AppStorage("appInstalledAt") private var appInstalledAt: Double = 0
    @AppStorage("lastMilestoneShown") private var lastMilestoneShown: Double = 0
    @AppStorage("milestoneDonationDismissCount") private var milestoneDonationDismissCount: Int = 0
    @State private var showMilestoneDonation = false

    @State private var problem: HomeProblem?

    /// Ids, not models: reading a trip after its delete is saved crashes.
    private enum OpenedList: Identifiable, Hashable {
        case commutes, newCommute, commute(UUID), trips, trip(UUID)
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
            watcher
            Color.clear
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { keyboardTop = $0 }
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

    private var withDriveWatch: some View {
        screens
        .task(id: navStateManager.isCarPlayActive && session.isDriving) { await watchCarMap() }
        .task(id: afterDriveHold.until) {
            guard let until = afterDriveHold.until else { return }
            try? await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow)))
            if !Task.isCancelled { afterDriveHold.finish() }
        }
        .onChange(of: session.isDriving) { _, isDriving in
            if !isDriving, !UIAccessibility.isVoiceOverRunning { afterDriveHold.start(at: Date()) }
        }
    }

    private var withWatchers: some View {
        withDriveWatch
        .onAppear {
            locationService.startUpdating()
            migrateExistingPinsToCategories()
            CommuteEditing.updateAutomaticNames(in: modelContext)
            syncDrivePresentation()
            checkMilestoneDonation()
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
        .modifier(WayAroundQuestion(isHidden: {
            isEmergencyShowing || pageIsUp || postArrivalDrive != nil || saveReturn.isPlanning
                || !(session.phase == .idle || session.phase == .arrived)
        }, answered: presentRoadConditionReconfirmIfNeeded))
        .modifier(FailedStartAlert(isHidden: { session.awaitingNextLeg || isEmergencyShowing || pageIsUp }) { run($0, preview: $1) })
    }

    private var withRouteChoice: some View {
        withWatchers
        .confirmationDialog(
            "Where are you headed?",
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
        )), onDismiss: pageClosed) {
            if let preview, !preview.routes.isEmpty {
                RoutePreviewView(
                    preview: preview,
                    onStart: { index in
                        beginPreviewed(index, from: preview)
                    },
                    onCancel: {
                        session.closePreview()
                    },
                    onSelect: { session.selectPreviewed($0) },
                    onReturn: { picked in
                        guard let newer = await session.newerPreview(than: preview), self.preview != nil else { return nil }
                        let kept = newer.index(of: preview.routes[picked()])
                        session.showPreview(newer)
                        session.selectPreviewed(kept)
                        return kept
                    }
                )
                .onAppear { pageIsUp = true }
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
            pageClosed()
        }) {
            DonationView()
                .onAppear { pageIsUp = true }
        }
        .sheet(isPresented: afterEmergency($showAddLocation), onDismiss: {
            homeMap.unmark()
            pageClosed()
        }) {
            AddLocationSheet(coordinate: longPressCoordinate, looksUpAddress: true)
                .onAppear { pageIsUp = true }
                .presentationDetents([.medium])
        }
        .sheet(isPresented: afterEmergency($showAddPlaceFlow), onDismiss: pageClosed) {
            AddLocationSheet(
                coordinate: addPlaceCoordinate,
                prefilledAddress: addPlaceAddress,
                prefilledName: addPlaceName,
                initialCategory: addPlaceCategory
            )
            .onAppear { pageIsUp = true }
            .presentationDetents([.medium, .large])
        }
        .sheet(item: itemAfterEmergency($openedList), onDismiss: pageClosed) { list in
            Group {
                switch list {
                case .commutes: NavigationStack { CommuteListView() }
                case .newCommute: NewCommuteSheet().keepsPageOpen()
                case .commute(let id):
                    if let commute = commutes.first(where: { $0.id == id }) {
                        NavigationStack {
                            CommuteDetailView(commute: commute)
                                .toolbar {
                                    ToolbarItem(placement: .topBarLeading) {
                                        Button("Done") { openedList = nil }
                                    }
                                }
                        }
                    }
                case .trips: NavigationStack { TripListView() }
                case .trip(let id):
                    if let trip = trips.first(where: { $0.id == id }) {
                        NavigationStack { TripEditorView(trip: trip, showsDone: true) }
                    }
                }
            }
            .onAppear { pageIsUp = true }
        }
        .fullScreenCover(isPresented: afterEmergency($showTripPlanner), onDismiss: pageClosed) {
            TripPlannerView()
                .onAppear { pageIsUp = true }
        }
    }

    private var withTripPages: some View {
        withPages
        .sheet(isPresented: afterEmergency(Binding(
            get: { session.awaitingNextLeg },
            set: { if !$0, session.awaitingNextLeg { _ = session.end(.tripPaused) } }
        )), onDismiss: pageClosed) {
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
                .onAppear { pageIsUp = true }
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
                Button("To \(commute.origin?.name ?? "Start")") {
                    startCommute(commute, direction: .destinationToOrigin)
                }
                Button("To \(commute.destination?.name ?? "Destination")") {
                    startCommute(commute, direction: .originToDestination)
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private var withRoutePages: some View {
        withTripPages
        .sheet(item: itemAfterEmergency(savePageDrive), onDismiss: {
            // Emergency only covers the sheet, and it comes back.
            guard postArrivalDrive == nil else { return }
            if saveReturn.isPlanning { showRoutePlanner = true } else { finishRouteSave() }
            if postArrivalDrive == nil { pageClosed() }
        }) { drive in
            SaveRoutePage(id: drive.id, drive: drive, builtLine: saveReturn.line(for: drive.id)) { line in
                guard let commute = drive.associatedCommute else { return }
                routePlannerCommute = commute
                routePlannerDirection = drive.direction
                plannerSaved = false
                saveReturn.plan(insteadOf: drive.id, line: line)
            }
            .equatable()
            .onAppear { pageIsUp = true }
            .presentationDetents([.large])
        }
        .sheet(isPresented: afterEmergency($showRoadConditionReconfirm), onDismiss: pageClosed) {
            RoadConditionReconfirmSheet(conditions: reconfirmConditions)
                .onAppear { pageIsUp = true }
                .presentationDetents([.medium])
        }
        .fullScreenCover(isPresented: afterEmergency($showRoutePlanner), onDismiss: {
            guard !showRoutePlanner else { return }
            defer { if postArrivalDrive == nil { pageClosed() } }
            guard saveReturn.isPlanning else { return }
            let planned = saveReturn.driveID
            let driveID = saveReturn.plannerClosed(saved: plannerSaved, isDriving: session.drive != nil)
            if let driveID, let drive = record(of: driveID) {
                postArrivalDrive = drive
            } else {
                if let planned { RouteSaveAnswers.shared.setAside(driveID: planned) }
                finishRouteSave()
            }
        }) {
            if let commute = routePlannerCommute {
                RoutePlannerView(commute: commute, direction: routePlannerDirection, onSaved: { plannerSaved = true })
                    .onAppear { pageIsUp = true }
            }
        }
        .alert(
            problem?.title ?? "",
            isPresented: afterEmergency(Binding(
                get: { problem != nil },
                set: { if !$0 { problem = nil } }
            )).waiting(while: { pageIsUp }),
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

    /// Another app or a call can cover the map in the car, and then the phone shows it.
    private func watchCarMap() async {
        navStateManager.phoneHasMap = false
        guard navStateManager.isCarPlayActive, session.isDriving else { return }
        var cover = CarMapCover()
        while !Task.isCancelled {
            let engine = session.drive?.engine
            let speed = (engine?.currentSpeedMph ?? 0) / 2.23694
            let toTurn: Double? = engine.flatMap { $0.stepDistance.isEmpty || speed < 1 ? nil : $0.stepDistanceRaw / speed }
            cover.update(isCovered: CarScreens.shared.isMapCovered, secondsToTurn: toTurn, at: Date())
            if navStateManager.phoneHasMap != cover.isPhoneShowingMap {
                navStateManager.phoneHasMap = cover.isPhoneShowingMap
            }
            try? await Task.sleep(for: .seconds(0.5))
        }
    }

    /// Draws nothing: the room around the notch, the app coming to the front and the search left open.
    private var watcher: some View {
        Color.clear
            .ignoresSafeArea(.keyboard)
            .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { safeArea = $0 }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                cameToFront = Date()
                startFreshIfLongAway()
                search.closeIfUntouched()
                startAfterSettings()
                findCar()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                leftAt = Date()
            }
            .onChange(of: locationService.accessProblem) { _, _ in startAfterSettings() }
            .onChange(of: HomeCards(
                commutes: Set(commutes.map(\.id)), places: Set(pinnedLocations.map(\.id)), trips: Set(trips.map(\.id))
            )) { old, new in
                if let added = new.added(to: old) { showNewCard(added) }
            }
            .task(id: seenNewCard) {
                guard seenNewCard != nil else { return }
                try? await Task.sleep(for: .seconds(HomeCards.outlineSeconds))
                if !Task.isCancelled { newCard = nil }
            }
            .task(id: isCalculatingRoute) { await showRouteBox(isCalculatingRoute) }
            .task(id: search.touchedAt) {
                guard search.isOpen else { return }
                try? await Task.sleep(for: .seconds(HomeSearch.keepSeconds + 1))
                if !Task.isCancelled { search.closeIfUntouched() }
            }
    }

    private func startFreshIfLongAway() {
        defer { leftAt = nil }
        guard HomeAbsence.startsFresh(
            leftAt: leftAt, now: Date(), phase: session.phase, isAsking: isFormUp || isAsking,
            hasStartWaiting: pendingCommuteStart.pending != nil || pendingUIRoute.pending != nil
        ) else { return }
        search.close()
        session.closePreview()
        sheetTab = .commutes
        homeMap.recenter()
    }

    /// A question or an alert is waiting for an answer.
    private var isAsking: Bool {
        if session.wayAroundOffer != nil { return true }
        return session.directionQuestion != nil || session.failedStart != nil || session.awaitingNextLeg || showDirectionPicker
            || problem != nil || placeDeletion != nil || tripDeletion != nil || showRoadConditionReconfirm
            || showRoutePlanner || showMilestoneDonation || emergency.visit != nil
    }

    /// Over the home panel, so a card outlined now would not be seen.
    private var isFormUp: Bool {
        showAddLocation || showAddPlaceFlow || showTripPlanner || openedList != nil
            || showSettings || postArrivalDrive != nil
    }

    private var seenNewCard: HomeCard? { isFormUp ? nil : newCard }

    private func showNewCard(_ card: HomeCard) {
        guard session.phase == .idle, preview == nil else { return }
        // The places of a commute or trip may arrive after it.
        if case .place = card, let newCard, newCard.tab != .places { return }
        search.close()
        withAnimation(TransitionKit.quickFade) { sheetTab = card.tab }
        newCard = card
    }

    private func showRouteBox(_ isLooking: Bool) async {
        if isLooking {
            guard routeBoxShownAt == nil else { return }
            try? await Task.sleep(for: .seconds(RouteWait.boxDelay))
            if !Task.isCancelled { routeBoxShownAt = Date() }
        } else if let shownAt = routeBoxShownAt {
            try? await Task.sleep(for: .seconds(RouteWait.remaining(shownAt: shownAt, now: Date())))
            if !Task.isCancelled { routeBoxShownAt = nil }
        }
    }

    private func isWorking(_ card: HomeCard, place: PinnedLocation? = nil) -> Bool {
        isCalculatingRoute && (askedFor.map { card.started($0, place: place) } ?? false)
    }

    /// A parked phone may send no new position by itself, and the commute cards wait for one.
    private func findCar() {
        guard !session.isDriving, locationService.accessProblem == nil else { return }
        Task {
            _ = await locationService.freshLocation(
                maxAge: CommuteCardState.oldestPosition, maxAccuracy: CommuteCardState.roughestPosition
            )
        }
    }

    /// While CarPlay shows the map, the phone lists the turns instead.
    private var showsCompanion: Bool { navStateManager.carHasMap && session.isDriving }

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
                cover: mapCover,
                opensAt: locationService.currentLocation?.coordinate,
                onLongPress: { coord in
                    guard opensPlaceForm else { return }
                    HapticService.shared.fire(.uiToggle)
                    homeMap.mark(coord)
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
                    is3DView: $is3DNav,
                    onSwitchRoute: { routeID in
                        _ = session.switchRoute(to: routeID)
                    },
                    onReportCameraHeading: { kind, coordinate, heading in
                        session.reportCamera(kind, at: coordinate, heading: heading)
                    },
                    commute: activeCommute,
                    direction: activeDirection,
                    tripContext: tripNavContext(engine: drive.engine),
                    onCover: { driveCover = $0 }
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
            if !isNavigating {
                Group {
                    if isLandscape {
                        landscapeLayout
                    } else {
                        portraitLayout
                    }
                }
                .disabled(isCalculatingRoute)
                Color.black.opacity(isCalculatingRoute ? 0.35 : 0)
                    .allowsHitTesting(isCalculatingRoute)
                    .animation(TransitionKit.quickFade, value: isCalculatingRoute)
            }

            // Loading overlay — centered in the ZStack rather than pinned to the
            // bottom alignment guide. Wrapping just the overlay keeps the rest of
            // the bottom-aligned content (sheet, controls) in place.
            if routeBoxShownAt != nil, isCalculatingRoute || !isNavigating {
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
        let startPending = isBusy
            || pendingCommuteStart.pending != nil
            || pendingUIRoute.pending != nil
        if !startPending, daysSinceInstall >= thirtyDays || commuteTrips.count >= 50 {
            showMilestoneDonation = true
        }
    }

    // MARK: - Navigation

    /// A drive, a page or a question of its own is up, or the car moves.
    private var isBusy: Bool {
        if session.phase != .idle || session.drive != nil || session.waitingStart != nil { return true }
        if session.tripArrival != nil || session.failedStart != nil || session.directionQuestion != nil { return true }
        if session.wayAroundOffer != nil || saveReturn.isPlanning { return true }
        if isEmergencyShowing || pageIsUp || preview != nil || postArrivalDrive != nil { return true }
        return (locationService.currentLocation?.speed ?? 0) > 1
    }

    /// Nothing may lie over a drive that starts, except a form that is half filled in.
    private func closePages() {
        search.close()
        session.closePreview()
        showDirectionPicker = false
        showMilestoneDonation = false
        placeDeletion = nil
        tripDeletion = nil
        problem = nil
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
        newCard = nil
        askedFor = request
        Task {
            switch await session.start(request, preview: policy, waits: true) {
            case .needsPreview(let routes):
                session.showPreview(routes)
            case .started, .busy, .needsDirection, .failed:
                break
            }
        }
    }

    /// The driver came back from Settings with location on: the drive asked for before carries on.
    private func startAfterSettings() {
        guard UIApplication.shared.applicationState == .active,
              let failed = session.startAfterSettings(), let request = failed.request else { return }
        run(request, preview: failed.preview)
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

    private func beginPreviewed(_ index: Int, from preview: DrivePreview) {
        session.closePreview()
        guard preview.routes.indices.contains(index) else { return }
        var context = preview.context
        context.preferences = preview.preferences
        session.begin(plan: preview.routes[index].plan(isPicked: index > 0), context: context)
    }

    /// Only the driver closes the page through this. A page already answered has no question left to count.
    private var savePageDrive: Binding<DriveRecord?> {
        Binding(
            get: { postArrivalDrive },
            set: { drive in
                if drive == nil, !saveReturn.isPlanning, let closed = postArrivalDrive {
                    RouteSaveAnswers.shared.swipedAway(driveID: closed.id)
                }
                postArrivalDrive = drive
            }
        )
    }

    /// Mirrors the session's drive into what only this screen shows: map
    /// badges, the camera mode and the save-route sheet.
    private func syncDrivePresentation() {
        if session.drive != nil { search.close() }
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

    /// The driver saved a route or wants none, so the offer is over. One tapped meanwhile comes next.
    private func finishRouteSave() {
        saveReturn = RouteSaveReturn()
        if !presentRouteSave() { presentRoadConditionReconfirmIfNeeded() }
    }

    /// The offer from the drive that just ended, or the one a tapped notification names. A tap counts once.
    /// True while the save-route sheet is up or coming.
    @discardableResult
    private func presentRouteSave() -> Bool {
        guard !saveReturn.isPlanning else { return true }
        let tapped = PendingRouteSaveStore.shared.consume()
        guard let id = Self.routeSaveDrive(
            tapped: tapped, offered: session.routeSaveOffer?.recordID, shown: postArrivalDrive?.id, phase: session.phase
        ) else { return false }
        if id != postArrivalDrive?.id {
            guard let drive = record(of: id) else { return postArrivalDrive != nil }
            if tapped != nil { closePages() }
            postArrivalDrive = drive
        }
        if session.routeSaveOffer.map({ $0.recordID == id }) ?? true { session.clearRouteSaveOffer() }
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
        guard Self.asksAboutRoad(phase: session.phase, saveSheetIsUp: false), session.wayAroundOffer == nil,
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
                    search.open()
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

    /// Without a position the map is not where the car is, and nothing else on this screen says so.
    @ViewBuilder
    private var weatherOrLocationOff: some View {
        switch locationService.accessProblem {
        case .off, .restricted, .notAsked:
            Button(action: turnLocationOn) {
                Label("Location is off", systemImage: "location.slash.fill")
                    .font(SteddiTheme.body(15, highContrast: highContrast).weight(.semibold))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .legibleOverMap()
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .mapGlassScrim(in: SteddiGlass.mediumShape)
                    .steddiGlass(tint: nil, interactive: true, in: SteddiGlass.mediumShape)
            }
        case .approximate, .waiting, nil:
            WeatherChip(highContrast: highContrast)
        }
    }

    private func turnLocationOn() {
        if locationService.wasNeverAsked {
            locationService.requestPermission()
        } else if let settings = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(settings)
        }
    }

    private var showsRecenter: Bool {
        homeMap.isAway && !search.isOpen && locationService.currentLocation != nil
    }

    private var recenterButton: some View {
        Button { homeMap.recenter() } label: {
            Label("Recenter map", systemImage: "location.fill")
        }
        .buttonStyle(MapCircleButtonStyle(diameter: 44, font: .body.weight(.medium), color: SteddiTheme.accent))
    }

    private var searchView: some View {
        ExpandedSearchView(
            search: search,
            saved: pinnedLocations,
            currentLocation: locationService.currentLocation?.coordinate,
            isNarrow: isLandscape,
            keyboardTop: keyboardTop,
            onSelectResult: { navigateTo(name: $0.name, coordinate: $0.coordinate, address: $0.address) },
            onPinResult: { pinLocation(from: $0) }
        )
    }

    // MARK: - Portrait Layout

    private var portraitLayout: some View {
        Group {
            VStack {
                if search.isOpen {
                    searchView
                } else {
                    topBar
                    weatherOrLocationOff
                        .padding(.leading, 16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer()
            }
            .padding(.top, HomeTopBar.top(below: safeArea.top))

            VStack(spacing: 10) {
                if showsRecenter {
                    recenterButton
                        .padding(.trailing, 16)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                VStack(spacing: 10) {
                    waitingStartCard
                    if let trip = resumableTrip {
                        resumeTripBanner(trip)
                    }
                    bottomSheet
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelHeight = $0 }
            }
            .ignoresTouchesAfterDrive($afterDriveHold)
            .padding(.bottom, safeArea.bottom)
        }
    }

    // MARK: - Landscape Layout

    private var landscapeLayout: some View {
        HStack(spacing: 0) {
            // Side panel on the left
            VStack(spacing: 0) {
                // Search bar compact
                if search.isOpen {
                    searchView
                    Spacer(minLength: 0)
                } else {
                    // Search + settings row — grouped glass cluster.
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            Button { search.open() } label: {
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
                    tabContent
                        .ignoresTouchesAfterDrive($afterDriveHold)
                        .frame(maxHeight: .infinity)
                }
            }
            .frame(width: Self.sidePanelWidth)
            .padding(.leading, sideInset)
            .background(
                SteddiTheme.surfacePrimary
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 0, bottomTrailingRadius: SteddiTheme.radiusLarge, topTrailingRadius: SteddiTheme.radiusLarge))
                    .shadow(color: .black.opacity(0.3), radius: 12, x: 4)
            )

            VStack(spacing: 10) {
                weatherOrLocationOff
                    .padding(.top, 8)
                    .padding(.trailing, 16)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                Spacer(minLength: 0)
                if showsRecenter {
                    recenterButton
                        .padding(.trailing, 16)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                waitingStartCard.frame(maxWidth: 440)
                if !search.isOpen, let trip = resumableTrip {
                    resumeTripBanner(trip).frame(maxWidth: 440).ignoresTouchesAfterDrive($afterDriveHold)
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
            tabContent
                .frame(height: panelListHeight + Self.panelRowHeight)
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

    private var tabContent: some View {
        Group {
            switch sheetTab {
            case .commutes: commutesTab
            case .places: placesTab
            case .trips: tripsTab
            }
        }
        .id(sheetTab)
        .transition(.opacity)
        .simultaneousGesture(TapGesture().onEnded { newCard = nil })
    }

    /// In the middle of the panel, scrolling only where large text makes it too tall.
    private func emptyTab<Content: View>(
        spacing: CGFloat = 10, @ViewBuilder _ content: () -> Content
    ) -> some View {
        let words = VStack(spacing: spacing, content: content)
            .padding(.vertical, 8)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity)
        return ViewThatFits(in: .vertical) {
            words
            ScrollView { words }
        }
        .frame(maxHeight: .infinity)
    }

    private func panelRow<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 0) { content() }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity)
            .frame(height: Self.panelRowHeight)
    }

    // MARK: - Commutes Tab

    private var commutesTab: some View {
        VStack(spacing: 0) {
            if commutes.isEmpty, savedDataIsClosed {
                emptyTab { SavedDataNotice(isDriving: isNavigating) }
            } else if commutes.isEmpty {
                emptyTab {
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
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        if savedDataIsClosed { SavedDataNotice(isDriving: isNavigating) }
                        ForEach(Array(commutes.enumerated()), id: \.element.id) { index, commute in
                            commuteCard(commute)
                                .outlined(seenNewCard == .commute(commute.id))
                                .opacity(commuteCardsAppeared ? 1 : 0)
                                .offset(x: commuteCardsAppeared ? 0 : -24)
                                .animation(TransitionKit.cardStagger(index: index), value: commuteCardsAppeared)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .onScrollPhaseChange { _, phase in if phase == .interacting { newCard = nil } }
                .modifier(ScrollsToNewCard(card: seenNewCard))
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
                panelRow {
                    listLink("New Commute", icon: "plus") { openedList = .newCommute }
                    listLink("All Commutes", icon: "list.bullet") { openedList = .commutes }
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

    /// Routes that only change what this screen shows. Starts are the session's.
    private func consumePresentationRoute() {
        guard let route = pendingUIRoute.consumePresentation() else { return }
        leftAt = nil
        switch route {
        case .showPlaces:
            closePages()
            withAnimation(TransitionKit.quickFade) { sheetTab = .places }
        case .search(let query):
            guard !isNavigating else { return }
            closePages()
            withAnimation(TransitionKit.quickFade) {
                search.open(asking: query, near: locationService.currentLocation?.coordinate) {
                    PlaceSearch.kept(in: modelContext)
                }
            }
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

    private func cardState(_ commute: Commute) -> CommuteCardState {
        CommuteCardState.of(
            commute, at: locationService.currentLocation, cameToFront: cameToFront,
            canBePlaced: locationService.accessProblem == nil
        )
    }

    private func tapCard(_ commute: Commute, _ state: CommuteCardState) {
        switch state {
        case .missingPlace:
            openedList = .commute(commute.id)
        case .checking:
            startOnceKnown(commute)
        case .going(let direction):
            if cardTurns.isSettled(commute.id, at: Date()) { startCommute(commute, direction: direction) }
        case .ask:
            break
        }
    }

    private func askDirection(of commute: Commute) {
        directionPickerCommute = commute
        showDirectionPicker = true
    }

    private func startOnceKnown(_ tapped: Commute) {
        guard heldCommuteID == nil else { return }
        let id = tapped.id
        heldCommuteID = id
        Task {
            let fix = await locationService.freshLocation(
                maxAge: CommuteCardState.oldestPosition, maxAccuracy: CommuteCardState.roughestPosition,
                timeout: CommuteCardState.holdSeconds
            )
            heldCommuteID = nil
            guard opensPlaceForm, !isFormUp, !search.isOpen,
                  let commute = commutes.first(where: { $0.id == id }) else { return }
            if let fix, case .going(let direction) = CommuteCardState.of(commute, at: fix) {
                startCommute(commute, direction: direction)
            } else {
                askDirection(of: commute)
            }
        }
    }

    private func commuteCard(_ commute: Commute) -> some View {
        let state = cardState(commute)
        return Group {
            if state == .ask {
                VStack(spacing: 0) {
                    commuteCardHeader(commute, state)
                        .padding(.bottom, 4)
                    CommuteWayButtons(
                        ways: CommuteWayButtons.ways(of: commute) { formattedDistance(to: $0.coordinate) }
                    ) { direction in
                        if cardTurns.isSettled(commute.id, at: Date()) { startCommute(commute, direction: direction) }
                    }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)
                }
                .background { commuteCardBackground }
            } else {
                Button {
                    HapticService.shared.fire(.uiToggle)
                    tapCard(commute, state)
                } label: {
                    VStack(spacing: 0) {
                        commuteCardHeader(commute, state)
                        commuteCardRow(commute, state)
                            .padding(.bottom, 10)
                    }
                    .background { commuteCardBackground }
                }
                .buttonStyle(.steddiPress)
            }
        }
        .onChange(of: state) { old, new in
            cardTurns.note(commute.id, from: old, to: new, at: Date())
        }
    }

    @ViewBuilder
    private func commuteCardRow(_ commute: Commute, _ state: CommuteCardState) -> some View {
        switch state {
        case .missingPlace:
            commuteDistanceRow("One of its places was removed", icon: "exclamationmark.triangle.fill")
        case .checking:
            let origin = commute.origin?.name ?? "", destination = commute.destination?.name ?? ""
            commuteDistanceRow("\(origin) \u{2194} \(destination)", icon: nil)
                .accessibilityLabel("\(origin) or \(destination)")
        case .going(let direction):
            let end = commute.targetPlace(for: direction)
            commuteDistanceRow(end?.name ?? "—", coord: end?.coordinate, time: CommuteCardTime.text(
                for: commute, direction, from: locationService.currentLocation,
                checked: .shared, now: Date()
            ))
        case .ask:
            EmptyView()
        }
    }

    private func commuteCardHeader(_ commute: Commute, _ state: CommuteCardState) -> some View {
        HStack(spacing: 6) {
            Text(commute.name)
                .font(SteddiTheme.body(13))
                .foregroundStyle(SteddiTheme.textSecondary)
                .lineLimit(1)
            if !commute.isActive {
                Text("Paused")
                    .font(.caption)
                    .foregroundStyle(SteddiTheme.textMuted(highContrast: highContrast))
            }
            Spacer()
            if heldCommuteID == commute.id || isWorking(.commute(commute.id)) {
                ProgressView().controlSize(.mini)
            } else if state == .missingPlace {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(SteddiTheme.textMuted)
            } else if state != .ask {
                Image(systemName: "location.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(SteddiTheme.accent)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 2)
    }

    private var commuteCardBackground: some View {
        RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium)
            .fill(SteddiTheme.surfaceSecondary.opacity(0.6))
            .overlay(
                RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium)
                    .stroke(SteddiTheme.accent.opacity(0.06), lineWidth: 1)
            )
    }

    /// Distance display row within a commute card
    private func commuteDistanceRow(
        _ text: String, icon: String? = "arrow.right", coord: CLLocationCoordinate2D? = nil, time: String? = nil
    ) -> some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(SteddiTheme.accent)
            }

            Text(text)
                .font(SteddiTheme.heading(16))
                .foregroundStyle(SteddiTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            Spacer()

            if let measure = time ?? coord.flatMap({ formattedDistance(to: $0) }) {
                Text(measure)
                    .lineLimit(1)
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
                emptyTab { SavedDataNotice(isDriving: isNavigating) }
            } else if pinnedLocations.isEmpty {
                emptyTab(spacing: 14) {
                    emptyState
                    addPlaceMenu(compact: false)
                }
            } else {
                VStack(spacing: 0) {
                    if savedDataIsClosed { SavedDataNotice(isDriving: isNavigating) }
                    List {
                        ForEach(pinnedLocations) { location in
                            LocationCardView(
                                name: location.name,
                                icon: location.icon,
                                etaMinutes: nil,
                                delayMinutes: nil,
                                category: location.resolvedCategory,
                                isWorking: isWorking(.place(location.id), place: location),
                                onTap: {
                                    navigateTo(
                                        name: location.name,
                                        coordinate: location.coordinate,
                                        address: location.address
                                    )
                                },
                                trailingMenu: { placeCardMenu(location) }
                            )
                            .outlined(seenNewCard == .place(location.id))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                        }
                        .onMove(perform: movePlaces)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .onScrollPhaseChange { _, phase in if phase == .interacting { newCard = nil } }
                    .modifier(ScrollsToNewCard(card: seenNewCard))

                    panelRow { addPlaceMenu(compact: true) }
                }
            }
        }
        .confirmsDeletion(of: $placeDeletion, delete: deletePlace)
    }

    /// "Save Place" entry point on the Places tab. Mirrors the Commutes tab's
    /// New Commute affordance but offers a menu: Search opens the search flow,
    /// Use Current Location reverse-geocodes and opens the category picker.
    @ViewBuilder
    private func addPlaceMenu(compact: Bool) -> some View {
        Menu {
            Button {
                search.open(toSave: true)
            } label: {
                Label("Search", systemImage: "magnifyingglass")
            }
            Button {
                startCurrentLocationAddFlow()
            } label: {
                Label("Use Current Location", systemImage: "location.fill")
            }
        } label: {
            let title = isResolvingCurrentLocation ? "Finding your location…" : "Save Place"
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
        VStack(spacing: 0) {
            if activeTrips.isEmpty, savedDataIsClosed {
                emptyTab { SavedDataNotice(isDriving: isNavigating) }
            } else if activeTrips.isEmpty {
                let isAllArchived = !trips.isEmpty
                emptyTab {
                    Image(systemName: "map")
                        .font(.title2)
                        .foregroundStyle(SteddiTheme.accent)
                    Text(isAllArchived ? "No trips planned" : "No trips yet")
                        .font(SteddiTheme.heading(16))
                        .foregroundStyle(SteddiTheme.textPrimary)
                    Text(isAllArchived ? "All your trips are archived" : "Plan a drive with several stops")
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
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        if savedDataIsClosed { SavedDataNotice(isDriving: isNavigating) }
                        ForEach(activeTrips) { trip in
                            tripCard(trip)
                                .outlined(seenNewCard == .trip(trip.id))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .onScrollPhaseChange { _, phase in if phase == .interacting { newCard = nil } }
                .modifier(ScrollsToNewCard(card: seenNewCard))
                panelRow {
                    listLink("New Trip", icon: "plus") { showTripPlanner = true }
                    listLink("All Trips", icon: "list.bullet") { openedList = .trips }
                }
            }
        }
        .confirmsDeletion(of: $tripDeletion, delete: deleteTrip)
    }

    private func tripCard(_ trip: Trip) -> some View {
        TripCardView(
            trip: trip,
            distanceToNextStop: trip.nextStop.flatMap { formattedDistance(to: $0.coordinate) },
            isWorking: isWorking(.trip(trip.id)),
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
        CommuteEditing.dropAutomaticNames(using: place)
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
        guard !isNavigating, activeTrip == nil, session.waitingStart == nil else { return nil }
        return trips.filter { $0.offersResume() }
            .max { ($0.lastNavigatedAt ?? .distantPast) < ($1.lastNavigatedAt ?? .distantPast) }
    }

    /// What the drive that was asked for is waiting on. The map stays usable around it.
    @ViewBuilder
    private var waitingStartCard: some View {
        if let waiting = session.waitingStart, !isCalculatingRoute {
            HStack(spacing: 10) {
                if !waiting.isReady { ProgressView().controlSize(.small) }
                Text(waiting.message)
                    .font(SteddiTheme.heading(14))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if waiting.isReady {
                    Button("Show") { session.showWaitingRoute() }
                        .font(SteddiTheme.heading(14))
                        .foregroundStyle(SteddiTheme.accent)
                        .frame(minWidth: 44, minHeight: 44)
                }
                Button("Cancel") { session.cancelStart() }
                    .font(SteddiTheme.body(14))
                    .foregroundStyle(SteddiTheme.accent)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background {
                RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium)
                    .fill(SteddiTheme.surfacePrimary.opacity(0.95))
                    .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
            }
            .padding(.horizontal, 16)
        }
    }

    private func resumeTripBanner(_ trip: Trip) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "point.topleft.down.curvedto.point.bottomright.up.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(SteddiTheme.accent)

            VStack(alignment: .leading, spacing: 2) {
                Text(trip.name)
                    .font(SteddiTheme.heading(14))
                    .foregroundStyle(SteddiTheme.textPrimary)
                Text("Next: stop \(trip.legNumber) of \(trip.orderedStops.count)")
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
            Button("Cancel") {
                _ = session.end(.userEnded)
                routeBoxShownAt = nil
            }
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
            Text("No places yet")
                .font(SteddiTheme.heading(16))
                .foregroundStyle(SteddiTheme.textPrimary)
            Text("Press and hold the map, or search, to save a place")
                .font(SteddiTheme.body(14))
                .foregroundStyle(SteddiTheme.textSecondary)
                .multilineTextAlignment(.center)
        }
    }

    /// Nothing opens over a drive, or over one that is about to start.
    static func opensPlaceForm(phase: DrivePhase, isPreviewing: Bool) -> Bool {
        phase == .idle && !isPreviewing
    }

    private var opensPlaceForm: Bool {
        Self.opensPlaceForm(phase: session.phase, isPreviewing: preview != nil)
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
                if opensPlaceForm { problem = .noPosition(locationService.accessProblem ?? .waiting) }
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

            guard opensPlaceForm, !isFormUp else { return }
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
    @Bindable var search: HomeSearch
    let saved: [PinnedLocation]
    let currentLocation: CLLocationCoordinate2D?
    /// The side panel, where a name needs the width the distance would take.
    let isNarrow: Bool
    let keyboardTop: CGFloat
    let onSelectResult: (GeocodingResult) -> Void
    let onPinResult: (GeocodingResult) -> Void

    @Environment(\.modelContext) private var modelContext
    @FocusState private var isSearchFocused: Bool
    @State private var fieldBottom: CGFloat = 0

    private static let tallestList: CGFloat = 360
    private static let shortestList: CGFloat = 88

    private var listHeight: CGFloat {
        min(Self.tallestList, max(Self.shortestList, keyboardTop - fieldBottom - 14))
    }

    private var savedRows: [PinnedLocation] { HomeSearch.savedPlaces(for: search.query, in: saved) }

    /// What Apple found, without the places already shown above it as saved.
    private func foundRows(below shown: [PinnedLocation]) -> [(index: Int, result: GeocodingResult)] {
        search.rows.filter { !PickedPlace.found($0, among: shown).isSaved }
            .enumerated().map { (index: $0.offset, result: $0.element) }
    }

    private func isSaved(_ result: GeocodingResult) -> Bool { PickedPlace.found(result, among: saved).isSaved }

    private var words: Binding<String> {
        Binding(get: { search.query }, set: { text in
            search.type(text, near: currentLocation) { PlaceSearch.kept(in: modelContext) }
        })
    }

    private func choose(_ result: GeocodingResult) {
        isSearchFocused = false
        if search.isForSaving, !isSaved(result) { return pin(result) }
        withAnimation(.easeOut(duration: 0.2)) { search.pick(result) }
    }

    private func pin(_ result: GeocodingResult) {
        isSearchFocused = false
        search.pick(result)
        onPinResult(result)
    }

    var body: some View {
        let savedRows = self.savedRows
        let foundRows = self.foundRows(below: savedRows)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { search.close() } label: {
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

                TextField("Where to?", text: words)
                    .font(SteddiTheme.body(17))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .focused($isSearchFocused)
                    .autocorrectionDisabled()

                if !search.query.isEmpty {
                    Button { words.wrappedValue = "" } label: {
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
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { fieldBottom = $0 }
            .padding(.horizontal, 16)
            .padding(.top, 8)

            if let selected = search.picked {
                SearchResultActionCard(
                    name: selected.name,
                    address: selected.address,
                    distanceText: formattedDistance(to: selected),
                    isSaved: isSaved(selected),
                    onNavigate: {
                        isSearchFocused = false
                        search.touch()
                        onSelectResult(selected)
                    },
                    onSave: { pin(selected) },
                    onCancel: {
                        withAnimation(.easeOut(duration: 0.2)) { search.putBack() }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if !savedRows.isEmpty || !foundRows.isEmpty {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(savedRows) { place in
                            row(GeocodingResult(place), icon: place.icon, isSaved: true) { choose($0) }
                        }
                        if let message = search.places.message, search.places.status != .empty || savedRows.isEmpty {
                            Text(message)
                                .font(SteddiTheme.body(14))
                                .foregroundStyle(SteddiTheme.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                        }
                        ForEach(foundRows, id: \.result.id) { index, result in
                            row(result, icon: "mappin", isSaved: isSaved(result)) {
                                choose(search.place(at: index, tapped: $0) {
                                    !PickedPlace.found($0, among: savedRows).isSaved
                                })
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.top, 8)
                }
                .scrollPosition(id: $search.topResult, anchor: .top)
                .onScrollPhaseChange { _, phase in
                    search.listTouched(phase == .tracking || phase == .interacting)
                }
                .background {
                    RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium)
                        .fill(SteddiTheme.surfacePrimary.opacity(0.95))
                        .overlay(RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium).stroke(SteddiTheme.accent.opacity(0.08), lineWidth: 1))
                        .floatingShadow()
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .frame(maxHeight: listHeight)
                .transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .top)))
            } else if search.places.status == .searching {
                ProgressView()
                    .tint(SteddiTheme.accent)
                    .padding(.top, 24)
            } else if let message = search.places.message {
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
            guard search.takesKeyboard() else { return }
            DispatchQueue.main.async { isSearchFocused = true }
        }
    }

    private func row(
        _ result: GeocodingResult, icon: String, isSaved: Bool, onTap: @escaping (GeocodingResult) -> Void
    ) -> some View {
        VStack(spacing: 2) {
            Button { onTap(result) } label: {
                HStack(spacing: isNarrow ? 8 : 12) {
                    Image(systemName: icon)
                        .font(.body)
                        .foregroundStyle(SteddiTheme.accent)
                        .frame(width: isNarrow ? 22 : 32)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(result.name)
                            .font(.body.weight(.medium))
                            .foregroundStyle(SteddiTheme.textPrimary)
                            .lineLimit(isNarrow ? 1 : 2)
                        if !result.address.isEmpty && result.address != result.name {
                            Text(result.address)
                                .font(.caption)
                                .foregroundStyle(SteddiTheme.textSecondary)
                                .lineLimit(1)
                        }
                        if isNarrow, let distanceText = formattedDistance(to: result) { distance(distanceText) }
                    }

                    Spacer(minLength: 0)

                    if !isNarrow, let distanceText = formattedDistance(to: result) { distance(distanceText) }

                    if isSaved {
                        Text("Saved")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(SteddiTheme.textSecondary)
                            .frame(minWidth: 44, minHeight: 44)
                    } else {
                        Button { pin(result) } label: {
                            Image(systemName: "bookmark")
                                .font(.title3)
                                .foregroundStyle(SteddiTheme.accent)
                                // Icon-only glyph is ~20pt; expand the
                                // hit area to the 44pt minimum so it's
                                // tappable next to the row's own action.
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Save Place")
                    }
                }
                .padding(.horizontal, isNarrow ? 10 : 16)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider()
                .background(SteddiTheme.surfaceElevated)
                .padding(.leading, isNarrow ? 40 : 60)
        }
    }

    private func distance(_ text: String) -> some View {
        Text(text)
            .font(SteddiTheme.mono(12))
            .foregroundStyle(SteddiTheme.textMuted)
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
    /// A spot pressed on the map comes with neither a name nor an address.
    var looksUpAddress = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue
    @State private var draft = PlaceDraft()
    @State private var didSeed = false
    @State private var foundAddress: String?
    @State private var saveFailed = false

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
                Section { TextField("Place name", text: Binding(get: { draft.name }, set: { draft.type($0) })) }
                Section("Category") {
                    categoryPicker
                }
                Section("Icon") {
                    PlaceIconPickerView(
                        selectedIcon: Binding(get: { draft.icon }, set: { draft.pick(icon: $0) }),
                        category: draft.category
                    )
                }
                if let address, !address.isEmpty {
                    Section("Address") {
                        Text(address).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Save Place")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save", action: save)
                        .fontWeight(.semibold)
                        .disabled(draft.name.isEmpty || coordinate == nil)
                }
            }
            .onAppear {
                guard !didSeed else { return }
                didSeed = true
                draft = PlaceDraft(name: prefilledName ?? "", category: initialCategory)
            }
            .task {
                guard looksUpAddress, let coordinate, let found = await PlaceLookup.at(coordinate) else { return }
                foundAddress = found.address
                draft.fill(name: found.name)
            }
            .alert("The place wasn't saved", isPresented: $saveFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Steddi couldn't save it. Try again.")
            }
        }
        .preferredColorScheme(resolvedColorScheme)
    }

    private var address: String? { prefilledAddress ?? foundAddress }

    private var categoryPicker: some View {
        Picker("Category", selection: Binding(get: { draft.category }, set: { draft.choose($0) })) {
            ForEach(PlaceCategory.allCategories) { category in
                Label(category.displayName, systemImage: category.symbol)
                    .tag(category)
            }
        }
    }

    private func save() {
        guard let coord = coordinate else { return }
        do {
            try draft.save(at: coord, address: address, in: modelContext)
            dismiss()
        } catch {
            saveFailed = true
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
