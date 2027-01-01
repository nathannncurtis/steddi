import SwiftUI
import MapKit

struct RoutePreviewView: View {
    let preview: DrivePreview
    let onStart: (Int) -> Void
    let onCancel: () -> Void

    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue
    @State private var selectedIndex = 0
    @State private var cardHeight: CGFloat = 0

    private var routes: [FetchedRoute] { preview.routes }
    private var activeRoute: FetchedRoute { routes[min(selectedIndex, routes.count - 1)] }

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
                    lines: routes.map(\.line),
                    selectedIndex: selectedIndex,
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

    private var details: some View {
        VStack(spacing: 16) {
            Text(preview.context.destinationName)
                .font(SteddiTheme.body(16, highContrast: highContrast))
                .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.7)

            HStack(spacing: 24) {
                figure(travelTime.value, caption: travelTime.unit)

                Rectangle()
                    .fill(SteddiTheme.textMuted.opacity(0.3))
                    .frame(width: 1, height: 40)

                figure(NavigationEngine.formatDistance(activeRoute.distance), caption: "distance")
            }

            if !routeIndicators.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { indicatorChips }
                    VStack(spacing: 8) { indicatorChips }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var routeChoices: some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Array(routes.enumerated()), id: \.offset) { index, route in
                        routeChip(route, index: index)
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
                .foregroundStyle(SteddiTheme.textPrimary)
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
        HStack(spacing: 12) {
            Button(action: onCancel) {
                actionLabel("Cancel", weight: .medium)
            }
            .buttonStyle(.steddiGlass)

            Button {
                onStart(selectedIndex)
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

    private var travelTime: NavTrip {
        var readout = NavReadout()
        readout.etaMinutes = Int(ceil(activeRoute.expectedTravelTime / 60))
        return NavDisplay.trip(readout)
    }

    // MARK: - Route Indicators

    private var routeIndicators: [RoutePreviewIndicator] {
        preview.labels(for: selectedIndex).map {
            RoutePreviewIndicator(
                symbol: SteddiRoutePrefBadge.symbol(for: $0),
                label: $0,
                tone: $0.hasPrefix("Avoiding") || $0.hasPrefix("Goes around") ? .active : .content
            )
        }
    }

    private var indicatorChips: some View {
        ForEach(routeIndicators) { indicatorChip($0) }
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

    private func routeChip(_ route: FetchedRoute, index: Int) -> some View {
        let isSelected = index == selectedIndex
        return Button {
            selectedIndex = index
        } label: {
            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    if preview.passesThroughZone(index) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(SteddiTheme.warmRedText)
                            .accessibilityLabel("Passes through a no-go zone")
                    }
                    Text(index == 0 ? "Primary" : "Alt \(index)")
                        .font(SteddiTheme.body(12, highContrast: highContrast))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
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

extension FetchedRoute {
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
    let map = MKMapView()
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
        view.map.overrideUserInterfaceStyle = SteddiTheme.currentThemeMode.mapInterfaceStyle
        view.map.addGestureRecognizer(
            UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleTap(_:)))
        )
        view.onResize = { [weak coordinator] in coordinator?.fit(animated: false) }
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
            coordinator.fit(animated: !isFirst)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        weak var map: MKMapView?
        var padding: UIEdgeInsets?
        var onSelect: ((Int) -> Void)?
        private var lines: [MKPolyline] = []
        private var selected = 0

        func show(_ lines: [MKPolyline], selected: Int) {
            guard let map else { return }
            map.removeOverlays(map.overlays)
            // Set before adding overlays: MapKit may ask for the renderer inside addOverlay.
            self.lines = lines
            self.selected = selected
            for (index, line) in lines.enumerated() where index != selected {
                map.addOverlay(line, level: .aboveRoads)
            }
            if lines.indices.contains(selected) { map.addOverlay(lines[selected], level: .aboveRoads) }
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
            let renderer = CasedPolylineRenderer(polyline: polyline)
            if lines.indices.contains(selected), polyline === lines[selected] {
                renderer.strokeColor = SteddiTheme.accentUIColor
                renderer.lineWidth = 6
            } else {
                renderer.strokeColor = SteddiTheme.accentUIColor.withAlphaComponent(0.5)
                renderer.lineWidth = 5
                renderer.casingColor = RouteCasing.current.withAlphaComponent(0.35)
            }
            renderer.lineCap = .round
            renderer.lineJoin = .round
            return renderer
        }
    }
}
