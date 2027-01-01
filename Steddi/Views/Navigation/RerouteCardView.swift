import SwiftUI
import UIKit

struct RerouteCardView: View {
    static let displaySeconds: TimeInterval = 30

    /// Nil when the route has no name.
    let routeName: String?
    let timeSavingsMinutes: Int
    let percentageSavings: Int
    var nameLines = 2
    /// The driver took the offer and the way over is being looked up.
    var isSwitching = false
    let onSwitch: () -> Void
    /// A real decline: the route stays quiet for the rest of the drive.
    let onStay: () -> Void
    /// A finger came down on the card, or left it.
    var onTouch: (Bool) -> Void = { _ in }
    /// When the offer itself ends, which can be sooner than 30 seconds after the card is first seen.
    let expiresAt: Date

    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage("steddi.passengerMode") private var isPassengerMode: Bool = false
    @AppStorage("steddi.accessibilityMode") private var isAccessibilityMode: Bool = false
    @Environment(\.glassRevision) private var glassRevision

    @State private var didSpringIn = false
    @State private var now = Date()

    private var glassAvailable: Bool {
        _ = glassRevision
        return SteddiGlass.isAvailable
    }

    /// Contrasts with the tinted card itself; the surface text tokens wash out on it.
    private var onCard: Color { SteddiTheme.rerouteCardForeground(glassAvailable: glassAvailable) }
    /// By day the whole card is the accent, so Switch takes the opposite pairing to stand out from it.
    private var wearsAccent: Bool { glassAvailable && !SteddiTheme.prefersDarkChrome }
    private var highContrast: Bool { DisplayModeService.shared.useHighContrast }

    private var secondsRemaining: Int {
        Self.secondsRemaining(until: expiresAt, now: now)
    }

    static func secondsRemaining(until deadline: Date, now: Date) -> Int {
        min(Int(displaySeconds), max(0, Int(deadline.timeIntervalSince(now).rounded(.up))))
    }

    var body: some View {
        let _ = accentColor
        let _ = (isPassengerMode, isAccessibilityMode)
        card
            .onAppear {
                now = Date()
                withAnimation(TransitionKit.rerouteSpringIn) { didSpringIn = true }
            }
            .task(id: isSwitching) {
                while !isSwitching {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    withAnimation(SteddiMotion.resolve(.linear(duration: 1))) { now = Date() }
                }
            }
    }

    private var saving: String {
        NavigationAttributes.ContentState.duration(minutes: timeSavingsMinutes)
    }

    private var spoken: String {
        ["Faster route available", routeName, "Saves about \(saving), \(percentageSavings) percent"]
            .compactMap { $0 }.joined(separator: ". ")
    }

    static func closing(in seconds: Int) -> String {
        "Closes in \(seconds == 1 ? "1 second" : "\(seconds) seconds"). Your route stays the same."
    }

    private var card: some View {
        let screen = NavScreen.live(size: .zero)
        return VStack(spacing: 10) {
            SteadyLine(color: SteddiTheme.accent, height: 2, comesToRest: true)
                .scaleEffect(x: CGFloat(Double(secondsRemaining) / Self.displaySeconds), anchor: .leading)
                .accessibilityHidden(true)
            words(screen)
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(onCard)
                .legibleOverMap()
                .minimumScaleFactor(0.8)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken)
                .accessibilityValue(isSwitching ? "Switching" : Self.closing(in: secondsRemaining))
            HStack(spacing: 12) {
                Button {
                    HapticService.shared.fire(.uiToggle)
                    onStay()
                } label: {
                    buttonLabel("Stay", screen: screen).foregroundStyle(onCard)
                }
                .buttonStyle(.steddiGlass)

                Button {
                    HapticService.shared.fire(.uiToggle)
                    onSwitch()
                } label: {
                    buttonLabel(isSwitching ? "Switching" : "Switch", screen: screen)
                }
                .buttonStyle(wearsAccent
                    ? SteddiPrimaryButtonStyle(tint: onCard, label: SteddiTheme.accentBrand)
                    : SteddiPrimaryButtonStyle())
                .disabled(isSwitching)
            }
        }
        .padding(14)
        .mapGlassScrim(in: SteddiGlass.cardShape)
        .steddiGlass(
            tint: wearsAccent ? SteddiTheme.accentBrand : nil,
            interactive: false,
            in: SteddiGlass.cardShape
        )
        .ignoresEarlyTouches()
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in onTouch(true) }
                .onEnded { _ in onTouch(false) }
        )
        .scaleEffect(didSpringIn ? 1.0 : 0.92)
        .offset(y: didSpringIn ? 0 : 24)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    @ViewBuilder
    private func words(_ screen: NavScreen) -> some View {
        let detail = SteddiTheme.body(screen.base(.card), highContrast: highContrast)
        if let routeName {
            VStack(alignment: .leading, spacing: 2) {
                Text(routeName)
                    .font(SteddiTheme.heading(screen.base(.savings)))
                    .lineLimit(nameLines)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Save about \(saving) (\(percentageSavings)%)")
                    .font(detail.weight(.semibold))
                    .lineLimit(1)
            }
        } else {
            Text("Faster route, saves about \(saving)")
                .font(detail.weight(.semibold))
                .lineLimit(2)
        }
    }

    /// The size belongs to the label: a button style draws, and takes taps on, only its label.
    private func buttonLabel(_ title: String, screen: NavScreen) -> some View {
        Text(title)
            .font(SteddiTheme.body(screen.base(.button)).weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: NavLayout.rerouteButtonHeight(on: screen))
            .contentShape(Capsule())
    }
}

extension RerouteCardView {
    init(
        suggestion: NavigationStateManager.RerouteSuggestionSnapshot,
        navState: NavigationStateManager,
        nameLines: Int = 2,
        onSwitch: ((UUID) -> Void)?
    ) {
        self.init(
            routeName: suggestion.roadName,
            timeSavingsMinutes: max(1, Int(suggestion.savingsMinutes.rounded())),
            percentageSavings: Int(suggestion.savingsPercentage * 100),
            nameLines: nameLines,
            isSwitching: navState.switchingRouteID == suggestion.routeID,
            onSwitch: { onSwitch?(suggestion.routeID) },
            onStay: { navState.dismissRerouteSuggestion() },
            onTouch: { navState.offerTouched($0) },
            expiresAt: navState.suggestionExpiresAt ?? Date()
        )
    }
}

// MARK: - Cards and touches

/// A card that arrives under a thumb on its way to a button must not take that tap.
private struct EarlyTouchGuard: ViewModifier {
    static let seconds = 0.6
    @State private var isSettled = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if !isSettled {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {}
                        .accessibilityHidden(true)
                }
            }
            .task {
                try? await Task.sleep(for: .seconds(Self.seconds))
                isSettled = true
            }
    }
}

extension View {
    func ignoresEarlyTouches() -> some View { modifier(EarlyTouchGuard()) }
}

/// Stands where a card was while it slides away, so a late tap reaches nothing under it.
struct LeavingCardShield: View {
    let isCardUp: Bool
    @State private var isUp = false

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture {}
            .allowsHitTesting(isUp)
            .accessibilityHidden(true)
            .onChange(of: isCardUp) { _, isShown in isUp = !isShown }
            .task(id: isUp) {
                guard isUp else { return }
                try? await Task.sleep(for: .seconds(TransitionKit.durationStandard))
                isUp = false
            }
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
        .padding(.horizontal, 16)
        .padding(.bottom, 40)
    }
}
