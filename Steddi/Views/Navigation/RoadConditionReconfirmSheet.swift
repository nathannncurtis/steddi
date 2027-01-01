import SwiftUI
import SwiftData

/// Asks "still there?" about one stale condition at a time. Skip leaves it for a week.
struct RoadConditionReconfirmSheet: View {
    let conditions: [RoadCondition]
    var service: RoadConditionService = .shared

    @Environment(\.dismiss) private var dismiss
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue

    @State private var currentIndex = 0

    private var current: RoadCondition? {
        guard currentIndex < conditions.count else { return nil }
        return conditions[currentIndex]
    }

    /// A sheet does not reliably inherit the presenter's color scheme.
    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    var body: some View {
        let _ = accentColor // re-render on accent change
        NavigationStack {
            VStack(spacing: 0) {
                if let condition = current {
                    promptBody(condition)
                } else {
                    Color.clear.onAppear { dismiss() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(SteddiTheme.surfacePrimary)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(SteddiTheme.textMuted)
                }
            }
        }
        .preferredColorScheme(resolvedColorScheme)
    }

    private func promptBody(_ condition: RoadCondition) -> some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .vertical) {
                promptDetails(condition)
                ScrollView { promptDetails(condition).frame(maxWidth: .infinity) }
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 10) {
                actionChip("Yes", systemImage: "checkmark", fill: SteddiTheme.sageRGB) {
                    service.updateConfirmation(condition)
                    advance()
                }
                actionChip("Gone", systemImage: "xmark", fill: SteddiTheme.warmRedRGB) {
                    service.expireCondition(condition)
                    advance()
                }
                actionChip("Skip", systemImage: "arrow.right", fill: nil) {
                    service.skipReconfirmation(condition)
                    advance()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
    }

    private func promptDetails(_ condition: RoadCondition) -> some View {
        VStack(spacing: 0) {
            Image(systemName: condition.kind.icon)
                .font(.system(size: 44))
                .foregroundStyle(condition.kind.color)
                .padding(.bottom, 20)

            Text(condition.kind.stillTherePrompt(routeName: condition.route?.name))
                .font(SteddiTheme.heading(20))
                .foregroundStyle(SteddiTheme.textPrimary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Text(ageDescription(for: condition))
                .font(SteddiTheme.body(14))
                .foregroundStyle(SteddiTheme.textMuted)
                .padding(.top, 8)

            if let note = condition.note, !note.isEmpty {
                Text(note)
                    .font(SteddiTheme.body(13))
                    .foregroundStyle(SteddiTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
                    .padding(.horizontal, 32)
            }

            if conditions.count > 1 {
                Text("\(currentIndex + 1) of \(conditions.count)")
                    .font(SteddiTheme.body(12))
                    .foregroundStyle(SteddiTheme.textMuted)
                    .padding(.top, 12)
            }
        }
        .padding(.vertical, 8)
    }

    private func actionChip(
        _ title: String,
        systemImage: String,
        fill: RGBColor?,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .semibold))
                Text(title)
                    .font(SteddiTheme.body(14))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .foregroundStyle(fill.map { SteddiTheme.contrastingForeground(on: $0) } ?? SteddiTheme.textSecondary)
            .background(fill?.color ?? SteddiTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
        }
    }

    private func advance() {
        if currentIndex + 1 < conditions.count {
            withAnimation(.easeInOut(duration: 0.2)) { currentIndex += 1 }
        } else {
            dismiss()
        }
    }

    private func ageDescription(for condition: RoadCondition) -> String {
        let days = condition.daysSinceConfirmed()
        if days <= 0 { return "Reported today" }
        if days == 1 { return "Last confirmed 1 day ago" }
        return "Last confirmed \(days) days ago"
    }
}
