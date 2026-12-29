import SwiftUI
import UIKit

/// Ends the drive on the second tap, so a hand steadying the phone cannot.
struct NavEndButton: View {
    let hasArrived: Bool
    var fontSize: CGFloat = 17
    var horizontalPadding: CGFloat = 20
    let onEnd: () -> Void

    @State private var confirmation = EndConfirmation()

    var body: some View {
        Group {
            if hasArrived {
                Button(action: tap) { label }.buttonStyle(.steddiPrimary)
            } else {
                Button(action: tap) { label }.buttonStyle(.steddiDestructive)
            }
        }
        .accessibilityLabel(hasArrived ? "Done" : confirmation.armedUntil == nil ? "End navigation" : "Confirm end navigation")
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
        if confirmation.tap(at: Date(), hasArrived: hasArrived, window: window) {
            onEnd()
        } else {
            HapticService.shared.fire(.uiToggle)
            UIAccessibility.post(notification: .announcement, argument: "Tap again to end navigation")
        }
    }
}
