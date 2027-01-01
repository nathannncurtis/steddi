import SwiftUI

/// What to say while the saved data could not be opened and an empty, temporary store stands in.
enum SavedDataWords {
    static let listText = "Couldn't be opened"
    static let title = "Your saved commutes can't be opened right now. Nothing was deleted."
    static let advice = "Close Steddi fully and open it again."

    /// Closing the app would end a drive, so that advice waits for the end of it.
    static func carDetail(isDriving: Bool) -> String {
        isDriving ? "Nothing was deleted" : "Nothing was deleted. Close Steddi fully on your iPhone and open it again"
    }
}

/// Stands where the empty list would be.
struct SavedDataNotice: View {
    let isDriving: Bool

    var body: some View {
        VStack(spacing: 8) {
            Text(SavedDataWords.listText)
                .font(SteddiTheme.heading(16))
                .foregroundStyle(SteddiTheme.textPrimary)
            Text(SavedDataWords.title)
                .font(SteddiTheme.body(14))
                .foregroundStyle(SteddiTheme.textSecondary)
            if !isDriving {
                Text(SavedDataWords.advice)
                    .font(SteddiTheme.body(14))
                    .foregroundStyle(SteddiTheme.textPrimary)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .padding(.horizontal, SteddiTheme.pageMargin)
        .accessibilityElement(children: .combine)
    }
}

private struct SavedDataIsClosedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True when the saved data could not be opened at launch.
    var savedDataIsClosed: Bool {
        get { self[SavedDataIsClosedKey.self] }
        set { self[SavedDataIsClosedKey.self] = newValue }
    }
}
