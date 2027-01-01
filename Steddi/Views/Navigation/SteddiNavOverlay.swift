import SwiftUI
import CoreLocation
import UIKit

private let navScreenSpace = "nav.screen"

/// The driving screen's controls and readouts, drawn over the map.
/// What each piece says is decided in `NavDisplay`, what fits in `NavLayout`.
struct SteddiNavOverlay: View {
    let engine: NavigationEngine
    let onEndNavigation: () -> Void
    var onToggleView: (Bool) -> Void = { _ in }
    var onSwitchRoute: ((UUID) -> Void)? = nil
    /// The heading is the one the car had when Report was opened.
    var onReportCameraHeading: ((CameraReportKind, CLLocationCoordinate2D, Double?) -> Void)? = nil
    var commute: Commute? = nil
    var direction: CommuteDirection? = nil
    var tripContext: TripNavContext? = nil
    /// Told how much of the map the bar and the cards on it cover.
    var onCover: (MapCover) -> Void = { _ in }

    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage("steddi.voiceGuidanceEnabled") var isVoiceOn: Bool = true
    @AppStorage("steddi.showNowPlayingBar") private var showNowPlayingBar: Bool = true
    @AppStorage("steddi.units") private var units: String = MeasurementUnit.miles.rawValue
    @AppStorage("steddi.passengerMode") private var isPassengerMode: Bool = false
    @AppStorage("steddi.accessibilityMode") private var isAccessibilityMode: Bool = false

    @Environment(DriveSession.self) private var session: DriveSession?
    @Environment(LocationService.self) private var location: LocationService?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var navState = NavigationStateManager.shared
    @State private var mapState = NavDisplayState.shared
    @State private var nowPlaying = NowPlayingService.shared
    @State var is3DView: Bool = true
    @State private var gps = NavGPS.ok
    @State private var compassSector: Int?
    @State private var emergency = DriveEmergencyScreen.shared
    @State private var showReportSheet = false
    @State private var reportSpot: ReportSpot?
    @State private var toast: NavToast?
    @State private var toastCount = 0
    private static let driveStartSeconds = 10.0
    @State private var hiddenCameras: Set<String> = []
    @State private var floatingButtonsAppeared = false

    @Namespace private var navGlassNamespace
    @Namespace private var bannerGlassNamespace

    private var highContrast: Bool { DisplayModeService.shared.useHighContrast }

    /// Everything on screen at one moment, read once per update.
    private struct Moment {
        var readout: NavReadout
        var banner: NavBanner
        var ahead: NavAhead?
        var suggestion: NavigationStateManager.RerouteSuggestionSnapshot?
        var isFreeLook: Bool
        var hasNowPlaying: Bool
        var hasWeather: Bool
        var badges: [String]
        /// A trip stop is not the end of the drive.
        var isDone: Bool

        var aheadCard: NavAheadCard? {
            ahead.map { NavDisplay.aheadCard($0, hasRerouteCard: suggestion != nil) }
        }
    }

    private func currentMoment() -> Moment {
        let readout = NavReadout(engine: engine, session: session?.guidance)
        let camera = engine.approachingCamera.flatMap { hiddenCameras.contains($0.alertID) ? nil : $0 }
        return Moment(
            readout: readout,
            banner: NavDisplay.banner(
                readout, gps: gps,
                destination: tripContext?.nextStopName ?? session?.drive?.context.destinationName,
                zoneWarning: session?.zoneWarning,
                simplified: DisplayModeService.shared.useSimplifiedInstructions
            ),
            ahead: NavDisplay.ahead(
                camera: camera, condition: engine.approachingRoadCondition, position: engine.currentCoordinate,
                hasArrived: readout.hasArrived, isParked: session?.isParked == true
            ),
            suggestion: readout.hasArrived ? nil : navState.rerouteSuggestion,
            isFreeLook: mapState.isFreeLook,
            hasNowPlaying: showNowPlayingBar && nowPlaying.hasNowPlaying && !SongCardService.shared.isExpecting,
            hasWeather: WeatherKitService.shared.getCachedCondition()?.symbol != nil,
            badges: RoutePreferences.resolve(commute: commute)
                .labels(for: session?.drive?.plan, lacksLiveTraffic: session?.lacksLiveTraffic == true),
            isDone: readout.hasArrived && session?.phase == .arrived
        )
    }

    private func plan(_ moment: Moment, _ screen: NavScreen) -> NavPlan {
        let banner = moment.banner
        let title = NavDisplay.fitted(
            banner.title, road: banner.road, perLine: screen.titleCharacters, maxLines: screen.titleLines
        )
        return NavLayout.plan(
            NavContent(
                titleLines: min(screen.titleLines, NavDisplay.lineCount(title, perLine: screen.titleCharacters)),
                hasToward: banner.toward != nil,
                hasNotice: banner.notice != nil,
                hasNext: banner.next != nil,
                hasTrip: tripContext != nil,
                hasStreet: !moment.readout.roadName.isEmpty,
                hasBadge: !moment.badges.isEmpty,
                hasNowPlaying: moment.hasNowPlaying,
                hasWeather: moment.hasWeather,
                ahead: moment.aheadCard,
                hasReroute: moment.suggestion != nil,
                isFreeLook: moment.isFreeLook
            ),
            on: screen
        )
    }

    var body: some View {
        let _ = (accentColor, units, dynamicTypeSize)
        let _ = (isPassengerMode, isAccessibilityMode)
        let moment = currentMoment()
        GeometryReader { space in
            let screen = NavScreen.live(size: space.size)
            let plan = self.plan(moment, screen)
            Group {
                if screen.isLandscape {
                    landscape(moment, plan, screen)
                } else {
                    portrait(moment, plan, screen)
                }
            }
            .animation(TransitionKit.standardEntrance, value: moment.ahead?.id)
            .animation(TransitionKit.standardEntrance, value: moment.suggestion)
        }
        .sheet(isPresented: $showReportSheet) {
            NavReportSheet(
                isLandscape: verticalSizeClass == .compact,
                highContrast: highContrast,
                onChoose: report,
                onCancel: { showReportSheet = false }
            )
            .presentationDetents(verticalSizeClass == .compact ? [.height(230), .large] : [.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .onAppear {
            nowPlaying.startObserving()
            SongCardService.shared.start(for: .phone) { UIApplication.shared.applicationState == .active }
            withAnimation(TransitionKit.floatingButtonEntrance) { floatingButtonsAppeared = true }
            if let drive = session?.drive, drive.remindsVoiceIsOff, !isVoiceOn,
               Date().timeIntervalSince(drive.startedAt) < Self.driveStartSeconds {
                show(.voiceStillOff(id: nextToastID()))
            }
        }
        .onDisappear {
            nowPlaying.stopObserving()
            SongCardService.shared.stop(for: .phone)
        }
        .onChange(of: mapState.headingDegrees ?? engine.headingDegrees, initial: true) { _, degrees in
            guard let degrees else { return }
            compassSector = NavDisplay.compassSector(current: compassSector, degrees: degrees)
        }
        .onChange(of: navState.isCarPlayActive) { _, isActive in
            if isActive { showReportSheet = false }
        }
        .task(id: [engine.hasArrived, engine.signal == .waiting]) { await watchGPS() }
        .task { await watchOtherAudio() }
        .task(id: toast) {
            guard let toast else { return }
            try? await Task.sleep(for: .seconds(toast.seconds))
            guard !Task.isCancelled else { return }
            withAnimation(TransitionKit.quickFade) { self.toast = nil }
        }
    }

    /// Nothing else redraws the screen once fixes stop, so this checks every second.
    private func watchGPS() async {
        while !Task.isCancelled {
            let state = NavGPS.current(engine: engine, location: location)
            if gps != state { gps = state }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Other apps send no notice when they start or stop playing.
    private func watchOtherAudio() async {
        while showNowPlayingBar, !Task.isCancelled {
            nowPlaying.followOtherAudio()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    // MARK: - Portrait

    private func portrait(_ moment: Moment, _ plan: NavPlan, _ screen: NavScreen) -> some View {
        VStack(spacing: 0) {
            GlassEffectContainer(spacing: 6) {
                VStack(spacing: NavLayout.gap) {
                    banner(moment, plan, screen)
                    if plan.showsNext, let next = moment.banner.next {
                        NavNextTurnView(next: next, screen: screen, highContrast: highContrast)
                            .glassEffectID("banner.followOn", in: bannerGlassNamespace)
                    }
                    if plan.showsTrip, let tripContext { tripLeg(tripContext, screen) }
                }
            }
            if plan.showsStreet { street(moment.readout.roadName, screen).padding(.top, 8) }
            if plan.showsBadge { badge(moment.badges, screen).padding(.top, 8) }
            if plan.showsNowPlaying {
                NowPlayingMiniBar(
                    service: nowPlaying, textScale: DisplayModeService.shared.textScale, highContrast: highContrast
                )
                .padding(.top, 8)
            }

            GeometryReader { space in
                let height = Double(space.size.height)
                let shape = NavLayout.controls(
                    height: height, button: screen.buttonSize, isFreeLook: moment.isFreeLook
                )
                controls(shape, isFreeLook: moment.isFreeLook, screen)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                if NavLayout.fitsWeather(shape, height: height, isFreeLook: moment.isFreeLook, on: screen) {
                    weather(screen)
                }
            }
            .frame(minHeight: screen.buttonSize + (moment.isFreeLook ? NavLayout.pillHeight + 8 : 0))
            .padding(.vertical, NavLayout.controlGap / 2)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(navScreenSpace)).maxY } action: { top in
                onCover(MapCover(bottom: max(0, CGFloat(screen.height) - top)))
            }

            if let ahead = moment.ahead, let card = moment.aheadCard {
                aheadCard(ahead, card, screen).padding(.bottom, 8)
            }
            if let suggestion = moment.suggestion {
                rerouteCard(suggestion)
                    .padding(.horizontal, -16)
                    .padding(.bottom, 8)
            }
            bottomBar(moment, screen)
                .padding(.horizontal, -16)
                .overlay(alignment: .top) { toastView(screen) }
        }
        .padding(.top, screen.top)
        .padding(.horizontal, 16)
        .coordinateSpace(.named(navScreenSpace))
    }

    // MARK: - Landscape

    /// Two columns that cannot overlap: guidance and arrival leading, cards and place names trailing.
    private func landscape(_ moment: Moment, _ plan: NavPlan, _ screen: NavScreen) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: NavLayout.gap) {
                banner(moment, plan, screen)
                if plan.showsNext, let next = moment.banner.next {
                    NavNextTurnView(next: next, screen: screen, highContrast: highContrast)
                }
                Spacer(minLength: 0)
                controls(.row, isFreeLook: false, screen)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(navScreenSpace)).minY } action: { top in
                        onCover(.besideDrive(on: screen, controlsTop: top))
                    }
                bottomBar(moment, screen)
                    .overlay(alignment: .top) { toastView(screen) }
            }
            .frame(width: screen.bannerWidth)

            VStack(alignment: .trailing, spacing: 8) {
                if plan.showsNextAside, let next = moment.banner.next {
                    NavNextTurnView(next: next, screen: screen, highContrast: highContrast)
                }
                if plan.showsTrip, let tripContext { tripLeg(tripContext, screen) }
                if plan.showsBadge { badge(moment.badges, screen) }
                if plan.showsWeather { weather(screen) }
                if plan.showsNowPlaying {
                    NowPlayingMiniBar(
                        service: nowPlaying, compact: true, textScale: DisplayModeService.shared.textScale,
                        highContrast: highContrast
                    )
                }
                Spacer(minLength: 0)
                if moment.isFreeLook { recenterPill(screen).padding(.trailing, 56) }
                if let ahead = moment.ahead, let card = moment.aheadCard { aheadCard(ahead, card, screen) }
                if let suggestion = moment.suggestion {
                    rerouteCard(suggestion).padding(.horizontal, -16)
                }
                if plan.showsStreet {
                    street(moment.readout.roadName, screen).frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: 380)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.top, screen.top)
        .padding(.bottom, screen.bottom)
        .padding(.leading, screen.leading)
        .padding(.trailing, screen.trailing)
        .coordinateSpace(.named(navScreenSpace))
    }

    // MARK: - Banners

    private func banner(_ moment: Moment, _ plan: NavPlan, _ screen: NavScreen) -> some View {
        NavBannerView(
            banner: moment.banner, screen: screen, titleLines: plan.titleLines, showsToward: plan.showsToward,
            highContrast: highContrast, hasArrived: moment.readout.hasArrived
        )
        .glassEffectID("banner.top", in: bannerGlassNamespace)
    }

    private func tripLeg(_ trip: TripNavContext, _ screen: NavScreen) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "point.topleft.down.curvedto.point.bottomright.up.fill")
                .font(.system(size: screen.points(.street), weight: .semibold))
                .foregroundStyle(SteddiTheme.accent)
                .accessibilityHidden(true)
            Text("Stop \(trip.legIndex) of \(trip.totalLegs) · \(trip.nextStopName)")
                .font(SteddiTheme.body(screen.base(.street), highContrast: highContrast).weight(.medium))
            Spacer(minLength: 4)
            if let summary = trip.remainingSummary {
                Text(summary)
                    .font(SteddiTheme.mono(screen.base(.street)))
                    .layoutPriority(1)
            }
        }
        .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
        .legibleOverMap()
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .mapGlassScrim(in: SteddiGlass.mediumShape)
        .steddiGlass(tint: nil, interactive: false, in: SteddiGlass.mediumShape)
        .accessibilityElement(children: .combine)
    }

    private func street(_ name: String, _ screen: NavScreen) -> some View {
        Text(name)
            .font(SteddiTheme.body(screen.base(.street), highContrast: highContrast).weight(.medium))
            .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
            .legibleOverMap()
            .lineLimit(1)
            .truncationMode(.tail)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .mapGlassScrim(in: Capsule())
            .steddiGlass(tint: nil, interactive: false, in: Capsule(), fallbackStrokeOpacity: 0.25)
            .accessibilityLabel("On \(name)")
    }

    private func weather(_ screen: NavScreen) -> some View {
        WeatherChip(textSize: screen.base(.street), highContrast: highContrast)
    }

    private func badge(_ labels: [String], _ screen: NavScreen) -> some View {
        SteddiRoutePrefBadge(
            labels: labels,
            textScale: Double(screen.base(.street)) / NavText.street.base,
            iconScale: min(DisplayModeService.shared.iconScale, 1.5),
            highContrast: highContrast
        )
    }

    // MARK: - Cards

    private func aheadCard(_ ahead: NavAhead, _ card: NavAheadCard, _ screen: NavScreen) -> some View {
        NavAheadCardView(card: card, ahead: ahead, screen: screen, highContrast: highContrast) {
            guard case .camera(let alert) = ahead else { return }
            hiddenCameras.insert(alert.alertID)
            if SpeedCameraService.shared.removeReport(alertID: alert.alertID) {
                show(NavToast(id: nextToastID(), text: "Camera report removed", isFailure: false))
            }
        }
        .id(ahead.id)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func rerouteCard(_ suggestion: NavigationStateManager.RerouteSuggestionSnapshot) -> some View {
        RerouteCardView(
            suggestion: suggestion, navState: navState, onSwitch: onSwitchRoute
        )
        .id(suggestion.routeID)
    }

    // MARK: - Round buttons

    @ViewBuilder
    private func controls(_ shape: NavControlsShape, isFreeLook: Bool, _ screen: NavScreen) -> some View {
        switch shape {
        case .column:
            HStack(alignment: .bottom, spacing: 0) {
                if isFreeLook { recenterPill(screen).padding(.leading, 56) }
                Spacer(minLength: 0)
                buttonGroup(screen) {
                    VStack(spacing: NavLayout.controlGap) {
                        emergencyButton(screen.buttonSize)
                        compass(screen.buttonSize)
                        voiceButton(screen.buttonSize)
                        viewButton(screen.buttonSize)
                        reportButton(screen.buttonSize)
                    }
                }
            }
        case .grid:
            VStack(alignment: .trailing, spacing: 8) {
                if isFreeLook { recenterPill(screen) }
                buttonGroup(screen) {
                    VStack(alignment: .trailing, spacing: NavLayout.controlGap) {
                        HStack(spacing: NavLayout.controlGap) {
                            emergencyButton(screen.buttonSize)
                            compass(screen.buttonSize)
                            voiceButton(screen.buttonSize)
                        }
                        HStack(spacing: NavLayout.controlGap) {
                            viewButton(screen.buttonSize)
                            reportButton(screen.buttonSize)
                        }
                    }
                }
            }
        case .row:
            VStack(alignment: .trailing, spacing: 8) {
                if isFreeLook { recenterPill(screen) }
                buttonGroup(screen) {
                    HStack(spacing: NavLayout.controlGap) {
                        emergencyButton(screen.rowButtonSize)
                        compass(screen.rowButtonSize)
                        voiceButton(screen.rowButtonSize)
                        viewButton(screen.rowButtonSize)
                        reportButton(screen.rowButtonSize)
                    }
                }
            }
        }
    }

    private func buttonGroup<Content: View>(_ screen: NavScreen, @ViewBuilder content: () -> Content) -> some View {
        GlassEffectContainer(spacing: 14, content: content)
            .scaleEffect(floatingButtonsAppeared ? 1 : 0.6)
            .opacity(floatingButtonsAppeared ? 1 : 0)
    }

    private static let compassWords = [
        "North", "Northeast", "East", "Southeast", "South", "Southwest", "West", "Northwest"
    ]

    /// Beside the compass, which does nothing when tapped, so a miss on another button does not land here.
    private func emergencyButton(_ size: Double) -> some View {
        roundButton("sos", tint: SteddiTheme.warmRedText, id: "nav.emergency", size) {
            showReportSheet = false
            // Sideways a sheet covers the whole screen, so there is no turn card to keep in view.
            emergency.open(speed: verticalSizeClass == .compact ? nil : engine.currentSpeedMph / 2.23694)
        }
        .accessibilityLabel("Emergency")
        .accessibilityHint(DriveEmergencyScreen.buttonHint)
    }

    /// A small label, not a circle like the buttons around it, because it only shows the heading.
    private func compass(_ size: Double) -> some View {
        Text(compassSector.map { NavDisplay.compassLetters[$0] } ?? "–")
            .font(.system(size: size * 0.34, weight: .heavy, design: .rounded))
            .foregroundStyle(SteddiTheme.textPrimary.opacity(compassSector == nil ? 0.35 : 1))
            .legibleOverMap()
            .lineLimit(1)
            .padding(.horizontal, size * 0.12)
            .padding(.vertical, size * 0.08)
            .mapGlassScrim(in: Capsule())
            .steddiGlass(tint: nil, interactive: false, in: Capsule(), fallbackStrokeOpacity: 0.25)
            .glassEffectID("nav.compass", in: navGlassNamespace)
            .frame(width: size, height: size)
            .accessibilityLabel("Heading")
            .accessibilityValue(compassSector.map { Self.compassWords[$0] } ?? "Unavailable")
    }

    private func voiceButton(_ size: Double) -> some View {
        roundButton(
            isVoiceOn ? "speaker.wave.2.fill" : "speaker.slash.fill", tint: toggleTint(isVoiceOn), id: "nav.voice", size
        ) {
            isVoiceOn.toggle()
            VoiceGuidanceService.shared.enabled = isVoiceOn
            HapticService.shared.fire(.uiToggle)
        }
        .accessibilityLabel("Voice guidance")
        .accessibilityValue(isVoiceOn ? "On" : "Off")
    }

    private func viewButton(_ size: Double) -> some View {
        roundButton(is3DView ? "cube" : "square", tint: toggleTint(is3DView), id: "nav.view", size) {
            is3DView.toggle()
            onToggleView(is3DView)
            HapticService.shared.fire(.uiToggle)
        }
        .accessibilityLabel("Map perspective")
        .accessibilityValue(is3DView ? "3D" : "2D")
        .accessibilityHint("Switches between a 3D and overhead 2D map")
    }

    private func reportButton(_ size: Double) -> some View {
        roundButton("exclamationmark.bubble.fill", tint: toggleTint(false), id: "nav.report", size) {
            reportSpot = ReportSpot(engine: engine)
            showReportSheet = true
        }
        .accessibilityLabel("Report")
        .accessibilityHint("Report a camera or speed trap here")
    }

    private func toggleTint(_ isOn: Bool) -> Color {
        isOn ? SteddiTheme.accent : SteddiTheme.textSecondary(highContrast: highContrast)
    }

    private func roundButton(
        _ symbol: String, tint: Color, id: String, _ size: Double, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.4, weight: .medium))
                .foregroundStyle(tint)
                .legibleOverMap()
                .frame(width: size, height: size)
                .contentShape(Circle())
                .mapGlassScrim(in: .circle)
                .steddiGlass(tint: nil, interactive: true, in: .circle)
        }
        .buttonStyle(.steddiPress)
        .glassEffectID(id, in: navGlassNamespace)
    }

    private func recenterPill(_ screen: NavScreen) -> some View {
        Button { mapState.recenter() } label: {
            Label("Recenter", systemImage: "location.fill")
                .font(SteddiTheme.body(screen.base(.card), highContrast: highContrast).weight(.semibold))
                .foregroundStyle(SteddiTheme.textPrimary)
                .legibleOverMap()
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 16)
                .frame(height: NavLayout.pillHeight)
                .contentShape(Capsule())
                .mapGlassScrim(in: Capsule())
                .steddiGlass(tint: nil, interactive: true, in: Capsule(), fallbackStrokeOpacity: 0.25)
        }
        .buttonStyle(.steddiPress)
        .accessibilityLabel("Recenter map")
    }

    // MARK: - Bottom bar

    private func bottomBar(_ moment: Moment, _ screen: NavScreen) -> some View {
        HStack(alignment: .center, spacing: 10) {
            NavSpeedometer(
                readout: moment.readout, gps: gps, size: screen.speedometer, highContrast: highContrast
            )
            Group {
                if moment.isDone {
                    Text("Drive finished")
                        .font(SteddiTheme.body(screen.base(.card), highContrast: highContrast).weight(.medium))
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .legibleOverMap()
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                } else if moment.readout.hasArrived {
                    Color.clear.frame(height: 1)
                } else {
                    tripSummary(NavDisplay.trip(moment.readout), screen)
                        .opacity(moment.readout.isTimeOld ? 0.6 : 1)
                }
            }
            .frame(maxWidth: .infinity)
            NavEndButton(
                hasArrived: moment.isDone,
                fontSize: screen.points(.button),
                horizontalPadding: screen.isLandscape ? 14 : 16,
                onEnd: onEndNavigation
            )
        }
        .padding(.horizontal, screen.isLandscape ? 12 : 16)
        .padding(.top, screen.isLandscape ? 10 : 12)
        .padding(.bottom, screen.isLandscape ? 10 : screen.bottom)
        .mapGlassScrim(in: barShape(screen))
        .steddiGlass(tint: nil, interactive: false, in: barShape(screen), fallbackStrokeOpacity: 0.08)
    }

    private func barShape(_ screen: NavScreen) -> UnevenRoundedRectangle {
        let lower: CGFloat = screen.isLandscape ? SteddiTheme.radiusMedium : 0
        let upper: CGFloat = screen.isLandscape ? SteddiTheme.radiusMedium : SteddiTheme.radiusLarge
        return UnevenRoundedRectangle(
            topLeadingRadius: upper, bottomLeadingRadius: lower, bottomTrailingRadius: lower, topTrailingRadius: upper
        )
    }

    private func tripSummary(_ trip: NavTrip, _ screen: NavScreen) -> some View {
        VStack(spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(trip.value)
                    .font(SteddiTheme.mono(screen.base(.eta)))
                    .foregroundStyle(SteddiTheme.textPrimary)
                Text(trip.unit)
                    .font(SteddiTheme.body(screen.base(.trip), highContrast: highContrast))
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    tripDetail(trip.arrival, isStrong: true, screen)
                    tripDetail(trip.distance, isStrong: false, screen)
                }
                .fixedSize()
                VStack(spacing: 0) {
                    tripDetail(trip.arrival, isStrong: true, screen)
                    tripDetail(trip.distance, isStrong: false, screen)
                }
            }
        }
        .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
        .legibleOverMap()
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .opacity(gps.isStale ? 0.6 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(trip.spoken)
    }

    @ViewBuilder
    private func tripDetail(_ text: String, isStrong: Bool, _ screen: NavScreen) -> some View {
        if !text.isEmpty {
            Text(text)
                .font(SteddiTheme.mono(screen.base(.trip)).weight(isStrong ? .bold : .medium))
                .foregroundStyle(
                    isStrong ? SteddiTheme.textPrimary : SteddiTheme.textSecondary(highContrast: highContrast)
                )
        }
    }

    // MARK: - Reports

    private func report(_ choice: NavReportChoice) {
        showReportSheet = false
        let spot = ReportSpot.resolve(opened: reportSpot, now: ReportSpot(engine: engine))
        reportSpot = nil
        if let spot {
            switch choice {
            case .camera(let kind):
                onReportCameraHeading?(kind, spot.coordinate, spot.heading)
            }
        }
        show(NavToast.reported(choice.label, hasSpot: spot != nil, id: nextToastID()))
    }

    private func nextToastID() -> Int {
        toastCount += 1
        return toastCount
    }

    private func show(_ new: NavToast) {
        withAnimation(TransitionKit.quickFade) { toast = new }
        UIAccessibility.post(notification: .announcement, argument: new.text)
    }

    /// Sits just above the bottom bar, never over the next turn.
    @ViewBuilder
    private func toastView(_ screen: NavScreen) -> some View {
        if let toast {
            Label(toast.text, systemImage: toast.symbol)
                .font(SteddiTheme.body(screen.base(.card), highContrast: highContrast).weight(.medium))
                .foregroundStyle(SteddiTheme.textPrimary)
                .legibleOverMap()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 18)
                .padding(.vertical, 11)
                .mapGlassScrim(in: Capsule())
                .steddiGlass(tint: nil, interactive: false, in: Capsule(), fallbackStrokeOpacity: 0.3)
                .alignmentGuide(.top) { $0[.bottom] + 8 }
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }
}

extension SpeedCameraService {
    /// Takes back one of the driver's own reports. False when the alert is a mapped camera or already gone.
    func removeReport(alertID: String) -> Bool {
        guard let id = NavDisplay.reportID(alertID: alertID),
              let report = fetchActiveReports().first(where: { $0.id == id }) else { return false }
        dismissReport(report)
        return true
    }
}

// MARK: - Legible over the map

extension View {
    /// Soft shadow that separates a light readout on glass from the map behind it. Dark words need none.
    func legibleOverMap(isAlwaysLight: Bool = false) -> some View {
        modifier(LegibleOverMap(isAlwaysLight: isAlwaysLight))
    }

    /// A scrim under the glass so readouts hold against any map. Apply just before `steddiGlass`, same shape.
    func mapGlassScrim(in shape: some Shape) -> some View {
        modifier(MapGlassScrimModifier(shape: shape))
    }
}

private struct LegibleOverMap: ViewModifier {
    let isAlwaysLight: Bool
    @Environment(\.glassRevision) private var glassRevision

    func body(content: Content) -> some View {
        let _ = glassRevision
        let isLight = isAlwaysLight || SteddiTheme.prefersDarkChrome
        content.shadow(color: .black.opacity(isLight ? 0.25 : 0), radius: 1.5, y: 0.5)
    }
}

private struct MapGlassScrimModifier<ClipShape: Shape>: ViewModifier {
    let shape: ClipShape
    @Environment(\.glassRevision) private var glassRevision

    @ViewBuilder
    func body(content: Content) -> some View {
        let _ = glassRevision
        content.background {
            if SteddiGlass.isAvailable {
                shape.fill(
                    SteddiTheme.mapGlassScrimFill
                        .opacity(SteddiTheme.mapGlassScrimOpacity(highContrast: DisplayModeService.shared.useHighContrast))
                )
            }
        }
    }
}

// MARK: - Trip Nav Context

struct TripNavContext: Equatable {
    let tripName: String
    let legIndex: Int        // 1-based
    let totalLegs: Int
    let nextStopName: String
    /// Remaining time and stops across all legs, e.g. "1h 45m · 3 more stops"
    let remainingSummary: String?
}
