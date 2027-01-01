import SwiftUI
import CoreLocation

/// The phone while CarPlay shows the map: the next turn, the turns after it, arrival, speed, Emergency and End.
struct PhoneCompanionView: View {
    @Environment(NavigationStateManager.self) private var navState
    @Environment(DriveSession.self) private var session: DriveSession?
    @Environment(LocationService.self) private var location: LocationService?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage("steddi.units") private var units: String = MeasurementUnit.miles.rawValue
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue

    @State private var emergency = DriveEmergencyScreen.shared
    @State private var gps = NavGPS.ok
    @State private var weakSignal = WeakSignalNotice()
    @State private var isAskingToEnd = false

    var tripContext: TripNavContext? = nil
    var onSwitchRoute: ((UUID) -> Void)? = nil

    private var engine: NavigationEngine? { session?.drive?.engine ?? navState.activeEngine }
    private var highContrast: Bool { DisplayModeService.shared.useHighContrast }

    private var readout: NavReadout {
        engine.map { NavReadout(engine: $0, session: session?.guidance) } ?? NavReadout(mirror: navState)
    }

    var body: some View {
        let _ = (accentColor, units, dynamicTypeSize)
        let readout = self.readout
        let rows = NavDisplay.upcomingRows(
            engine?.upcomingManeuvers ?? [], instruction: readout.instruction,
            stepDistance: readout.stepDistance, guidance: readout.guidance, hasArrived: readout.hasArrived
        )
        GeometryReader { space in
            let insets = space.safeAreaInsets
            // `NavScreen` takes the whole screen and keeps clear of the edges itself.
            let screen = NavScreen.live(size: CGSize(
                width: space.size.width + insets.leading + insets.trailing,
                height: space.size.height + insets.top + insets.bottom
            ))
            let banner = self.banner(readout)
            let camera = session?.isParked == true ? nil : engine?.approachingCamera
            let suggestion = readout.hasArrived ? nil : navState.rerouteSuggestion
            let plan = NavLayout.companion(NavContent(
                hasToward: banner.detail != nil, hasNotice: banner.notice != nil, hasTrip: tripContext != nil,
                ahead: camera.map { companionCard($0) }, hasReroute: suggestion != nil
            ), on: screen)
            ZStack(alignment: .bottom) {
                SteddiTheme.surfacePrimary.ignoresSafeArea()

                if screen.isLandscape {
                    HStack(spacing: 12) {
                        VStack(spacing: 10) {
                            header(banner, readout, plan, screen)
                            tripLeg(plan, screen)
                            Spacer(minLength: 0)
                            if !readout.hasArrived || isAskingToEnd { overview(readout, screen) }
                            bottomBar(readout, screen)
                        }
                        VStack(spacing: 0) {
                            turnList(rows, readout, screen)
                            cards(camera, suggestion, plan, screen)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                } else {
                    VStack(spacing: 12) {
                        header(banner, readout, plan, screen)
                        tripLeg(plan, screen)
                        VStack(spacing: 0) {
                            turnList(rows, readout, screen)
                            cards(camera, suggestion, plan, screen)
                        }
                        if !readout.hasArrived || isAskingToEnd { overview(readout, screen) }
                        bottomBar(readout, screen)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 16)
                }
            }
        }
        .preferredColorScheme((ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme)
        .task {
            while !Task.isCancelled {
                let signal = engine.map { NavGPS.current(engine: $0, location: location) } ?? .ok
                let state = weakSignal.state(for: signal, at: Date())
                if gps != state { gps = state }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// The turn list gives up the room, so a card never covers the next turn or the arrival.
    private func cards(
        _ camera: SpeedCameraAlert?, _ suggestion: NavigationStateManager.RerouteSuggestionSnapshot?,
        _ plan: CompanionPlan, _ screen: NavScreen
    ) -> some View {
        VStack(spacing: 0) {
            if plan.showsCamera, let camera {
                NavAheadCardView(
                    card: companionCard(camera), ahead: .camera(camera), screen: screen,
                    highContrast: highContrast, onNotThere: {}
                )
                .padding(.top, 8)
            }
            if let suggestion {
                RerouteCardView(
                    suggestion: suggestion, navState: navState, nameLines: plan.offerNameLines, onSwitch: onSwitchRoute
                )
                .id(suggestion.routeID)
                .padding(.top, 8)
            }
        }
        .animation(TransitionKit.standardEntrance, value: suggestion)
        .frame(maxWidth: 420)
    }

    /// CarPlay is the screen being driven by, so the phone only names the camera.
    private func companionCard(_ alert: SpeedCameraAlert) -> NavAheadCard {
        NavDisplay.cameraCard(alert, hasRerouteCard: true)
    }

    private func banner(_ readout: NavReadout) -> NavBanner {
        NavDisplay.banner(
            readout, gps: gps, destination: session?.drive?.context.destinationName,
            zoneWarning: session?.zoneWarning,
            simplified: DisplayModeService.shared.useSimplifiedInstructions
        )
    }

    private func header(
        _ banner: NavBanner, _ readout: NavReadout, _ plan: CompanionPlan, _ screen: NavScreen
    ) -> some View {
        NavBannerView(
            banner: banner, screen: screen, titleLines: plan.titleLines, showsToward: plan.showsToward,
            highContrast: highContrast, hasArrived: readout.hasArrived
        )
    }

    @ViewBuilder
    private func tripLeg(_ plan: CompanionPlan, _ screen: NavScreen) -> some View {
        if plan.showsTrip, let tripContext {
            HStack(spacing: 8) {
                Text("Stop \(tripContext.legIndex) of \(tripContext.totalLegs)")
                Spacer(minLength: 4)
                if let summary = tripContext.remainingSummary { Text(summary) }
            }
            .font(SteddiTheme.body(screen.base(.street), highContrast: highContrast).weight(.medium))
            .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: - Turn list

    private func turnList(_ rows: [NavUpcomingRow], _ readout: NavReadout, _ screen: NavScreen) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    turnRow(row, isFirst: index == 0, isShaded: !index.isMultiple(of: 2), screen)
                }
                if rows.isEmpty {
                    Text(emptyText(readout))
                        .font(SteddiTheme.body(screen.base(.card), highContrast: highContrast))
                        .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func emptyText(_ readout: NavReadout) -> String {
        if readout.hasArrived { return "No more turns" }
        return readout.guidance == .onRoute ? "Arrival is next" : "Turns appear once you are on a route"
    }

    private func turnRow(_ row: NavUpcomingRow, isFirst: Bool, isShaded: Bool, _ screen: NavScreen) -> some View {
        HStack(spacing: 12) {
            Image(systemName: row.symbol)
                .font(SteddiTheme.text(18, .semibold))
                .foregroundStyle(row.isArrival ? SteddiTheme.textPrimary : isFirst ? SteddiTheme.accent : SteddiTheme.textSecondary)
                .frame(width: 36, height: 36)
                .background(isFirst ? SteddiTheme.accentSubtle : SteddiTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))
            Text(row.distance)
                .font(SteddiTheme.mono(screen.base(.detail)))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(width: 68, alignment: .trailing)
            Text(row.text)
                .font(SteddiTheme.body(screen.base(.detail), highContrast: highContrast))
                .lineLimit(3)
            Spacer(minLength: 0)
        }
        .foregroundStyle(isFirst ? SteddiTheme.textPrimary : SteddiTheme.textSecondary(highContrast: highContrast))
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(isShaded ? SteddiTheme.surfaceSecondary.opacity(0.5) : .clear)
        .overlay(alignment: .leading) {
            if isFirst { Rectangle().fill(SteddiTheme.accent).frame(width: 3) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.distance), \(row.text)")
    }

    // MARK: - Time, distance, arrival

    private func overview(_ readout: NavReadout, _ screen: NavScreen) -> some View {
        let trip = NavDisplay.trip(readout)
        return VStack(spacing: 8) {
            HStack(spacing: 0) {
                stat("\(trip.value) \(trip.unit)", label: "time left", isStrong: true, screen)
                divider
                stat(trip.distance, label: "distance left", isStrong: false, screen)
                divider
                stat(trip.arrival.replacingOccurrences(of: " (", with: "\n("), label: "arrival", isStrong: true, screen)
            }
            .opacity(isAskingToEnd ? 0 : readout.isTimeOld ? 0.6 : 1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(trip.spoken)
            .overlay {
                if isAskingToEnd {
                    Text("Tap again to end")
                        .font(SteddiTheme.body(screen.base(.card), highContrast: highContrast).weight(.semibold))
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .accessibilityHidden(true)
                }
            }
            if !readout.roadName.isEmpty {
                Text(readout.roadName)
                    .font(SteddiTheme.body(screen.base(.street), highContrast: highContrast))
                    .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
                    .lineLimit(1)
                    .accessibilityLabel("On \(readout.roadName)")
            }
        }
        .padding(12)
        .background(SteddiTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusMedium))
    }

    private func stat(_ value: String, label: String, isStrong: Bool, _ screen: NavScreen) -> some View {
        VStack(spacing: 2) {
            Text(value.isEmpty ? "--" : value)
                .font(SteddiTheme.mono(screen.base(.card)).weight(isStrong ? .bold : .medium))
                .foregroundStyle(SteddiTheme.textPrimary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Text(label)
                .font(SteddiTheme.body(12, highContrast: highContrast))
                .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(maxWidth: .infinity)
    }

    private var divider: some View {
        Rectangle()
            .fill(SteddiTheme.textMuted.opacity(0.3))
            .frame(width: 1, height: 30)
    }

    // MARK: - Bottom bar

    private func bottomBar(_ readout: NavReadout, _ screen: NavScreen) -> some View {
        let isDone = readout.hasArrived && session?.phase == .arrived
        return HStack {
            NavSpeedometer(
                readout: readout, gps: gps, size: min(screen.speedometer, 64), highContrast: highContrast,
                hasLargeLimit: true
            )
            Spacer()
            emergencyButton(screen.companionButtonSize)
            Spacer()
            NavEndButton(hasArrived: isDone, fontSize: screen.points(.button), horizontalPadding: 28, isAsking: $isAskingToEnd) {
                _ = session?.end(.userEnded)
            }
        }
        .padding(.vertical, 10)
    }

    private func emergencyButton(_ size: Double) -> some View {
        Button { emergency.open() } label: {
            Image(systemName: "sos")
                .font(.system(size: size * 0.4, weight: .medium))
                .foregroundStyle(SteddiTheme.warmRedText)
                .frame(width: size, height: size)
                .background(SteddiTheme.surfaceElevated, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.steddiPress)
        .accessibilityLabel("Emergency")
        .accessibilityHint(DriveEmergencyScreen.buttonHint)
    }
}

#Preview {
    PhoneCompanionView()
        .environment(NavigationStateManager.shared)
}
