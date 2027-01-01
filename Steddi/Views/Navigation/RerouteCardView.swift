import SwiftUI
import UIKit

struct RerouteCardView: View {
    static let displaySeconds: TimeInterval = 30

    let routeName: String
    let timeSavingsMinutes: Int
    let percentageSavings: Int
    let onSwitch: () -> Void
    /// A real decline: the route stays quiet for a while.
    let onStay: () -> Void
    /// The time ran out, which is not a decline.
    var onAutoDismiss: (() -> Void)? = nil
    /// When the offer itself ends, which can be sooner than 30 seconds after the card is first seen.
    let expiresAt: Date

    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage("steddi.passengerMode") private var isPassengerMode: Bool = false
    @AppStorage("steddi.accessibilityMode") private var isAccessibilityMode: Bool = false
    @Environment(\.glassRevision) private var glassRevision

    @State private var isVisible = true
    @State private var didSpringIn = false
    @State private var now = Date()

    private let ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var glassAvailable: Bool {
        _ = glassRevision
        return SteddiGlass.isAvailable
    }

    /// Contrasts with the tinted card itself; the surface text tokens wash out on it.
    private var onCard: Color { SteddiTheme.rerouteCardForeground(glassAvailable: glassAvailable) }
    /// By day the whole card is the accent, so Switch takes the opposite pairing to stand out from it.
    private var wearsAccent: Bool { glassAvailable && !SteddiTheme.prefersDarkChrome }
    private var highContrast: Bool { DisplayModeService.shared.useHighContrast }

    private var savedTime: String { NavigationAttributes.ContentState.duration(minutes: timeSavingsMinutes) }

    private var secondsRemaining: Int {
        Self.secondsRemaining(until: expiresAt, now: now)
    }

    static func secondsRemaining(until deadline: Date, now: Date) -> Int {
        min(Int(displaySeconds), max(0, Int(deadline.timeIntervalSince(now).rounded(.up))))
    }

    var body: some View {
        let _ = accentColor
        let _ = (isPassengerMode, isAccessibilityMode)
        if isVisible {
            card
                .onAppear {
                    now = Date()
                    withAnimation(TransitionKit.rerouteSpringIn) { didSpringIn = true }
                }
                .onReceive(ticker) { time in
                    guard isVisible else { return }
                    withAnimation(SteddiMotion.resolve(.linear(duration: 1))) { now = time }
                    if Self.secondsRemaining(until: expiresAt, now: time) == 0 {
                        hide()
                        (onAutoDismiss ?? onStay)()
                    }
                }
        }
    }

    private var card: some View {
        let screen = NavScreen.live(size: .zero)
        return VStack(spacing: 10) {
            SteadyLine(color: SteddiTheme.accent, height: 2, comesToRest: true)
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Faster route available")
                        .font(SteddiTheme.body(screen.base(.card), highContrast: highContrast).weight(.semibold))
                    Text("Save about \(savedTime) (\(percentageSavings)%)")
                        .font(SteddiTheme.heading(screen.base(.savings)))
                    if !routeName.isEmpty {
                        Text(routeName)
                            .font(SteddiTheme.body(screen.base(.card), highContrast: highContrast))
                    }
                }
                .foregroundStyle(onCard)
                .legibleOverMap()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                countdownRing(screen)
            }
            HStack(spacing: 12) {
                Button {
                    hide()
                    onStay()
                } label: {
                    buttonLabel("Stay", screen: screen).foregroundStyle(onCard)
                }
                .buttonStyle(.steddiGlass)

                Button {
                    hide()
                    onSwitch()
                } label: {
                    buttonLabel("Switch", screen: screen)
                }
                .buttonStyle(wearsAccent
                    ? SteddiPrimaryButtonStyle(tint: onCard, label: SteddiTheme.accentBrand)
                    : SteddiPrimaryButtonStyle())
            }
        }
        .padding(14)
        .mapGlassScrim(in: SteddiGlass.cardShape)
        .steddiGlass(
            tint: wearsAccent ? SteddiTheme.accentBrand : nil,
            interactive: false,
            in: SteddiGlass.cardShape
        )
        .padding(.horizontal, 16)
        .scaleEffect(didSpringIn ? 1.0 : 0.92)
        .offset(y: didSpringIn ? 0 : 24)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// The size belongs to the label: a button style draws, and takes taps on, only its label.
    private func buttonLabel(_ title: String, screen: NavScreen) -> some View {
        Text(title)
            .font(SteddiTheme.body(screen.base(.button)).weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity, minHeight: NavLayout.rerouteButtonHeight(on: screen))
            .contentShape(Capsule())
    }

    private func countdownRing(_ screen: NavScreen) -> some View {
        let side = screen.points(.card) * 2.4
        return ZStack {
            Circle().stroke(onCard.opacity(0.2), lineWidth: 3)
            Circle()
                .trim(from: 0, to: Double(secondsRemaining) / Self.displaySeconds)
                .stroke(onCard, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(secondsRemaining)")
                .font(SteddiTheme.mono(screen.base(.detail)))
                .foregroundStyle(onCard)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
        }
        .frame(width: side, height: side)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Closes in \(secondsRemaining) \(secondsRemaining == 1 ? "second" : "seconds")")
    }

    private func hide() {
        withAnimation(TransitionKit.standardEntrance) { isVisible = false }
    }
}

extension RerouteCardView {
    init(
        suggestion: NavigationStateManager.RerouteSuggestionSnapshot,
        navState: NavigationStateManager,
        onSwitch: ((UUID) -> Void)?
    ) {
        self.init(
            routeName: suggestion.routeName ?? "",
            timeSavingsMinutes: max(1, Int(suggestion.savingsMinutes.rounded())),
            percentageSavings: Int(suggestion.savingsPercentage * 100),
            onSwitch: {
                onSwitch?(suggestion.routeID)
                navState.rerouteSuggestion = nil
            },
            onStay: { navState.dismissRerouteSuggestion() },
            onAutoDismiss: { navState.expireRerouteSuggestion() },
            expiresAt: navState.suggestionExpiresAt ?? Date()
        )
    }
}

#Preview {
    ZStack(alignment: .bottom) {
        Color.black.ignoresSafeArea()
        RerouteCardView(
            routeName: "Via Canyon Road",
            timeSavingsMinutes: 7,
            percentageSavings: 23,
            onSwitch: {},
            onStay: {},
            expiresAt: Date().addingTimeInterval(RerouteCardView.displaySeconds)
        )
        .padding(.bottom, 40)
    }
}
