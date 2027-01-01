import SwiftUI

/// Speed with the limit beside it. Shared by the driving screen and the CarPlay companion.
struct NavSpeedometer: View {
    let readout: NavReadout
    let gps: NavGPS
    let size: CGFloat
    let highContrast: Bool
    /// Set where the dial sits on a card of its own instead of the theme's glass.
    var card: PanelColors?

    @Environment(\.glassRevision) private var glassRevision
    @State private var warning = SpeedWarning()

    private struct Input: Equatable {
        let speed: Double?
        let limit: Double?
        let isEstimated: Bool
    }

    private var level: SpeedWarning.Level { gps.isStale ? .none : warning.level }
    private var scale: CGFloat { size / 64 }

    private var gaugeColor: Color {
        switch level {
        case .none: return plainText
        case .over: return SteddiTheme.warningAmber
        case .wellOver: return SteddiTheme.warmRed
        }
    }

    private var textColor: Color {
        switch level {
        case .none: return plainText
        case .over: return panel?.legible(SteddiTheme.warningAmberRGB).color ?? SteddiTheme.amberText
        case .wellOver: return red
        }
    }

    private var panel: PanelColors? {
        _ = glassRevision
        return card ?? PanelColors.overMap
    }

    private var plainText: Color { card?.text.color ?? SteddiTheme.textPrimary }
    private var red: Color { panel?.legible(SteddiTheme.warmRedRGB).color ?? SteddiTheme.warmRedText }
    private var solidSurface: Color { panel?.surface.color ?? SteddiTheme.surfacePrimary }
    private var unitText: Color { card?.secondaryText.color ?? SteddiTheme.textSecondary(highContrast: highContrast) }
    private var limitRing: Color { card?.secondaryText.color ?? SteddiTheme.textMuted(highContrast: highContrast) }

    var body: some View {
        let speed = NavSpeed.display(readout, gps: gps, level: level)
        ZStack(alignment: .topTrailing) {
            dial(speed)
                .frame(width: size, height: size)
                .frame(width: size + 8, height: size + 8, alignment: .bottomLeading)
            if let limit = speed.limit { badge(limit) }
        }
        .frame(width: size + 8, height: size + 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(speed.spoken)
        .onChange(
            of: Input(speed: readout.speedMph, limit: readout.limitMph, isEstimated: readout.limitIsEstimated),
            initial: true
        ) { _, input in
            warning.update(speedMph: input.speed ?? 0, limitMph: input.limit, isEstimated: input.isEstimated)
        }
    }

    private func dial(_ speed: NavSpeed) -> some View {
        ZStack {
            housing
                .overlay(Circle().stroke(gaugeColor.opacity(level == .none ? 0.3 : 0.5), lineWidth: level == .none ? 2 : 3))
            Circle()
                .trim(from: 0, to: speed.gauge)
                .stroke(
                    gaugeColor.opacity(level == .none ? 0.5 : 0.7),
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
        } else if let card {
            Circle().fill(card.surface.color)
        } else {
            Circle().fill(.clear)
                .mapGlassScrim(in: .circle)
                .steddiGlass(tint: nil, interactive: false, in: .circle)
        }
    }

    private func badge(_ limit: String) -> some View {
        let side = 28 * scale
        return Text(limit)
            .font(.system(size: 14 * scale, weight: .bold, design: .rounded))
            .foregroundStyle(level == .none ? plainText : red)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .padding(.horizontal, 2)
            .frame(width: side, height: side)
            .background(
                Circle()
                    .fill(solidSurface)
                    .overlay(Circle().stroke(
                        level == .none ? limitRing.opacity(0.5) : red,
                        style: StrokeStyle(lineWidth: 1.5, dash: readout.limitIsEstimated ? [3, 2] : [])
                    ))
            )
            // Shape as well as color, for drivers who cannot tell the hues apart.
            .overlay(alignment: .topTrailing) {
                if level != .none {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11 * scale, weight: .bold))
                        .foregroundStyle(red)
                        .background(Circle().fill(solidSurface).padding(1))
                        .offset(x: 4 * scale, y: -4 * scale)
                }
            }
    }
}
