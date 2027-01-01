import SwiftUI

/// Speed with the limit beside it. Shared by the driving screen and the CarPlay companion.
struct NavSpeedometer: View {
    let readout: NavReadout
    let gps: NavGPS
    let size: CGFloat
    let highContrast: Bool
    /// The driving screen shows a posted limit large. A guess stays small, so its size tells how sure it is.
    var hasLargeLimit = false

    @Environment(\.glassRevision) private var glassRevision
    @State private var warning = SpeedWarning()

    private struct Input: Equatable {
        let speed: Double?
        let limit: Double?
        let isEstimated: Bool
        let time: Date?
    }

    private var level: SpeedWarning.Level { gps.isStale ? .none : warning.level }
    private var scale: CGFloat { size / 64 }
    /// Room beside the dial for the limit, kept whether there is one or not.
    private var limitRoom: CGFloat { hasLargeLimit ? 28 * max(1, scale) : 8 }
    private var isLimitLarge: Bool { hasLargeLimit && !readout.limitIsEstimated }
    private var limitPoints: CGFloat { isLimitLarge ? max(18, 20 * scale) : 14 * scale }

    private var gaugeColor: Color {
        switch level {
        case .none: return SteddiTheme.textPrimary
        case .over: return SteddiTheme.warningAmber
        case .wellOver: return SteddiTheme.warmRed
        }
    }

    private var textColor: Color {
        switch level {
        case .none: return SteddiTheme.textPrimary
        case .over: return panel?.legible(SteddiTheme.warningAmberRGB).color ?? SteddiTheme.amberText
        case .wellOver: return red
        }
    }

    private var panel: PanelColors? {
        _ = glassRevision
        return PanelColors.overMap
    }

    private var red: Color { panel?.legible(SteddiTheme.warmRedRGB).color ?? SteddiTheme.warmRedText }
    private var solidSurface: Color { panel?.surface.color ?? SteddiTheme.surfacePrimary }
    private var unitText: Color { SteddiTheme.textSecondary(highContrast: highContrast) }
    private var limitRing: Color { SteddiTheme.textMuted(highContrast: highContrast) }

    var body: some View {
        let speed = NavSpeed.display(readout, gps: gps, level: level)
        ZStack(alignment: .topTrailing) {
            dial(speed)
                .frame(width: size, height: size)
                .frame(width: size + limitRoom, height: size + 8, alignment: .bottomLeading)
            if let limit = speed.limit {
                badge(limit).padding(.trailing, isLimitLarge ? 0 : limitRoom - 8)
            }
        }
        .frame(width: size + limitRoom, height: size + 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(speed.spoken)
        .onChange(
            of: Input(
                speed: readout.speedMph, limit: readout.limitMph, isEstimated: readout.limitIsEstimated,
                time: readout.measuredAt
            ),
            initial: true
        ) { _, input in
            guard let speed = input.speed else {
                warning = SpeedWarning()
                return
            }
            warning.update(
                speedMph: speed, limitMph: input.limit, isEstimated: input.isEstimated, at: input.time ?? Date()
            )
        }
    }

    private func dial(_ speed: NavSpeed) -> some View {
        ZStack {
            housing
                .overlay(Circle().stroke(gaugeColor.opacity(level == .none ? 0.3 : 1), lineWidth: level == .none ? 2 : 3))
            Circle()
                .trim(from: 0, to: speed.gauge)
                .stroke(
                    gaugeColor.opacity(level == .none ? 0.5 : 1),
                    style: StrokeStyle(lineWidth: max(2, (level == .none ? 3 : 4) * scale), lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .padding(3 * scale)
            VStack(spacing: 0) {
                Text(speed.value)
                    .font(.system(size: 25 * scale, weight: .semibold, design: .monospaced))
                    .foregroundStyle(textColor)
                    .legibleOverMap()
                Text(speed.unit)
                    .font(.system(size: max(11, 11 * scale), weight: highContrast ? .semibold : .regular))
                    .foregroundStyle(unitText)
                    .legibleOverMap()
            }
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .padding(.horizontal, 6 * scale)
        }
    }

    @ViewBuilder private var housing: some View {
        if level == .wellOver {
            // Solid, so the warning never loses contrast to the map behind it.
            Circle().fill(solidSurface)
                .overlay(Circle().fill(SteddiTheme.warmRedSubtle))
        } else {
            Circle().fill(.clear)
                .mapGlassScrim(in: .circle)
                .steddiGlass(tint: nil, interactive: false, in: .circle)
        }
    }

    private func badge(_ limit: String) -> some View {
        let side = 2 * limitPoints
        return Text(limit)
            .font(.system(size: limitPoints, weight: .bold, design: .rounded))
            .foregroundStyle(textColor)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .padding(.horizontal, 2)
            .frame(width: side, height: side)
            .background(
                Circle()
                    .fill(solidSurface)
                    .overlay(Circle().stroke(
                        level == .none ? limitRing.opacity(0.5) : gaugeColor,
                        style: StrokeStyle(lineWidth: level == .none ? 1.5 : 3, dash: readout.limitIsEstimated ? [3, 2] : [])
                    ))
            )
            // Shape as well as color, for drivers who cannot tell the hues apart.
            .overlay(alignment: .topTrailing) {
                if level == .wellOver {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11 * scale, weight: .bold))
                        .foregroundStyle(red)
                        .background(Circle().fill(solidSurface).padding(1))
                        .offset(x: 4 * scale, y: -4 * scale)
                }
            }
    }
}
