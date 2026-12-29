import SwiftUI
import UIKit

enum NavReportChoice: Identifiable, Hashable {
    case general(String)
    case camera(CameraReportKind)

    static let all: [NavReportChoice] = [
        .general("Hazard"), .general("Police"), .general("Accident"), .general("Road Closure"),
        .camera(.speedCamera), .camera(.redLightCamera), .camera(.mobileSpeedTrap)
    ]

    var id: String { label }

    var label: String {
        switch self {
        case .general(let label): return label
        case .camera(let kind): return kind.displayName
        }
    }

    var icon: String {
        switch self {
        case .general("Police"): return "shield.fill"
        case .general("Accident"): return "car.side.fill"
        case .general("Road Closure"): return "road.lanes"
        case .general: return "exclamationmark.triangle.fill"
        case .camera(let kind): return kind.icon
        }
    }

    @MainActor
    var color: Color {
        switch self {
        case .general("Accident"), .general("Road Closure"): return SteddiTheme.warmRedText
        case .general: return SteddiTheme.accent
        case .camera(let kind): return kind.listGlyphColor
        }
    }
}

/// Large buttons, all visible at once. It closes by itself, because it covers the arrival time and End.
struct NavReportSheet: View {
    static let idleSeconds: TimeInterval = 10

    let isLandscape: Bool
    let highContrast: Bool
    let onChoose: (NavReportChoice) -> Void
    let onCancel: () -> Void

    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 10), count: isLandscape ? 4 : 2)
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
        .task {
            guard !UIAccessibility.isVoiceOverRunning else { return }
            try? await Task.sleep(for: .seconds(Self.idleSeconds))
            guard !Task.isCancelled else { return }
            onCancel()
        }
    }

    private func button(_ choice: NavReportChoice) -> some View {
        Button { onChoose(choice) } label: {
            HStack(spacing: 10) {
                Image(systemName: choice.icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(choice.color)
                    .frame(width: 28)
                Text(choice.label)
                    .font(SteddiTheme.body(16, highContrast: highContrast).weight(.medium))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(SteddiTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 14))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.steddiPress)
    }
}
