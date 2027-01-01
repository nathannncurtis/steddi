import SwiftUI

struct AdvancedHapticsView: View {
    @AppStorage("accentColor") private var accentColor = "lavender"
    @State private var asksToReset = false
    @State private var intensities: [HapticEvent: Double] = Dictionary(
        uniqueKeysWithValues: HapticEvent.allCases.map { ($0, HapticService.shared.intensity(for: $0)) }
    )

    var body: some View {
        let _ = accentColor // force SwiftUI re-render on accent change
        SteddiList {
            Section {
                ForEach(HapticEvent.allCases) { event in
                    eventRow(event)
                }
            } header: {
                Text("Strength")
            } footer: {
                Text("Set how strong each one feels. Tap the hand to try it.")
            }

            Section {
                Button {
                    asksToReset = true
                } label: {
                    Label("Reset to Dynamic defaults", systemImage: "arrow.counterclockwise")
                }
                .confirmationDialog(
                    "Reset every strength?", isPresented: $asksToReset, titleVisibility: .visible
                ) {
                    Button("Reset", role: .destructive, action: reset)
                    Button("Cancel", role: .cancel) {}
                }
            } footer: {
                Text("Dynamic gives each event its own strength: gentle for button taps, strongest when you arrive.")
            }
        }
        .navigationTitle("Fine-tune haptics")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func reset() {
        HapticService.shared.resetIntensitiesToDynamicDefaults()
        for event in HapticEvent.allCases {
            intensities[event] = event.dynamicDefault
        }
        HapticService.shared.preview(.uiToggle)
    }

    private func eventRow(_ event: HapticEvent) -> some View {
        let intensity = intensities[event] ?? event.dynamicDefault
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: event.sfSymbol)
                    .foregroundStyle(SteddiTheme.accent)
                    .frame(width: 24)

                Text(event.displayName)

                Spacer()

                Text(intensityLabel(intensity))
                    .foregroundStyle(SteddiTheme.textSecondary)
                    .font(SteddiTheme.mono(14))

                Button {
                    HapticService.shared.preview(event)
                } label: {
                    Image(systemName: "hand.tap.fill")
                        .foregroundStyle(SteddiTheme.accent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(intensity == 0)
                .accessibilityLabel("Try \(event.displayName) haptic")
            }

            Slider(
                value: binding(for: event),
                in: 0...1,
                step: 0.05,
                onEditingChanged: { editing in
                    if !editing {
                        HapticService.shared.preview(event)
                    }
                }
            )
            .tint(SteddiTheme.accent)
            .accessibilityLabel("\(event.displayName) strength")
            .accessibilityValue(intensityLabel(intensity))
        }
        .padding(.vertical, 4)
    }

    private func intensityLabel(_ intensity: Double) -> String {
        intensity == 0 ? "Off" : "\(Int((intensity * 100).rounded()))%"
    }

    private func binding(for event: HapticEvent) -> Binding<Double> {
        Binding(
            get: { intensities[event] ?? event.dynamicDefault },
            set: { newValue in
                intensities[event] = newValue
                HapticService.shared.setIntensity(newValue, for: event)
            }
        )
    }
}

private extension HapticEvent {
    var sfSymbol: String {
        switch self {
        case .turnApproaching: return "arrow.turn.up.right"
        case .rerouteSuggestion: return "arrow.triangle.branch"
        case .arrival: return NavigationAttributes.arrivalSymbol
        case .uiToggle: return "hand.tap"
        case .roadConditionAlert: return "road.lanes"
        case .speedCameraAlert: return "camera.fill"
        }
    }
}

#Preview {
    NavigationStack {
        AdvancedHapticsView()
    }
}
