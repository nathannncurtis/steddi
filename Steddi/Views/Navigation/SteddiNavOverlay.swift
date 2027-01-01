import SwiftUI
import CoreLocation
import UIKit

private let navScreenSpace = "nav.screen"

/// The driving screen's controls and readouts, drawn over the map.
/// What each piece says is decided in `NavDisplay`, what fits in `NavLayout`.
struct SteddiNavOverlay: View {
    let engine: NavigationEngine
    let onEndNavigation: () -> Void
    @Binding var is3DView: Bool
    var onSwitchRoute: ((UUID) -> Void)? = nil
    /// The heading is the one the car had when Report was opened. Returns the saved report's alert id.
    var onReportCameraHeading: ((CameraReportKind, CLLocationCoordinate2D, Double?) -> String?)? = nil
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
    @State private var gps = NavGPS.ok
    @State private var weakSignal = WeakSignalNotice()
    /// The report just made, while it can still be taken back.
    @State private var savedReport: SpeedCameraAlert?
    @State private var isAskingToEnd = false
    /// What the line under the sign said a moment ago.
    @State private var lastFollowOn = ""
    /// The turn whose line moved beside the sign, sideways.
    @State private var turnAside: String?
    @State private var compassSector: Int?
    @State private var emergency = DriveEmergencyScreen.shared
    @State private var showReportSheet = false
    @State private var reportSpot: ReportSpot?
    @State private var toast: NavToast?
    @State private var toastCount = 0
    private static let driveStartSeconds = 10.0
    @State private var hiddenCameras: Set<String> = []
    @State private var floatingButtonsAppeared = false
    @State private var barTop: CGFloat = 0

    @GestureState private var isTouchingMusic = false

    private static let quietFadeSeconds = 0.35
    private static let savedReportSeconds: TimeInterval = 6

    @Namespace private var navGlassNamespace
    @Namespace private var bannerGlassNamespace

    private var highContrast: Bool { DisplayModeService.shared.useHighContrast }
    private var hasLargeText: Bool { dynamicTypeSize >= .xxxLarge }

    private struct SavedReportClock: Equatable {
        let id: String?
        let isShown: Bool
    }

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
        /// Shortly before a turn only the turn, the speed and real warnings stay.
        var isQuiet: Bool
        /// A trip stop is not the end of the drive.
        var isDone: Bool
        var signChange: NavSignChange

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
                saved: savedReport, hasArrived: readout.hasArrived, isParked: session?.isParked == true
            ),
            suggestion: readout.hasArrived ? nil : navState.rerouteSuggestion,
            isFreeLook: mapState.isFreeLook,
            hasNowPlaying: showNowPlayingBar && nowPlaying.hasNowPlaying && !SongCardService.shared.isExpecting,
            hasWeather: WeatherKitService.shared.getCachedCondition()?.symbol != nil,
            badges: RoutePreferences.resolve(commute: commute)
                .labels(for: session?.drive?.plan, lacksLiveTraffic: session?.lacksLiveTraffic == true),
            isQuiet: engine.isNearTurn,
            isDone: readout.hasArrived && session?.phase == .arrived,
            signChange: NavSignChange.to(readout, lastFollowOn: lastFollowOn)
        )
    }

    private func content(_ moment: Moment, _ screen: NavScreen) -> NavContent {
        let banner = moment.banner
        let title = NavDisplay.fitted(
            banner.title, road: banner.road, perLine: screen.titleCharacters, maxLines: screen.titleLines
        )
        return NavContent(
            titleLines: min(screen.titleLines, NavDisplay.lineCount(title, perLine: screen.titleCharacters)),
            hasToward: banner.detail != nil,
            hasNotice: banner.notice != nil,
            hasNext: banner.next != nil,
            nextStaysAside: turnAside != nil && turnAside == moment.readout.followOn,
            hasTrip: tripContext != nil,
            hasStreet: !moment.readout.roadName.isEmpty
                && !NavDisplay.names(moment.readout.roadName, in: banner.title),
            hasBadge: !moment.badges.isEmpty,
            hasNowPlaying: moment.hasNowPlaying,
            hasWeather: moment.hasWeather,
            ahead: moment.aheadCard,
            hasReroute: moment.suggestion != nil,
            isFreeLook: moment.isFreeLook
        )
    }

    var body: some View {
        let _ = (accentColor, units, dynamicTypeSize)
        let _ = (isPassengerMode, isAccessibilityMode)
        let moment = currentMoment()
        GeometryReader { space in
            let screen = NavScreen.live(size: space.size)
            let content = self.content(moment, screen)
            let plan = NavLayout.plan(content, on: screen)
            Group {
                if screen.isLandscape {
                    landscape(moment, plan, screen)
                } else {
                    portrait(moment, content, plan, screen)
                }
            }
            .animation(TransitionKit.standardEntrance, value: moment.ahead?.id)
            .animation(TransitionKit.standardEntrance, value: moment.suggestion)
            .animation(.easeInOut(duration: Self.quietFadeSeconds), value: moment.isQuiet)
            .animation(.easeInOut(duration: Self.quietFadeSeconds), value: isTouchingMusic)
            .animation(moment.signChange.animation, value: moment.banner.turnKey)
            .onChange(of: plan.showsNextAside ? moment.readout.followOn : nil) { _, turn in
                if let turn { turnAside = turn }
            }
        }
        .task(id: moment.readout.followOn) {
            // Kept until the sign has finished changing.
            let followOn = moment.readout.followOn
            try? await Task.sleep(for: .seconds(NavSignChange.riseSeconds + 0.15))
            if !Task.isCancelled { lastFollowOn = followOn }
        }
        .task(id: SavedReportClock(id: savedReport?.alertID, isShown: moment.ahead.map(\.isSaved) == true
            && moment.aheadCard?.canDismiss == true)) {
            guard savedReport != nil, moment.ahead.map(\.isSaved) == true, moment.aheadCard?.canDismiss == true else { return }
            try? await Task.sleep(for: .seconds(Self.savedReportSeconds))
            if !Task.isCancelled { savedReport = nil }
        }
        .sheet(isPresented: $showReportSheet) {
            NavReportSheet(
                hasLargeText: hasLargeText,
                highContrast: highContrast,
                onChoose: report,
                onCancel: { showReportSheet = false }
            )
            .presentationDetents(hasLargeText ? [.medium, .large] : [.height(NavReportSheet.rowHeight), .large])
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
        .onChange(of: navState.carHasMap) { _, hasMap in
            if hasMap { showReportSheet = false }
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
            let state = weakSignal.state(for: NavGPS.current(engine: engine, location: location), at: Date())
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

    private func portrait(_ moment: Moment, _ content: NavContent, _ plan: NavPlan, _ screen: NavScreen) -> some View {
        let card = CGFloat(NavLayout.rerouteCover(content, plan, on: screen))
        return VStack(spacing: 0) {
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
            if plan.showsStreet {
                street(moment.readout.roadName, screen).stepsAside(moment.isQuiet).padding(.top, 8)
            }
            if plan.showsBadge { badge(moment, screen).padding(.top, 8) }
            if plan.showsNowPlaying {
                NowPlayingMiniBar(
                    service: nowPlaying, textScale: DisplayModeService.shared.textScale, highContrast: highContrast
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0).updating($isTouchingMusic) { _, isTouching, _ in isTouching = true }
                )
                .stepsAside(moment.isQuiet && !isTouchingMusic)
                .padding(.top, 8)
            }

            GeometryReader { space in
                let cards = NavLayout.cardsHeight(content, nameLines: plan.rerouteNameLines, on: screen)
                    + (moment.isFreeLook ? NavLayout.pillHeight + 8 : 0)
                let lift = plan.buttons == .column ? 0 : NavLayout.buttonsHeight(plan.buttons, on: screen) + 8
                if NavLayout.fitsWeather(plan.buttons, height: Double(space.size.height), taken: cards, on: screen) {
                    weather(screen)
                }
                controls(plan.buttons, screen)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                cardStack(moment, plan, screen)
                    .frame(width: NavLayout.cardWidth(beside: plan.buttons, on: screen), alignment: .leading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(.bottom, lift)
            }
            .padding(.vertical, NavLayout.controlGap / 2)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(navScreenSpace)).maxY } action: { top in
                barTop = max(0, CGFloat(screen.height) - top)
                onCover(MapCover(bottom: barTop, card: card))
            }
            .onChange(of: card) { _, card in onCover(MapCover(bottom: barTop, card: card)) }

            bottomBar(moment, screen)
                .padding(.horizontal, -16)
        }
        .padding(.top, screen.top)
        .padding(.horizontal, 16)
        .coordinateSpace(.named(navScreenSpace))
    }

    /// Beside or above the round buttons, which stay where they are while cards come and go.
    private func cardStack(_ moment: Moment, _ plan: NavPlan, _ screen: NavScreen) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            toastView(screen).frame(maxWidth: .infinity)
            if let ahead = moment.ahead, let card = moment.aheadCard { aheadCard(ahead, card, screen) }
            if let suggestion = moment.suggestion { rerouteCard(suggestion, plan) }
            if moment.isFreeLook { recenterPill(screen) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            LeavingCardShield(isCardUp: moment.suggestion != nil)
                .frame(height: NavLayout.cardsHeight(NavContent(hasReroute: true), on: screen))
        }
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
                controls(.row, screen)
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
                if plan.showsBadge { badge(moment, screen) }
                if plan.showsWeather { weather(screen) }
                if plan.showsNowPlaying {
                    NowPlayingMiniBar(
                        service: nowPlaying, compact: true, textScale: DisplayModeService.shared.textScale,
                        highContrast: highContrast
                    )
                    .stepsAside(moment.isQuiet)
                }
                Spacer(minLength: 0)
                if moment.isFreeLook { recenterPill(screen).padding(.trailing, 56) }
                if let ahead = moment.ahead, let card = moment.aheadCard { aheadCard(ahead, card, screen) }
                if let suggestion = moment.suggestion {
                    rerouteCard(suggestion, plan)
                }
                if plan.showsStreet {
                    street(moment.readout.roadName, screen)
                        .stepsAside(moment.isQuiet)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: NavLayout.sideColumnWidth)
            .overlay(alignment: .bottom) {
                LeavingCardShield(isCardUp: moment.suggestion != nil)
                    .frame(height: NavLayout.cardsHeight(NavContent(hasReroute: true), on: screen))
            }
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
            highContrast: highContrast, hasArrived: moment.readout.hasArrived, change: moment.signChange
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

    /// Near a turn only the missing live traffic is still worth reading.
    private func badge(_ moment: Moment, _ screen: NavScreen) -> some View {
        let lasting = moment.badges.filter { $0 == SteddiRoutePrefBadge.noTraffic }
        return ZStack {
            routeBadge(moment.badges, screen).stepsAside(moment.isQuiet && lasting != moment.badges)
            if moment.isQuiet, lasting != moment.badges { routeBadge(lasting, screen) }
        }
    }

    private func routeBadge(_ labels: [String], _ screen: NavScreen) -> some View {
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
            switch ahead {
            case .condition:
                return
            case .camera(let alert):
                hiddenCameras.insert(alert.alertID)
                // With weak GPS the car may be at another camera than the one on the card.
                if engine.isGPSWeak { return }
                removeReports(alert)
            case .saved(let alert):
                savedReport = nil
                removeReports(alert)
            }
        }
        .id(ahead.id)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func removeReports(_ alert: SpeedCameraAlert) {
        let removed = alert.allIDs.filter { SpeedCameraService.shared.removeReport(alertID: $0) }
        if !removed.isEmpty { show(NavToast(id: nextToastID(), text: "Report removed", isFailure: false)) }
    }

    private func rerouteCard(
        _ suggestion: NavigationStateManager.RerouteSuggestionSnapshot, _ plan: NavPlan
    ) -> some View {
        RerouteCardView(
            suggestion: suggestion, navState: navState, nameLines: plan.rerouteNameLines, onSwitch: onSwitchRoute
        )
        .id(suggestion.routeID)
    }

    // MARK: - Round buttons

    @ViewBuilder
    private func controls(_ shape: NavControlsShape, _ screen: NavScreen) -> some View {
        switch shape {
        case .column:
            buttonGroup(screen) {
                VStack(spacing: NavLayout.controlGap) {
                    emergencyButton(screen.buttonSize)
                    compass(screen.buttonSize)
                    voiceButton(screen.buttonSize)
                    viewButton(screen.buttonSize)
                    reportButton(screen.buttonSize)
                }
            }
        case .grid:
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
        case .row:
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
                readout: moment.readout, gps: gps, size: screen.speedometer, highContrast: highContrast,
                hasLargeLimit: true
            )
            Group {
                if moment.isDone || isAskingToEnd {
                    Text(moment.isDone ? "Drive finished" : "Tap again to end")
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
                isAsking: $isAskingToEnd,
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
            ViewThatFits(in: .horizontal) {
                VStack(spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        minutesLeft(trip, screen)
                        tripDetail(trip.distance, isStrong: false, screen)
                    }
                    tripDetail(trip.arrival, isStrong: true, screen)
                }
                .fixedSize()
                VStack(spacing: 0) {
                    minutesLeft(trip, screen)
                    tripDetail(trip.arrivalHere, isStrong: true, screen)
                    HStack(spacing: 8) {
                        tripDetail(trip.arrivalThere, isStrong: false, screen)
                        tripDetail(trip.distance, isStrong: false, screen)
                    }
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

    private func minutesLeft(_ trip: NavTrip, _ screen: NavScreen) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(trip.value)
                .font(SteddiTheme.mono(screen.base(.eta)))
                .foregroundStyle(SteddiTheme.textPrimary)
            Text(trip.unit)
                .font(SteddiTheme.body(screen.base(.trip), highContrast: highContrast))
        }
    }

    @ViewBuilder
    private func tripDetail(_ text: String, isStrong: Bool, _ screen: NavScreen) -> some View {
        if !text.isEmpty {
            Text(text)
                .font(SteddiTheme.mono(screen.base(isStrong ? .arrival : .trip)).weight(isStrong ? .bold : .medium))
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
        guard case .camera(let kind) = choice else { return }
        guard let spot, let alertID = onReportCameraHeading?(kind, spot.coordinate, spot.heading) else {
            show(NavToast.notSaved(hasSpot: spot != nil, id: nextToastID()))
            return
        }
        savedReport = SpeedCameraAlert(alertID: alertID, kind: kind, coordinate: spot.coordinate, distanceMeters: 0)
        UIAccessibility.post(notification: .announcement, argument: NavDisplay.savedText(kind))
    }

    private func nextToastID() -> Int {
        toastCount += 1
        return toastCount
    }

    private func show(_ new: NavToast) {
        withAnimation(TransitionKit.quickFade) { toast = new }
        UIAccessibility.post(notification: .announcement, argument: new.text)
    }

    /// Above the cards, or sideways just above the bottom bar: never over the next turn.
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
    /// Fades out and keeps its place, so nothing around it moves.
    func stepsAside(_ isAside: Bool) -> some View {
        self.opacity(isAside ? 0 : 1).allowsHitTesting(!isAside).accessibilityHidden(isAside)
    }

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
