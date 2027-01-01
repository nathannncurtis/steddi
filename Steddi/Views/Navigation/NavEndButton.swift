import SwiftUI
import UIKit

/// Ends the drive on the second tap, so a hand steadying the phone cannot.
struct NavEndButton: View {
    let hasArrived: Bool
    var fontSize: CGFloat = 17
    var horizontalPadding: CGFloat = 20
    /// True while the bar beside the button asks for the second tap.
    var isAsking: Binding<Bool> = .constant(false)
    let onEnd: () -> Void

    @State private var confirmation = EndConfirmation()

    var body: some View {
        Group {
            if hasArrived {
                Button(action: tap) { label }.buttonStyle(.steddiPrimary)
            } else if confirmation.armedUntil != nil {
                Button(action: tap) { label }.buttonStyle(.steddiDestructive)
            } else {
                Button(action: tap) { label.foregroundStyle(SteddiTheme.warmRedText) }.buttonStyle(.steddiGlass)
            }
        }
        .accessibilityLabel(hasArrived ? "Done" : confirmation.armedUntil == nil ? "End navigation" : "Confirm end navigation")
        .onChange(of: confirmation.armedUntil != nil && !hasArrived) { _, asks in isAsking.wrappedValue = asks }
        .task(id: confirmation.armedUntil) {
            guard let until = confirmation.armedUntil else { return }
            try? await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            confirmation.disarm()
        }
    }

    private var label: some View {
        Text(confirmation.label(hasArrived: hasArrived))
            .font(.system(size: fontSize, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            // Room for "Done" and "End?", so the button keeps its size when the words change.
            .frame(minWidth: fontSize * 2.6, minHeight: 28)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, 12)
            .contentShape(Capsule())
    }

    private func tap() {
        let window = UIAccessibility.isVoiceOverRunning ? EndConfirmation.spokenWindow : EndConfirmation.window
        let wasAsking = confirmation.armedUntil != nil
        if confirmation.tap(at: Date(), hasArrived: hasArrived, window: window) {
            onEnd()
        } else if !wasAsking {
            HapticService.shared.fire(.uiToggle, atLeast: 0.5)
            UIAccessibility.post(notification: .announcement, argument: "Tap again to end navigation")
        }
    }
}
