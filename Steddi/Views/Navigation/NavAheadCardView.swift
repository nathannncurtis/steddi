import SwiftUI

struct NavAheadCardView: View {
    let card: NavAheadCard
    let ahead: NavAhead
    let screen: NavScreen
    let highContrast: Bool
    let onNotThere: () -> Void

    @Environment(\.glassRevision) private var glassRevision

    private var foreground: Color {
        _ = glassRevision
        return SteddiTheme.cameraBannerForeground(kind: ahead.rgb, glassAvailable: SteddiGlass.isAvailable)
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: ahead.icon)
                    .font(.system(size: screen.points(.card), weight: .semibold))
                    .foregroundStyle(SteddiTheme.contrastingForeground(on: ahead.rgb))
                    .frame(width: iconSide, height: iconSide)
                    .background(ahead.color, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusSmall))
                if card.isCompact {
                    Text(card.line)
                        .font(titleFont)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.title).font(titleFont)
                        if !card.distance.isEmpty {
                            Text(card.distance).font(SteddiTheme.mono(screen.base(.card)))
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(foreground)
            .legibleOverMap()
            .lineLimit(card.isCompact ? NavLayout.aheadLines(card, on: screen) : 1)
            .minimumScaleFactor(0.8)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(card.spoken)

            if card.canDismiss {
                Button {
                    HapticService.shared.fire(.uiToggle)
                    onNotThere()
                } label: {
                    Text("Not there")
                        .font(SteddiTheme.body(screen.base(.card), highContrast: highContrast).weight(.semibold))
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: NavLayout.notThereHeight)
                        .background(SteddiTheme.surfacePrimary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.steddiPress)
                .accessibilityHint("Removes your report")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, card.isCompact ? 6 : 10)
        .mapGlassScrim(in: SteddiGlass.mediumShape)
        .steddiGlass(tint: ahead.color, interactive: false, in: SteddiGlass.mediumShape, fallbackStrokeOpacity: 0.35)
        .ignoresEarlyTouches()
    }

    private var titleFont: Font {
        SteddiTheme.body(screen.base(.card), highContrast: highContrast).weight(.semibold)
    }

    private var iconSide: CGFloat { screen.points(.card) * (card.isCompact ? 1.4 : 2.1) }
}
