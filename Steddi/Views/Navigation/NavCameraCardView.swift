import SwiftUI

struct NavCameraCardView: View {
    let card: NavCameraCard
    let kind: CameraReportKind
    let screen: NavScreen
    let highContrast: Bool
    let onNotThere: () -> Void

    @Environment(\.glassRevision) private var glassRevision

    private var foreground: Color {
        _ = glassRevision
        return SteddiTheme.cameraBannerForeground(kind: kind.kindRGB, glassAvailable: SteddiGlass.isAvailable)
    }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: kind.icon)
                    .font(.system(size: screen.points(.card), weight: .semibold))
                    .foregroundStyle(SteddiTheme.contrastingForeground(on: kind.kindRGB))
                    .frame(width: iconSide, height: iconSide)
                    .background(kind.color, in: RoundedRectangle(cornerRadius: 10))
                if card.isCompact {
                    Text("\(card.title), \(card.distance)")
                        .font(titleFont)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.title).font(titleFont)
                        Text(card.distance).font(SteddiTheme.mono(screen.base(.card)))
                    }
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(foreground)
            .legibleOverMap()
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(card.spoken)

            if card.canDismiss {
                Button(action: onNotThere) {
                    Text("Not there")
                        .font(SteddiTheme.body(screen.base(.card), highContrast: highContrast).weight(.semibold))
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .background(SteddiTheme.surfacePrimary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.steddiPress)
                .accessibilityHint("Removes your report of this camera")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, card.isCompact ? 6 : 10)
        .mapGlassScrim(in: SteddiGlass.mediumShape)
        .steddiGlass(tint: kind.color, interactive: false, in: SteddiGlass.mediumShape, fallbackStrokeOpacity: 0.35)
    }

    private var titleFont: Font {
        SteddiTheme.body(screen.base(.card), highContrast: highContrast).weight(.semibold)
    }

    private var iconSide: CGFloat { screen.points(.card) * (card.isCompact ? 1.4 : 2.1) }
}
