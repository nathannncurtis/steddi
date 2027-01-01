import SwiftUI

/// One drive in the history list: where it went, when, how long it took, and its slow time
/// when there was a lot of it. Reads only cached summary fields — tapping it is
/// what triggers the (lazy) GPS decode in DriveDetailView.
struct DriveRowCard: View {
    let record: DriveRecord

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(record.title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(SteddiTheme.textPrimary)
                Text(record.endedEarly == true ? "\(record.dateText()) \u{00B7} ended early" : record.dateText())
                    .font(.system(size: 12))
                    .foregroundStyle(SteddiTheme.textSecondary)
            }

            Spacer(minLength: 8)

            if let slow = record.trafficDurationSeconds,
               DriveMeasure.isHeavy(slow: slow, driving: record.drivingSeconds) {
                trafficChip(seconds: slow)
            }

            if record.drivingSeconds > 0 {
                Text(AnalyticsFormat.duration(seconds: record.drivingSeconds))
                    .font(SteddiTheme.mono(15))
                    .foregroundStyle(SteddiTheme.textPrimary)
            }

            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                // Tappable affordance — promote to textSecondary under high
                // contrast so it clears the 3:1 non-text floor on near-black.
                .foregroundStyle(SteddiTheme.textMuted(highContrast: DisplayModeService.shared.useHighContrast))
        }
        .padding(16)
        .background {
            RoundedRectangle(cornerRadius: SteddiTheme.radiusCard)
                .fill(SteddiTheme.surfaceSecondary)
                .overlay(
                    RoundedRectangle(cornerRadius: SteddiTheme.radiusCard)
                        .stroke(SteddiTheme.accent.opacity(0.08), lineWidth: 1)
                )
        }
        .contentShape(RoundedRectangle(cornerRadius: SteddiTheme.radiusCard))
    }

    private func trafficChip(seconds: Double) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "car.rear.waves.up")
                .font(.system(size: 9, weight: .semibold))
            Text(AnalyticsFormat.duration(seconds: seconds))
                .font(SteddiTheme.mono(11))
        }
        .foregroundStyle(SteddiTheme.warmRedText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Slow or stopped for \(AnalyticsFormat.duration(seconds: seconds))")
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(SteddiTheme.warmRedSubtle))
    }
}
