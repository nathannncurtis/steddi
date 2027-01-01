import SwiftUI
import MapKit

struct RoutePreviewView: View {
    let preview: DrivePreview
    let onStart: (Int) -> Void
    let onCancel: () -> Void
    let onSelect: (Int) -> Void
    /// Back after a while away: shows newer routes and says where the one picked by then went, or nil.
    let onReturn: @MainActor (@MainActor () -> Int) async -> Int?

    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue
    @State private var selectedIndex = 0
    @State private var cardHeight: CGFloat = 0
    @State private var choices: RouteChoices
    @State private var isLookingAgain = false

    init(
        preview: DrivePreview, onStart: @escaping (Int) -> Void, onCancel: @escaping () -> Void,
        onSelect: @escaping (Int) -> Void,
        onReturn: @escaping @MainActor (@MainActor () -> Int) async -> Int?
    ) {
        self.preview = preview
        self.onStart = onStart
        self.onCancel = onCancel
        self.onSelect = onSelect
        self.onReturn = onReturn
        _choices = State(initialValue: RouteChoices(preview))
    }

    private var routes: [FetchedRoute] { preview.routes }
    private var pickedIndex: Int { min(selectedIndex, routes.count - 1) }

    private var highContrast: Bool { DisplayModeService.shared.useHighContrast }

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    var body: some View {
        let _ = accentColor // force SwiftUI re-render on accent change
        GeometryReader { space in
            let layout = RoutePreviewLayout(safeSize: space.size, insets: space.safeAreaInsets)
            ZStack {
                NavigationPreviewMap(
                    lines: choices.lines,
                    selectedIndex: pickedIndex,
                    padding: cardHeight > 0 ? layout.mapPadding(cardHeight: cardHeight) : nil,
                    margins: layout.mapMargins(cardHeight: cardHeight),
                    onSelect: { selectedIndex = $0 }
                )
                .ignoresSafeArea()

                card(layout)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: layout.isSideCard ? .bottomTrailing : .bottom)
                    .ignoresSafeArea()
            }
        }
        .preferredColorScheme(resolvedColorScheme)
        .onChange(of: selectedIndex) { onSelect(selectedIndex) }
        .onAppear { choices.times.load() }
        .onDisappear { choices.times.cancel() }
        .onChange(of: preview.foundAt) {
            choices.times.cancel()
            choices = RouteChoices(preview)
            choices.times.load()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            lookAgain()
        }
    }

    private func card(_ layout: RoutePreviewLayout) -> some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: 24,
            bottomLeadingRadius: layout.isSideCard ? 24 : 0,
            bottomTrailingRadius: layout.isSideCard ? 24 : 0,
            topTrailingRadius: 24
        )
        return VStack(spacing: 16) {
            ViewThatFits(in: .vertical) {
                details
                ScrollView { details }
            }
            if routes.count > 1 { routeChoices }
            actionButtons
        }
        .padding(layout.cardPadding)
        .frame(width: layout.cardWidth)
        .mapGlassScrim(in: shape)
        .steddiGlass(tint: nil, interactive: false, in: shape)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
        .frame(maxHeight: layout.maxCardHeight, alignment: .bottom)
        .padding(layout.cardMargins)
    }

    /// Every route's details are laid out, so that picking another one never changes the card's size.
    private var details: some View {
        VStack(spacing: 16) {
            VStack(spacing: 2) {
                Text(preview.context.destinationName)
                    .font(SteddiTheme.body(16, highContrast: highContrast))
                    .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                if let address = preview.address, !address.isEmpty, address != preview.context.destinationName {
                    Text(address)
                        .font(SteddiTheme.body(12, highContrast: highContrast))
                        .foregroundStyle(SteddiTheme.textMuted(highContrast: highContrast))
                        .lineLimit(1)
                }
            }

            ZStack(alignment: .top) {
                ForEach(routes.indices, id: \.self) { index in
                    figures(index)
                        .opacity(index == pickedIndex ? 1 : 0)
                        .accessibilityHidden(index != pickedIndex)
                }
            }
        }
    }

    private func figures(_ index: Int) -> some View {
        VStack(spacing: 16) {
            // The timeline's own date is the start of the minute, which would show the arrival a minute early.
            TimelineView(.everyMinute) { _ in
                VStack(spacing: 6) {
                    HStack(spacing: 24) {
                        figure(minutes(index), caption: "time")

                        Rectangle()
                            .fill(SteddiTheme.textMuted.opacity(0.3))
                            .frame(width: 1, height: 40)

                        figure(NavigationEngine.formatDistance(routes[index].distance), caption: "distance")
                    }

                    Text("Arrives \(Date().addingTimeInterval(seconds(index)).formatted(date: .omitted, time: .shortened))")
                        .font(SteddiTheme.body(15, highContrast: highContrast))
                        .foregroundStyle(
                            isLookingAgain
                                ? SteddiTheme.textMuted(highContrast: highContrast)
                                : SteddiTheme.textSecondary(highContrast: highContrast)
                        )
                        .lineLimit(1)
                }
            }

            let indicators = routeIndicators(index)
            if !indicators.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { chips(indicators) }
                    VStack(spacing: 8) { chips(indicators) }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var routeChoices: some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(routes.indices, id: \.self) { index in
                        routeChip(index)
                    }
                }
                .padding(.horizontal, 4)
            }
            .onChange(of: selectedIndex) { _, index in
                withAnimation(SteddiMotion.shouldAnimate ? .easeInOut(duration: 0.2) : nil) {
                    scroller.scrollTo(index, anchor: .center)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func figure(_ value: String, caption: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(SteddiTheme.mono(36))
                .foregroundStyle(isLookingAgain ? SteddiTheme.textMuted(highContrast: highContrast) : SteddiTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            Text(caption)
                .font(SteddiTheme.body(14, highContrast: highContrast))
                .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
    }

    private var actionButtons: some View {
        OneToTwoRow(spacing: 12) {
            Button(action: onCancel) {
                actionLabel("Cancel", weight: .medium)
            }
            .buttonStyle(.steddiGlass)

            Button {
                onStart(pickedIndex)
            } label: {
                actionLabel("Start", weight: .semibold)
            }
            .buttonStyle(.steddiPrimary)
        }
    }

    private func actionLabel(_ title: String, weight: Font.Weight) -> some View {
        Text(title)
            .font(.body.weight(weight))
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 24)
            .padding(.vertical, 14)
            .contentShape(Capsule())
    }

    /// The planned time until the live one is there.
    private func seconds(_ index: Int) -> TimeInterval {
        choices.times.seconds(for: index) ?? routes[index].expectedTravelTime
    }

    /// Counted as the drive counts them, so Start does not change the number.
    private func minutes(_ index: Int) -> String {
        let now = Date()
        return NavigationAttributes.ContentState.duration(
            minutes: NavigationEngine.minutesLeft(until: now.addingTimeInterval(seconds(index)), now: now)
        )
    }

    private func lookAgain() {
        guard preview.isOld(at: Date()), !isLookingAgain else { return }
        isLookingAgain = true
        Task {
            if let kept = await onReturn({ pickedIndex }) { selectedIndex = kept }
            isLookingAgain = false
        }
    }

    // MARK: - Route Indicators

    private func routeIndicators(_ index: Int) -> [RoutePreviewIndicator] {
        preview.labels(for: index).map {
            RoutePreviewIndicator(
                symbol: SteddiRoutePrefBadge.symbol(for: $0),
                label: $0,
                tone: $0.hasPrefix("Avoiding") ? .active : .content
            )
        }
    }

    private func chips(_ indicators: [RoutePreviewIndicator]) -> some View {
        ForEach(indicators) { indicatorChip($0) }
    }

    private func indicatorChip(_ indicator: RoutePreviewIndicator) -> some View {
        let isActive = indicator.tone == .active
        return HStack(spacing: 6) {
            Image(systemName: indicator.symbol)
                .font(SteddiTheme.text(12, .semibold))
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

    private func routeChip(_ index: Int) -> some View {
        let isSelected = index == pickedIndex
        return Button {
            selectedIndex = index
        } label: {
            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    if preview.passesThroughZone(index) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(SteddiTheme.warmRedText)
                            .accessibilityHidden(true)
                    }
                    Text(preview.choiceName(index))
                        .font(SteddiTheme.body(13, highContrast: highContrast))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                TimelineView(.everyMinute) { _ in Text(minutes(index)) }
                    .font(SteddiTheme.mono(14))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if let note = routes[index].zoneNote {
                    Text(note.label)
                        .font(SteddiTheme.body(11, highContrast: highContrast))
                        .lineLimit(1)
                        .frame(maxWidth: 180)
                }
            }
            .frame(minWidth: 84, maxWidth: 190)
            .foregroundStyle(isSelected ? SteddiTheme.textPrimary : SteddiTheme.textMuted(highContrast: highContrast))
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: SteddiTheme.radiusButton)
                    .fill(isSelected ? SteddiTheme.accentSubtle : SteddiTheme.surfaceSecondary)
            )
            .overlay(
                RoundedRectangle(cornerRadius: SteddiTheme.radiusButton)
                    .stroke(isSelected ? SteddiTheme.accent.opacity(0.3) : .clear, lineWidth: 1)
            )
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct RoutePreviewIndicator: Identifiable {
    enum Tone: Equatable { case content, active }

    let symbol: String
    let label: String
    let tone: Tone

    var id: String { "\(label)-\(tone)" }
}

/// Where the card goes and how much of the map it leaves for the routes, in full-screen points.
struct RoutePreviewLayout: Equatable {
    let size: CGSize
    let insets: EdgeInsets

    init(safeSize: CGSize, insets: EdgeInsets) {
        self.insets = insets
        size = CGSize(
            width: safeSize.width + insets.leading + insets.trailing,
            height: safeSize.height + insets.top + insets.bottom
        )
    }

    var isSideCard: Bool { size.width > size.height }

    var cardWidth: CGFloat { isSideCard ? min(360, (size.width * 0.46).rounded()) : size.width }

    var maxCardHeight: CGFloat {
        isSideCard ? size.height - cardMargins.top - cardMargins.bottom : (size.height * 0.6).rounded()
    }

    var cardPadding: EdgeInsets {
        guard !isSideCard else { return EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16) }
        return EdgeInsets(top: 24, leading: 24, bottom: max(24, insets.bottom + 8), trailing: 24)
    }

    var cardMargins: EdgeInsets {
        guard isSideCard else { return EdgeInsets() }
        return EdgeInsets(
            top: max(12, insets.top), leading: 0, bottom: max(12, insets.bottom), trailing: max(12, insets.trailing)
        )
    }

    /// Keeps Apple's Maps and Legal label above the card, or sideways in the corner the card leaves free.
    func mapMargins(cardHeight: CGFloat) -> UIEdgeInsets {
        UIEdgeInsets(
            top: insets.top + 8,
            left: insets.leading + 8,
            bottom: (isSideCard ? insets.bottom : min(cardHeight, maxCardHeight)) + MapCover.labelGap,
            right: insets.trailing + 8
        )
    }

    /// Edges to keep clear when the routes are fitted.
    func mapPadding(cardHeight: CGFloat) -> UIEdgeInsets {
        UIEdgeInsets(
            top: insets.top + 32,
            left: insets.leading + 32,
            bottom: isSideCard ? insets.bottom + 32 : min(cardHeight, maxCardHeight) + 24,
            right: isSideCard ? cardWidth + cardMargins.trailing + 24 : insets.trailing + 32
        )
    }
}

/// The lines and the live times of one set of routes.
@MainActor
final class RouteChoices {
    let lines: [MKPolyline]
    let times: CarPlayRoutePreview

    init(_ preview: DrivePreview) {
        lines = preview.routes.map(\.line)
        times = CarPlayRoutePreview(preview: preview)
    }
}

/// Two buttons side by side, the second twice as wide as the first.
struct OneToTwoRow: Layout {
    let spacing: CGFloat

    private func widths(in width: CGFloat) -> [CGFloat] {
        let first = max(0, (width - spacing) / 3)
        return [first, first * 2]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: 52)).width
        let heights = zip(subviews, widths(in: width)).map { view, width in
            view.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }
        return CGSize(width: width, height: heights.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (view, width) in zip(subviews, widths(in: bounds.width)) {
            view.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + spacing
        }
    }
}

extension FetchedRoute {
    /// Only Apple's own routes come with a line ready to draw.
    var line: MKPolyline { mkRoute?.polyline ?? MKPolyline(coordinates: polyline, count: polyline.count) }
}

enum RoutePreviewLines {
    /// The smallest area that shows every route, so switching between them never moves the map.
    static func bounds(of lines: [MKPolyline]) -> MKMapRect {
        lines.reduce(MKMapRect.null) { $0.union($1.boundingMapRect) }
    }

    /// The route under a finger, or nil when none is within `reach` map points.
    /// Where routes share a road the selected one is on top and keeps the tap.
    static func index(at point: MKMapPoint, in lines: [MKPolyline], selected: Int, reach: Double) -> Int? {
        let distances = lines.map { distance(from: point, to: $0) }
        guard let nearest = distances.indices.min(by: { distances[$0] < distances[$1] }),
              distances[nearest] <= reach else { return nil }
        if distances.indices.contains(selected), distances[selected] <= distances[nearest] + reach / 4 { return selected }
        return nearest
    }

    private static func distance(from point: MKMapPoint, to line: MKPolyline) -> Double {
        let points = line.points()
        var best = Double.greatestFiniteMagnitude
        for i in 0..<max(0, line.pointCount - 1) {
            let a = points[i], b = points[i + 1]
            let dx = b.x - a.x, dy = b.y - a.y
            let length = dx * dx + dy * dy
            let t = length > 0 ? min(1, max(0, ((point.x - a.x) * dx + (point.y - a.y) * dy) / length)) : 0
            best = min(best, hypot(point.x - a.x - t * dx, point.y - a.y - t * dy))
        }
        return best
    }
}

/// Holds a map and reports each time it has a new size. Fitting a line before that has no effect or a wrong one.
final class SizedMapView: UIView {
    let map: MKMapView = ThemedMapView(frame: .zero)
    var onResize: (() -> Void)?
    private var fittedSize = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(map)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        map.frame = bounds
        guard !bounds.isEmpty, bounds.size != fittedSize else { return }
        fittedSize = bounds.size
        map.layoutIfNeeded()
        onResize?()
    }
}

/// Every offered route, the selected one on top, fitted beside the card.
struct NavigationPreviewMap: UIViewRepresentable {
    let lines: [MKPolyline]
    let selectedIndex: Int
    /// Nil until the card has been measured.
    let padding: UIEdgeInsets?
    let margins: UIEdgeInsets
    let onSelect: (Int) -> Void

    func makeUIView(context: Context) -> SizedMapView {
        let view = SizedMapView()
        let coordinator = context.coordinator
        view.map.delegate = coordinator
        view.map.preferredConfiguration = SteddiTheme.mapConfiguration(traffic: true, poiFilter: .excludingAll)
        view.map.showsUserLocation = true
        view.map.showsCompass = false
        view.map.showsScale = false
        view.map.insetsLayoutMarginsFromSafeArea = false
        view.map.layoutMargins = margins
        view.map.addGestureRecognizer(
            UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleTap(_:)))
        )
        coordinator.noticesMoves(of: view.map)
        view.onResize = { [weak coordinator] in
            coordinator?.isMoved = false
            coordinator?.fit(animated: false)
        }
        coordinator.map = view.map
        return view
    }

    func updateUIView(_ view: SizedMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onSelect = onSelect
        coordinator.show(lines, selected: selectedIndex)
        if coordinator.padding != padding || view.map.layoutMargins != margins {
            let isFirst = coordinator.padding == nil
            coordinator.padding = padding
            view.map.layoutMargins = margins
            if !coordinator.isMoved { coordinator.fit(animated: !isFirst) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        static let drawSeconds: TimeInterval = 0.6

        weak var map: MKMapView?
        var padding: UIEdgeInsets?
        var onSelect: ((Int) -> Void)?
        /// The driver moved the map, so it stays where they put it.
        var isMoved = false
        private var lines: [MKPolyline] = []
        private var selected = 0
        private var isDark = false
        private var puckCourse = PuckCourse()
        private var drawnFrom: CFTimeInterval?
        private var drawLink: CADisplayLink?
        private let renderers = NSHashTable<RouteDrawRenderer>.weakObjects()

        func show(_ lines: [MKPolyline], selected: Int) {
            guard let map else { return }
            let isNew = !self.lines.elementsEqual(lines) { $0 === $1 }
            guard isNew || selected != self.selected || map.isDark != isDark else { return }
            if isNew, SteddiMotion.shouldAnimate { startDrawing() }
            let isReplaced = isNew && !self.lines.isEmpty
            map.removeOverlays(map.overlays)
            // Set before adding overlays: MapKit may ask for the renderer inside addOverlay.
            self.lines = lines
            self.selected = selected
            isDark = map.isDark
            for (index, line) in lines.enumerated() where index != selected {
                map.addOverlay(line, level: .aboveRoads)
            }
            if lines.indices.contains(selected) { map.addOverlay(lines[selected], level: .aboveRoads) }
            if isReplaced {
                isMoved = false
                fit(animated: true)
            }
        }

        private var drawn: CGFloat {
            guard let drawnFrom else { return 1 }
            return CGFloat(RouteDrawGeometry.easeOut((CACurrentMediaTime() - drawnFrom) / Self.drawSeconds))
        }

        private func startDrawing() {
            drawLink?.invalidate()
            drawnFrom = CACurrentMediaTime()
            let link = CADisplayLink(target: DrawLinkProxy(self), selector: #selector(DrawLinkProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            drawLink = link
        }

        fileprivate func drawMore() {
            let drawn = self.drawn
            renderers.allObjects.forEach { $0.animationProgress = drawn }
            guard drawn >= 1 else { return }
            drawnFrom = nil
            stopDrawing()
        }

        func stopDrawing() {
            drawLink?.invalidate()
            drawLink = nil
        }

        func noticesMoves(of map: MKMapView) {
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleMove(_:)))
            doubleTap.numberOfTapsRequired = 2
            let moves: [UIGestureRecognizer] = [
                UIPanGestureRecognizer(target: self, action: #selector(handleMove(_:))),
                UIPinchGestureRecognizer(target: self, action: #selector(handleMove(_:))),
                doubleTap,
            ]
            for move in moves {
                move.delegate = self
                move.cancelsTouchesInView = false
                map.addGestureRecognizer(move)
            }
        }

        @objc private func handleMove(_ recognizer: UIGestureRecognizer) {
            if recognizer.state == .began || recognizer.state == .ended { isMoved = true }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        func fit(animated: Bool) {
            guard let map, let padding, !lines.isEmpty,
                  padding.left + padding.right < map.bounds.width,
                  padding.top + padding.bottom < map.bounds.height else { return }
            // MapKit adds the map's margins to the padding.
            let margins = map.layoutMargins
            map.setVisibleMapRect(
                RoutePreviewLines.bounds(of: lines),
                edgePadding: UIEdgeInsets(
                    top: max(0, padding.top - margins.top), left: max(0, padding.left - margins.left),
                    bottom: max(0, padding.bottom - margins.bottom), right: max(0, padding.right - margins.right)
                ),
                animated: animated
            )
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard let map else { return }
            let location = recognizer.location(in: map)
            let point = MKMapPoint(map.convert(location, toCoordinateFrom: map))
            let edge = MKMapPoint(map.convert(CGPoint(x: location.x + 22, y: location.y), toCoordinateFrom: map))
            let reach = hypot(edge.x - point.x, edge.y - point.y)
            guard let index = RoutePreviewLines.index(at: point, in: lines, selected: selected, reach: reach),
                  index != selected else { return }
            onSelect?(index)
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polyline = overlay as? MKPolyline else { return MKOverlayRenderer(overlay: overlay) }
            let isPicked = lines.indices.contains(selected) && polyline === lines[selected]
            let renderer = RouteDrawRenderer(polyline: polyline)
            renderer.animationProgress = drawn
            renderers.add(renderer)
            renderer.strokeColor = RouteLook.line(onDarkMap: mapView.isDark, isPicked: isPicked)
            renderer.lineWidth = isPicked ? 6 : 5
            renderer.lineCap = .round
            renderer.lineJoin = .round
            return renderer
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard annotation is MKUserLocation else { return nil }
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: "SteddiPuck")
                ?? MKAnnotationView(annotation: annotation, reuseIdentifier: "SteddiPuck")
            view.image = SteddiMapContainer.makePuckImage()
            view.canShowCallout = false
            return view
        }

        func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
            guard let fix = userLocation.location else { return }
            puckCourse.note(fix)
            turnPuck(on: mapView)
        }

        func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) { turnPuck(on: mapView) }

        private func turnPuck(on map: MKMapView) {
            map.view(for: map.userLocation)?.transform = CGAffineTransform(
                rotationAngle: puckCourse.turn(mapHeading: map.camera.heading)
            )
        }
    }

    static func dismantleUIView(_ view: SizedMapView, coordinator: Coordinator) { coordinator.stopDrawing() }
}

/// CADisplayLink retains its target; this breaks the cycle.
@MainActor
private final class DrawLinkProxy: NSObject {
    private weak var coordinator: NavigationPreviewMap.Coordinator?

    init(_ coordinator: NavigationPreviewMap.Coordinator) { self.coordinator = coordinator }

    @objc func tick(_ link: CADisplayLink) {
        guard let coordinator else { return link.invalidate() }
        coordinator.drawMore()
    }
}
