import SwiftUI
import UIKit

enum NavReportChoice: Identifiable, Hashable {
    case camera(CameraReportKind)

    static let all: [NavReportChoice] = [
        .camera(.speedCamera), .camera(.redLightCamera), .camera(.mobileSpeedTrap)
    ]

    var id: String { label }

    var label: String {
        switch self {
        case .camera(let kind): return kind.displayName
        }
    }

    var icon: String {
        switch self {
        case .camera(let kind): return kind.icon
        }
    }

    @MainActor
    var color: Color {
        switch self {
        case .camera(let kind): return kind.listGlyphColor
        }
    }
}

/// Large buttons, all visible at once. It closes by itself, because it covers the arrival time and End.
struct NavReportSheet: View {
    static let idleSeconds: TimeInterval = 10
    private static let tileHeight: CGFloat = 84
    /// Just the title and one row of choices.
    static let rowHeight: CGFloat = 14 + 44 + 8 + tileHeight + 16

    /// Very large text needs wider buttons than three in a row leave.
    let hasLargeText: Bool
    let highContrast: Bool
    let onChoose: (NavReportChoice) -> Void
    let onCancel: () -> Void

    @State private var touches = 0

    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 10), count: hasLargeText ? 1 : 3)
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Report")
                    .font(SteddiTheme.heading(18))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: onCancel) {
                    Text("Cancel")
                        .font(SteddiTheme.body(17, highContrast: highContrast))
                        .foregroundStyle(SteddiTheme.accent)
                        .frame(minWidth: 60, minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(NavReportChoice.all) { choice in
                        button(choice)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(SteddiTheme.surfacePrimary)
        .preferredColorScheme((ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0).onChanged { _ in touches += 1 }.onEnded { _ in touches += 1 }
        )
        .task(id: touches) {
            guard !UIAccessibility.isVoiceOverRunning else { return }
            try? await Task.sleep(for: .seconds(Self.idleSeconds))
            guard !Task.isCancelled else { return }
            onCancel()
        }
    }

    private func button(_ choice: NavReportChoice) -> some View {
        let layout = hasLargeText ? AnyLayout(HStackLayout(spacing: 10)) : AnyLayout(VStackLayout(spacing: 6))
        return Button {
            HapticService.shared.fire(.uiToggle)
            onChoose(choice)
        } label: {
            layout {
                Image(systemName: choice.icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(choice.color)
                    .frame(width: 28)
                Text(choice.label)
                    .font(SteddiTheme.body(16, highContrast: highContrast).weight(.medium))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .multilineTextAlignment(hasLargeText ? .leading : .center)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: hasLargeText ? 56 : Self.tileHeight)
            .background(SteddiTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
            .contentShape(RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
        }
        .buttonStyle(.steddiPress)
    }
}
