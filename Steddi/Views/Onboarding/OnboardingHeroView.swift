import SwiftUI
import MapKit

/// The first screen: a route draws across a dark map, then the name and the button appear.
struct OnboardingHeroView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var onAnimationComplete: () -> Void

    @State private var copyVisible = false
    @State private var wordmarkVisible = false
    @Namespace private var wordmarkNamespace

    var body: some View {
        ZStack {
            OnboardingHeroMap(
                reduceMotion: reduceMotion,
                onAnimationComplete: handleDrawComplete
            )
            .ignoresSafeArea()
            .accessibilityElement()
            .accessibilityLabel("A route draws across the map")

            LinearGradient(
                colors: [.black.opacity(0.55), .black.opacity(0.15), .black.opacity(0.45)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack {
                Spacer()
                wordmarkPlate
                    .padding(.bottom, 18)

                VStack(spacing: 8) {
                    Text("Welcome")
                        .font(SteddiTheme.heading(30))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .legibleOverMap(isAlwaysLight: true)
                    Text("Let's get started")
                        .font(.title3)
                        .foregroundStyle(SteddiTheme.onboardingTextSecondary)
                        .legibleOverMap(isAlwaysLight: true)
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 18)
                .background(
                    RadialGradient(
                        colors: [.black.opacity(0.5), .black.opacity(0.32), .clear],
                        center: .center,
                        startRadius: 0,
                        endRadius: 180
                    )
                    .blur(radius: 12)
                    .allowsHitTesting(false)
                )
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)
                .padding(.horizontal, 32)
                .padding(.bottom, 60)
                .opacity(copyVisible ? 1 : 0)
                .offset(y: copyVisible ? 0 : 12)
            }
        }
    }

    @ViewBuilder
    private var wordmarkPlate: some View {
        if wordmarkVisible {
            GlassEffectContainer(spacing: 12) {
                Text("Steddi")
                    .font(SteddiTheme.heading(30))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 12)
                    .steddiGlass(in: Capsule(), fallbackFill: SteddiTheme.onboardingCardFallbackFill)
                    .glassEffectID("onboarding.wordmark", in: wordmarkNamespace)
                    .glassEffectTransition(.materialize)
            }
            .offset(y: wordmarkVisible ? 0 : 8)
            .accessibilityAddTraits(.isHeader)
            .accessibilityLabel("Steddi")
        }
    }

    private func handleDrawComplete() {
        withAnimation(TransitionKit.onboardingWordmark) {
            wordmarkVisible = true
        }
        withAnimation(SteddiMotion.resolve(.easeOut(duration: 0.6).delay(0.15))) {
            copyVisible = true
        }
        onAnimationComplete()
    }
}

/// How much of the route is drawn. MapKit creates the renderer whenever it first draws the overlay, which can be
/// before the first tick, long after it, or not at all.
struct HeroDrawTiming {
    static let duration: TimeInterval = 2.5
    /// The Next button waits for the drawing, so a renderer that never comes cannot hold it back.
    static let longestWait: TimeInterval = 2

    /// What any renderer should show now, including one created after the drawing finished.
    private(set) var progress: Double = 0
    private(set) var isDone = false
    private var waitingSince: TimeInterval?
    private var drawingSince: TimeInterval?

    mutating func showWhole() {
        progress = 1
        isDone = true
    }

    mutating func tick(at now: TimeInterval, hasRenderer: Bool) {
        guard !isDone else { return }
        guard hasRenderer || drawingSince != nil else {
            let since = waitingSince ?? now
            waitingSince = since
            if now - since >= Self.longestWait { showWhole() }
            return
        }
        let since = drawingSince ?? now
        drawingSince = since
        let fraction = min(1, (now - since) / Self.duration)
        progress = RouteDrawGeometry.easeOut(fraction)
        if fraction >= 1 { showWhole() }
    }
}

/// Fits the route again whenever the size changes, because the map has no size yet when it is created.
final class HeroMapView: MKMapView {
    var routeRect = MKMapRect.null
    private var fittedSize = CGSize.zero

    static func padding(for size: CGSize) -> UIEdgeInsets {
        UIEdgeInsets(top: size.height * 0.15, left: 60, bottom: size.height * 0.22, right: 60)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !routeRect.isNull, bounds.width > 120, bounds.height > 0, bounds.size != fittedSize else { return }
        fittedSize = bounds.size
        setVisibleMapRect(routeRect, edgePadding: Self.padding(for: bounds.size), animated: false)
    }
}

/// A fixed route through San Francisco, because location has not been asked for yet.
struct OnboardingHeroMap: UIViewRepresentable {
    let reduceMotion: Bool
    var onAnimationComplete: () -> Void

    static let demoRoute: [CLLocationCoordinate2D] = [
        .init(latitude: 37.7935, longitude: -122.3960),
        .init(latitude: 37.7918, longitude: -122.4015),
        .init(latitude: 37.7890, longitude: -122.4060),
        .init(latitude: 37.7861, longitude: -122.4098),
        .init(latitude: 37.7825, longitude: -122.4135),
        .init(latitude: 37.7799, longitude: -122.4185),
        .init(latitude: 37.7770, longitude: -122.4232),
        .init(latitude: 37.7742, longitude: -122.4290),
        .init(latitude: 37.7724, longitude: -122.4350),
    ]

    func makeCoordinator() -> Coordinator {
        Coordinator(onAnimationComplete: onAnimationComplete)
    }

    func makeUIView(context: Context) -> HeroMapView {
        let mapView = HeroMapView()
        mapView.delegate = context.coordinator
        mapView.preferredConfiguration = SteddiTheme.mapConfiguration(traffic: false, poiFilter: .excludingAll)
        mapView.overrideUserInterfaceStyle = .dark
        mapView.isZoomEnabled = false
        mapView.isScrollEnabled = false
        mapView.isRotateEnabled = false
        mapView.isPitchEnabled = false
        mapView.showsUserLocation = false
        mapView.showsCompass = false
        mapView.showsScale = false

        let polyline = MKPolyline(coordinates: Self.demoRoute, count: Self.demoRoute.count)
        context.coordinator.routePolyline = polyline
        mapView.routeRect = polyline.boundingMapRect
        mapView.addOverlay(polyline, level: .aboveRoads)
        context.coordinator.startDrawOn(reduceMotion: reduceMotion)
        return mapView
    }

    func updateUIView(_ uiView: HeroMapView, context: Context) {}

    static func dismantleUIView(_ uiView: HeroMapView, coordinator: Coordinator) {
        coordinator.stopLink()
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        var routePolyline: MKPolyline?
        private weak var renderer: RouteDrawRenderer?
        private var displayLink: CADisplayLink?
        private var timing = HeroDrawTiming()
        private let onAnimationComplete: () -> Void

        init(onAnimationComplete: @escaping () -> Void) {
            self.onAnimationComplete = onAnimationComplete
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polyline = overlay as? MKPolyline, polyline === routePolyline else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let r = RouteDrawRenderer(polyline: polyline)
            r.strokeColor = RouteLook.line(onDarkMap: true)
            r.lineWidth = 7
            r.animationProgress = CGFloat(timing.progress)
            renderer = r
            return r
        }

        func startDrawOn(reduceMotion: Bool) {
            guard !reduceMotion else {
                timing.showWhole()
                finish()
                return
            }
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        @objc private func tick() {
            guard !timing.isDone else { return }
            timing.tick(at: CACurrentMediaTime(), hasRenderer: renderer != nil)
            renderer?.animationProgress = CGFloat(timing.progress)
            if timing.isDone { finish() }
        }

        private func finish() {
            stopLink()
            renderer?.animationProgress = 1
            let done = onAnimationComplete
            // SwiftUI state must not change while the map view is being made.
            DispatchQueue.main.async { done() }
        }

        func stopLink() {
            displayLink?.invalidate()
            displayLink = nil
        }
    }
}
