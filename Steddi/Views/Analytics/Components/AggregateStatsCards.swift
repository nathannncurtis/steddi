import SwiftUI

/// Drives, time driving and slow time of a window, and what each way of the main commute usually takes.
/// Dashes stand in until the drives have been counted.
struct AggregateStatsCards: View {
    static let dash = "\u{2014}"
    /// A fifth of the time at the wheel.
    static let heavyShare = 0.2
    static let leastSlowSeconds = 30.0

    let stats: AggregateStats?

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                StatCard(
                    value: stats.map { "\($0.driveCount)" } ?? Self.dash,
                    label: stats?.driveCount == 1 ? "Drive" : "Drives", icon: "car.fill"
                )
                StatCard(
                    value: stats.map { AnalyticsFormat.duration(seconds: $0.totalDrivingSeconds) } ?? Self.dash,
                    label: "Time driving", icon: "steeringwheel"
                )
            }
            if let stats, stats.totalTrafficSeconds >= Self.leastSlowSeconds {
                let isHeavy = stats.totalTrafficSeconds >= stats.totalDrivingSeconds * Self.heavyShare
                StatCard(
                    value: AnalyticsFormat.duration(seconds: stats.totalTrafficSeconds),
                    label: "Slow or stopped", icon: "car.rear.waves.up",
                    tint: isHeavy ? SteddiTheme.warmRedText : SteddiTheme.textPrimary
                )
            }
            ForEach(stats?.ways ?? []) { way in
                wayRow(way)
            }
        }
    }

    private func wayRow(_ way: WayStats) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(way.label)
                .font(SteddiTheme.heading(15))
                .foregroundStyle(SteddiTheme.textPrimary)
                .lineLimit(2)
            HStack(spacing: 12) {
                figure("Typical", AnalyticsFormat.duration(seconds: way.typicalSeconds), tint: SteddiTheme.textPrimary)
                figure("Slow", AnalyticsFormat.duration(seconds: way.slowSeconds), tint: SteddiTheme.warmRedText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(StatCard.padding)
        .background {
            RoundedRectangle(cornerRadius: SteddiTheme.radiusCard)
                .fill(SteddiTheme.surfaceSecondary)
                .overlay(
                    RoundedRectangle(cornerRadius: SteddiTheme.radiusCard)
                        .stroke(SteddiTheme.accent.opacity(0.08), lineWidth: 1)
                )
        }
        .accessibilityElement(children: .combine)
    }

    private func figure(_ label: String, _ value: String, tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(SteddiTheme.body(13))
                .foregroundStyle(SteddiTheme.textSecondary)
            Text(value)
                .font(SteddiTheme.mono(17))
                .foregroundStyle(tint)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#Preview {
    ZStack {
        SteddiTheme.surfacePrimary.ignoresSafeArea()
        AggregateStatsCards(stats: AggregateStats(
            driveCount: 24,
            totalDrivingSeconds: 24 * 32 * 60,
            totalTrafficSeconds: 24 * 7 * 60,
            ways: [WayStats(
                id: "work", label: "To Work", typicalSeconds: 35 * 60, slowSeconds: 48 * 60, driveCount: 12
            )]
        ))
        .padding()
    }
}
