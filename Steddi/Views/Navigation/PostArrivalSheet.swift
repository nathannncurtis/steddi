import SwiftUI
import SwiftData
import MapKit
import CoreLocation

struct PostArrivalSheet: View {
    let recordedPoints: [GPSPoint]
    let commute: Commute?
    let direction: CommuteDirection?
    /// Gets the line built so far, if there is one.
    let onEditRoute: (MatchedRoute?) -> Void
    var drive: DriveRecord? = nil
    /// The line from the last time this drive was looked at.
    var builtLine: MatchedRoute? = nil
    /// Set when Steddi brought the page up, so that closing it is an answer.
    var answers: RouteSaveAnswers? = nil

    private static let savedSeconds = 1.0

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx = ThemeModeEx.dynamic.rawValue

    @State private var phase: Phase = .matching
    @State private var matcher = MapMatchingService(roads: RoadAheadCache.shared)
    @State private var saveFailed = false
    @State private var lineToConfirm: MatchedRoute?
    @State private var zoneNames: String?
    /// How often the driver asked to see the doubtful stretches; each time shows the next one.
    @State private var looks = 0
    @State private var routeName = ""
    @FocusState private var isNaming: Bool
    /// Drives the staggered fade-in of the review state's rows.
    @State private var reviewAppeared = false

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
                case .saved: savedState
                }
            }
            .background(SteddiTheme.surfacePrimary)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !isSaved {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Don't save") { decline() }
                            .foregroundStyle(SteddiTheme.textMuted)
                    }
                }
            }
        }
        .preferredColorScheme(resolvedColorScheme)
        .task {
            zoneNames = drive.flatMap { answers?.zoneNames(driveID: $0.id) }
            if let builtLine { phase = .review(builtLine) } else { await matchTrace() }
        }
        .alert(
            "Is this line right?",
            isPresented: Binding(get: { lineToConfirm != nil }, set: { if !$0 { lineToConfirm = nil } }),
            presenting: lineToConfirm
        ) { matched in
            Button("Yes, use it") { saveRoute(matched, lineConfirmed: true) }
            Button("Let me look again", role: .cancel) { looks += 1 }
        } message: { matched in
            Text([matched.coverageNote, savingNote].compactMap { $0 }.joined(separator: " "))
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
        case saved
    }

    private var isSaved: Bool {
        if case .saved = phase { return true }
        return false
    }

    private var savingNote: String? {
        guard let commute, let direction else { return nil }
        return Self.savingNote(hasSavedRoute: !commute.drivableRoutes(for: direction).isEmpty)
    }

    static func savingNote(hasSavedRoute: Bool) -> String {
        hasSavedRoute
            ? "This becomes your first choice. Your old route stays as the second."
            : "You'll be guided this way on this commute."
    }

    private func decline() {
        if let drive { answers?.declined(driveID: drive.id) }
        dismiss()
    }

    private func plan() {
        if case .review(let matched) = phase { onEditRoute(matched) } else { onEditRoute(nil) }
        dismiss()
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

    private var isLandscape: Bool { verticalSizeClass == .compact }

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

    // MARK: - Saved State

    private var savedState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(SteddiTheme.accent)
            Text("Saved")
                .font(SteddiTheme.heading(20))
                .foregroundStyle(SteddiTheme.textPrimary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .task {
            AccessibilityNotification.Announcement("Saved").post()
            try? await Task.sleep(for: .seconds(Self.savedSeconds))
            if !Task.isCancelled { dismiss() }
        }
    }

    // MARK: - Review State (matched route)

    private func reviewState(_ matched: MatchedRoute) -> some View {
        Group {
            if isLandscape {
                HStack(spacing: 0) {
                    reviewMap(matched)
                        .padding(.bottom, 12)
                        .ignoresSafeArea(.keyboard)
                    ScrollView {
                        VStack(spacing: 0) {
                            reviewDetails(matched)
                            planButton
                                .padding(.horizontal, SteddiTheme.pageMargin)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .safeAreaInset(edge: .bottom) {
                        if !isNaming { reviewButtons { saveButton(matched) } }
                    }
                }
            } else {
                ScrollViewReader { scroller in
                    ScrollView {
                        VStack(spacing: 0) {
                            reviewMap(matched)
                                .frame(height: 312)
                                .id(Self.mapID)
                            reviewDetails(matched)
                        }
                    }
                    .onChange(of: selectedConditionKind) { _, kind in
                        guard kind != nil else { return }
                        withAnimation(SteddiMotion.shouldAnimate ? .easeInOut(duration: 0.25) : nil) {
                            scroller.scrollTo(Self.mapID, anchor: .top)
                        }
                    }
                    .onChange(of: looks) {
                        withAnimation(SteddiMotion.shouldAnimate ? .easeInOut(duration: 0.25) : nil) {
                            scroller.scrollTo(Self.mapID, anchor: .top)
                        }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    reviewButtons {
                        saveButton(matched)
                        planButton
                    }
                }
            }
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
        .onChange(of: scenePhase, initial: true) {
            if scenePhase == .active, let drive { answers?.seen(driveID: drive.id) }
        }
    }

    private static let mapID = "map"

    private func reviewMap(_ matched: MatchedRoute) -> some View {
        RoutePreviewMap(
            coordinates: matched.coordinates,
            pinnedCoordinate: selectedConditionKind == nil ? nil : pinnedConditionCoordinate,
            pinKind: selectedConditionKind,
            doubtful: matched.doubtful,
            looks: looks,
            onPin: { pinnedConditionCoordinate = $0 }
        )
        .overlay(alignment: .top) {
            if selectedConditionKind != nil { pinHint }
        }
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium))
        .padding(.horizontal, SteddiTheme.pageMargin)
        .padding(.top, 12)
        .opacity(reviewAppeared ? 1 : 0)
        .animation(TransitionKit.cardStagger(index: 0), value: reviewAppeared)
    }

    private var pinHint: some View {
        Text(pinnedConditionCoordinate == nil
             ? "Tap the spot on your route. Without a pin it isn't saved."
             : "Pinned. Tap again to move it, pinch to zoom.")
            .font(SteddiTheme.body(13))
            .foregroundStyle(SteddiTheme.textPrimary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(SteddiTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))
            .padding(8)
            .allowsHitTesting(false)
    }

    private func reviewDetails(_ matched: MatchedRoute) -> some View {
        VStack(spacing: 0) {
            if let zoneNames, let place = direction.flatMap({ commute?.targetPlace(for: $0) })?.name {
                Text(ArrivalNotificationService.zoneQuestion(around: zoneNames, to: place))
                    .font(SteddiTheme.heading(18))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
            }

            HStack(spacing: 24) {
                HStack(spacing: 6) {
                    Image(systemName: "road.lanes")
                        .font(.caption)
                        .foregroundStyle(SteddiTheme.accent)
                    Text(MeasurementUnit.current.formatNavDistance(meters: matched.distanceMeters))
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
            .padding(.horizontal, SteddiTheme.pageMargin)
            .padding(.top, 16)

            if let note = matched.coverageNote {
                Text(note)
                    .font(SteddiTheme.body(13))
                    .foregroundStyle(SteddiTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, SteddiTheme.pageMargin)
                    .padding(.top, 10)
            }

            if let savingNote {
                Text(savingNote)
                    .font(SteddiTheme.body(13))
                    .foregroundStyle(SteddiTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
            }

            TextField("Route name (optional)", text: $routeName)
                .focused($isNaming)
                .font(SteddiTheme.body(15))
                .padding(12)
                .background(SteddiTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))
                .padding(.horizontal, SteddiTheme.pageMargin)
                .padding(.top, 12)
                .opacity(reviewAppeared ? 1 : 0)
                .animation(TransitionKit.cardStagger(index: 3), value: reviewAppeared)

            conditionReportSection
                .padding(.horizontal, SteddiTheme.pageMargin)
                .padding(.top, 12)
                .padding(.bottom, 12)
        }
    }

    private func reviewButtons<Buttons: View>(@ViewBuilder _ buttons: () -> Buttons) -> some View {
        VStack(spacing: 10) { buttons() }
            .padding(.horizontal, SteddiTheme.pageMargin)
            .padding(.top, 8)
            .padding(.bottom, isLandscape ? 12 : 20)
            .background(SteddiTheme.surfacePrimary)
            .opacity(reviewAppeared ? 1 : 0)
            .animation(TransitionKit.cardStagger(index: 4), value: reviewAppeared)
    }

    private func saveButton(_ matched: MatchedRoute) -> some View {
        Button {
            if matched.needsConfirmation {
                lineToConfirm = matched
            } else {
                saveRoute(matched, lineConfirmed: false)
            }
        } label: {
            Text("Looks good, save it")
                .font(SteddiTheme.heading(16))
                .frame(maxWidth: .infinity, minHeight: SteddiTheme.mainButtonHeight)
        }
        .buttonStyle(.steddiPrimary)
    }

    private var planButton: some View {
        Button {
            plan()
        } label: {
            Text("Not quite, let me plan it")
                .font(SteddiTheme.body(15))
                .foregroundStyle(SteddiTheme.textSecondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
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
                in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall)
            )
        }
    }

    // MARK: - Error State

    private func errorState(_ problem: RecordedRouteProblem) -> some View {
        ViewThatFits(in: .vertical) {
            errorContent(problem)
            ScrollView { errorContent(problem) }
        }
    }

    private func errorContent(_ problem: RecordedRouteProblem) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40))
                .foregroundStyle(SteddiTheme.warmRed)
            Text(problem.title)
                .font(SteddiTheme.heading(16))
                .foregroundStyle(SteddiTheme.textPrimary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, SteddiTheme.pageMargin)
            Text(problem.detail)
                .font(SteddiTheme.body(14))
                .foregroundStyle(SteddiTheme.textMuted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, SteddiTheme.pageMargin)
            Spacer()

            VStack(spacing: 10) {
                if problem.canRetry {
                    Button {
                        Task { await matchTrace() }
                    } label: {
                        Text("Try again")
                            .font(SteddiTheme.heading(16))
                            .frame(maxWidth: .infinity, minHeight: SteddiTheme.mainButtonHeight)
                    }
                    .buttonStyle(.steddiPrimary)
                }

                Button {
                    plan()
                } label: {
                    Text("Plan it on the map")
                        .font(SteddiTheme.body(15))
                        .foregroundStyle(SteddiTheme.textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }

                Button("Don't save") { decline() }
                    .font(SteddiTheme.body(15))
                    .foregroundStyle(SteddiTheme.textMuted)
            }
            .padding(.horizontal, SteddiTheme.pageMargin)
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
            let named = try await matcher.matchTrace(
                points, hints: plannedLines, evidence: DriveTraceStore.shared.evidence(for: points),
                onLine: { phase = .review($0) }
            )
            // Saved or refused meanwhile: a saved route gets its street names by itself.
            guard !Task.isCancelled, case .review = phase else { return }
            phase = .review(named)
        } catch is CancellationError {
            return
        } catch {
            phase = .failed(RecordedRouteProblem(error))
        }
    }

    // MARK: - Save Route

    private func saveRoute(_ matched: MatchedRoute, lineConfirmed: Bool) {
        let name = routeName.trimmingCharacters(in: .whitespaces)
        let route: Route
        do {
            route = try RecordedRouteSaver.save(
                matched,
                points: recordedPoints,
                commute: commute,
                direction: direction,
                name: name.isEmpty ? nil : name,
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

        if let kind = selectedConditionKind, let coordinate = pinnedConditionCoordinate {
            let condition = RoadCondition(kind: kind, coordinate: coordinate, route: route)
            modelContext.insert(condition)
            if route.roadConditions == nil { route.roadConditions = [] }
            route.roadConditions?.append(condition)
            try? modelContext.save()
        }

        if let commute, let direction {
            (answers ?? RouteSaveAnswers.shared).saved(
                matched.coordinates, driveID: drive?.id, commuteID: commute.id, direction: direction
            )
        }
        Task { await SavedRouteTurns.live.update(route) }
        phase = .saved
    }

}

extension PostArrivalSheet {
    /// Offers a drive from history as the commute's route.
    init(
        drive: DriveRecord, builtLine: MatchedRoute? = nil, answers: RouteSaveAnswers? = nil,
        onEditRoute: @escaping (MatchedRoute?) -> Void
    ) {
        let points = drive.rawGPSPoints
        let commute = drive.associatedCommute
        self.init(
            recordedPoints: points,
            commute: commute,
            direction: drive.direction
                ?? commute.flatMap { CommuteRouteCheck.likelyDirection(of: points, commute: $0) },
            onEditRoute: onEditRoute,
            drive: drive,
            builtLine: builtLine,
            answers: answers
        )
    }
}

// MARK: - Route Map

/// A driven line cut where GPS was out.
struct RoutePreviewLine {
    struct Piece {
        let coordinates: [CLLocationCoordinate2D]
        let isDoubtful: Bool
    }

    let pieces: [Piece]
    var doubtful: [Piece] { pieces.filter(\.isDoubtful) }

    init(_ line: [CLLocationCoordinate2D], doubtful: [ClosedRange<Double>]) {
        let along = RouteGeometry.cumulativeDistances(line)
        guard line.count >= 2, let length = along.last, !doubtful.isEmpty else {
            pieces = [Piece(coordinates: line, isDoubtful: false)]
            return
        }
        func slice(_ from: Double, _ to: Double) -> [CLLocationCoordinate2D] {
            let ends = [from, to].compactMap { RouteGeometry.coordinate(atDistance: $0, polyline: line, cumulative: along) }
            guard ends.count == 2 else { return [] }
            let between: [CLLocationCoordinate2D] = line.indices.filter { along[$0] > from && along[$0] < to }.map { line[$0] }
            return [ends[0]] + between + [ends[1]]
        }
        var made: [Piece] = []
        var reached = 0.0
        for span in doubtful.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            let start = max(reached, span.lowerBound), end = min(length, span.upperBound)
            guard end > start else { continue }
            if start > reached { made.append(Piece(coordinates: slice(reached, start), isDoubtful: false)) }
            made.append(Piece(coordinates: slice(start, end), isDoubtful: true))
            reached = end
        }
        if reached < length { made.append(Piece(coordinates: slice(reached, length), isDoubtful: false)) }
        pieces = made
    }

    /// The stretch to show for the given look, starting over after the last one.
    func stretch(look: Int) -> Piece? {
        let doubtful = self.doubtful
        guard look > 0, !doubtful.isEmpty else { return nil }
        return doubtful[(look - 1) % doubtful.count]
    }
}

/// The driven line, dashed where it is a guess. It can be moved once it is zoomed in or a kind of condition is
/// chosen; then a tap pins the condition to the line.
private struct RoutePreviewMap: UIViewRepresentable {
    let coordinates: [CLLocationCoordinate2D]
    let pinnedCoordinate: CLLocationCoordinate2D?
    let pinKind: RoadConditionKind?
    let doubtful: [ClosedRange<Double>]
    let looks: Int
    let onPin: (CLLocationCoordinate2D) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(line: coordinates, doubtful: doubtful) }

    func makeUIView(context: Context) -> SizedMapView {
        let view = SizedMapView()
        let map = view.map
        let coordinator = context.coordinator
        map.delegate = coordinator
        map.preferredConfiguration = SteddiTheme.mapConfiguration(traffic: false)
        map.showsCompass = false
        map.showsScale = false
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        map.addOverlays(coordinator.overlays, level: .aboveRoads)

        // The map's own double tap zooms; it must not also move the pin.
        let doubleTap = UITapGestureRecognizer()
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delegate = coordinator
        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.require(toFail: doubleTap)
        map.addGestureRecognizer(doubleTap)
        map.addGestureRecognizer(tap)

        coordinator.map = map
        view.onResize = { [weak coordinator] in coordinator?.refit() }
        return view
    }

    func updateUIView(_ view: SizedMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onPin = onPin
        coordinator.showPin(at: pinnedCoordinate, kind: pinKind)
        coordinator.isPinning = pinKind != nil
        coordinator.look = looks
    }

    final class ConditionPinAnnotation: NSObject, MKAnnotation {
        @objc dynamic var coordinate: CLLocationCoordinate2D
        var kind: RoadConditionKind

        init(coordinate: CLLocationCoordinate2D, kind: RoadConditionKind) {
            self.coordinate = coordinate
            self.kind = kind
        }
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        let polyline: MKPolyline
        let overlays: [MKPolyline]
        weak var map: MKMapView? { didSet { allowMoving() } }
        var look = 0 {
            didSet {
                guard look != oldValue, let stretch = shape.stretch(look: look) else { return }
                show(stretch, animated: true)
            }
        }
        var onPin: ((CLLocationCoordinate2D) -> Void)?
        var isPinning = false {
            didSet {
                guard isPinning != oldValue else { return }
                allowMoving()
                if !isPinning { fit(animated: true) }
            }
        }
        private let line: [CLLocationCoordinate2D]
        private let shape: RoutePreviewLine
        private let dashed: Set<ObjectIdentifier>
        /// How much of the world the map shows with the whole route in it.
        private var wholeWidth = 0.0
        private var pin: ConditionPinAnnotation?

        private let closeUpMeters = 400.0
        private let farMeters = 800.0
        private let zoomedShare = 0.8

        init(line: [CLLocationCoordinate2D], doubtful: [ClosedRange<Double>]) {
            self.line = line
            polyline = MKPolyline(coordinates: line, count: line.count)
            let shape = RoutePreviewLine(line, doubtful: doubtful)
            var overlays: [MKPolyline] = []
            var dashed: Set<ObjectIdentifier> = []
            for piece in shape.pieces {
                let overlay = MKPolyline(coordinates: piece.coordinates, count: piece.coordinates.count)
                overlays.append(overlay)
                if piece.isDoubtful { dashed.insert(ObjectIdentifier(overlay)) }
            }
            self.shape = shape
            self.overlays = overlays
            self.dashed = dashed
        }

        /// On the whole route one finger scrolls the page.
        private func allowMoving() {
            guard let map else { return }
            let isZoomedIn = wholeWidth > 0 && map.visibleMapRect.width < wholeWidth * zoomedShare
            let canMove = isPinning || isZoomedIn
            if map.isScrollEnabled != canMove { map.isScrollEnabled = canMove }
        }

        func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) { allowMoving() }

        func refit() {
            if pin == nil, let stretch = shape.stretch(look: look) {
                wholeWidth = wholeRect()?.width ?? 0
                show(stretch, animated: false)
            } else {
                fit(animated: false)
            }
        }

        private static let padding = UIEdgeInsets(top: 40, left: 40, bottom: 40, right: 40)

        private func wholeRect() -> MKMapRect? {
            guard let map, !map.bounds.isEmpty else { return nil }
            return map.mapRectThatFits(polyline.boundingMapRect, edgePadding: Self.padding)
        }

        private func show(_ stretch: RoutePreviewLine.Piece, animated: Bool) {
            guard let map, !map.bounds.isEmpty, let first = stretch.coordinates.first else { return }
            let rect = MKPolyline(coordinates: stretch.coordinates, count: stretch.coordinates.count).boundingMapRect
            let least = closeUpMeters * MKMapPointsPerMeterAtLatitude(first.latitude)
            map.setVisibleMapRect(
                rect.insetBy(dx: min(0, (rect.width - least) / 2), dy: min(0, (rect.height - least) / 2)),
                edgePadding: Self.padding, animated: animated
            )
        }

        func fit(animated: Bool) {
            guard let map, !map.bounds.isEmpty, !line.isEmpty else { return }
            wholeWidth = wholeRect()?.width ?? 0
            if let pin {
                zoom(to: pin.coordinate, animated: animated)
            } else {
                map.setVisibleMapRect(
                    polyline.boundingMapRect,
                    edgePadding: Self.padding,
                    animated: animated
                )
            }
        }

        private func zoom(to spot: CLLocationCoordinate2D, animated: Bool) {
            map?.setRegion(
                MKCoordinateRegion(center: spot, latitudinalMeters: closeUpMeters, longitudinalMeters: closeUpMeters),
                animated: animated
            )
        }

        func showPin(at coordinate: CLLocationCoordinate2D?, kind: RoadConditionKind?) {
            guard let coordinate, let kind else {
                if let shown = self.pin { map?.removeAnnotation(shown) }
                self.pin = nil
                return
            }
            guard let shown = self.pin else {
                let added = ConditionPinAnnotation(coordinate: coordinate, kind: kind)
                self.pin = added
                map?.addAnnotation(added)
                return
            }
            if shown.coordinate.latitude != coordinate.latitude || shown.coordinate.longitude != coordinate.longitude {
                shown.coordinate = coordinate
            }
            if shown.kind != kind {
                shown.kind = kind
                if let marker = map?.view(for: shown) as? MKMarkerAnnotationView { style(marker, as: kind) }
            }
        }

        private func style(_ marker: MKMarkerAnnotationView, as kind: RoadConditionKind) {
            marker.markerTintColor = UIColor(kind.selectedChipFill)
            marker.glyphTintColor = UIColor(kind.selectedChipForeground)
            marker.glyphImage = UIImage(systemName: kind.icon)
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard isPinning, let map else { return }
            let tapped = map.convert(recognizer.location(in: map), toCoordinateFrom: map)
            guard let spot = RoadConditionPin.place(tapped, on: line) else { return }
            onPin?(spot)
            // On a whole-route map a fingertip covers several streets, so the driver gets to see where the pin landed.
            let shownMeters = map.visibleMapRect.width / MKMapPointsPerMeterAtLatitude(spot.latitude)
            if shownMeters > farMeters { zoom(to: spot, animated: true) }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polyline = overlay as? MKPolyline else { return MKOverlayRenderer(overlay: overlay) }
            let renderer = MKPolylineRenderer(polyline: polyline)
            renderer.strokeColor = RouteLook.line(onDarkMap: mapView.isDark)
            renderer.lineWidth = 6
            if dashed.contains(ObjectIdentifier(polyline)) {
                renderer.lineCap = .butt
                renderer.lineDashPattern = [10, 8]
            } else {
                renderer.lineCap = .round
            }
            renderer.lineJoin = .round
            return renderer
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let pin = annotation as? ConditionPinAnnotation else { return nil }
            let marker = mapView.dequeueReusableAnnotationView(withIdentifier: "conditionPin") as? MKMarkerAnnotationView
                ?? MKMarkerAnnotationView(annotation: pin, reuseIdentifier: "conditionPin")
            marker.annotation = pin
            // A tap on the marker belongs to the map underneath.
            marker.isEnabled = false
            marker.displayPriority = .required
            style(marker, as: pin.kind)
            return marker
        }
    }
}
