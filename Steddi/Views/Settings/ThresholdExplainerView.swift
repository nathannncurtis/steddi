import SwiftUI

struct ThresholdExplainerView: View {
    let settings: RerouteDefaults

    @Environment(\.dismiss) private var dismiss
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    static func ruleText(for settings: RerouteDefaults) -> String {
        let percent = settings.percentage.formatted(.percent.precision(.fractionLength(0)))
        return "Steddi suggests another of your saved routes when it saves about \(percent) of your remaining time, or at least \(settings.floorMinutes) minutes. Either one is enough."
    }

    var body: some View {
        let _ = accentColor
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.largeTitle)
                            .foregroundStyle(SteddiTheme.accent)
                            .accessibilityHidden(true)

                        Text("When Steddi suggests a new route")
                            .font(.title2.weight(.bold))

                        Text(Self.ruleText(for: settings))
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }

                    Text("Only other routes you saved for the same commute are suggested.")
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    RerouteExamplesView(settings: settings)
                        .padding(12)
                        .background(SteddiTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))

                    Text("The percentage adjusts as you drive. Near your destination a new route has to save a bigger share of the time left. On a long drive a smaller share is enough. In the last 3 minutes Steddi leaves you alone.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(SteddiTheme.pageMargin)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(resolvedColorScheme)
    }
}

#Preview {
    ThresholdExplainerView(settings: RerouteDefaults(percentage: 0.20, floorMinutes: 10))
}
