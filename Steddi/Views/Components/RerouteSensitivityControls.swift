import SwiftUI

/// Percentage slider, minute floor and the plain-language result, shared by
/// Settings and a commute's own override.
struct RerouteSensitivityControls: View {
    @Binding var percentage: Double
    @Binding var floorMinutes: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Share of the time left") {
                Text(percentage, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
            }
            Slider(value: $percentage, in: 0.05...0.50, step: 0.05)
                .tint(SteddiTheme.accent)
                .accessibilityLabel("Share of the time left")
                .accessibilityValue(percentage.formatted(.percent.precision(.fractionLength(0))))
        }

        Stepper("Or at least \(floorMinutes) min saved", value: $floorMinutes, in: 2...30)

        RerouteExamplesView(settings: RerouteDefaults(percentage: percentage, floorMinutes: floorMinutes))
    }
}

/// What the current values mean at a few points in a drive, computed by the engine itself.
struct RerouteExamplesView: View {
    let settings: RerouteDefaults

    private static let remainingMinutes = [15, 30, 60, 90]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Steddi suggests another of your saved routes when it saves:")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(Self.remainingMinutes, id: \.self) { remaining in
                HStack {
                    Text("\(remaining) min to go")
                    Spacer()
                    if let saving = RerouteEngine.smallestSuggestedSaving(
                        remainingMinutes: remaining, settings: settings
                    ) {
                        Text("\(saving) min or more")
                            .fontWeight(.semibold)
                            .monospacedDigit()
                    }
                }
                .font(.subheadline)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.vertical, 4)
    }
}
