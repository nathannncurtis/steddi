import SwiftUI

/// The next maneuver: distance, arrow, exit number, wording and the "toward" line of the sign.
struct NavBannerView: View {
    let banner: NavBanner
    let screen: NavScreen
    let titleLines: Int
    let showsToward: Bool
    let highContrast: Bool
    let hasArrived: Bool

    @State private var celebrating = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if screen.isStacked {
                HStack(spacing: 14) {
                    icon
                    headline
                }
                wording
            } else {
                HStack(spacing: 14) {
                    icon
                    VStack(alignment: .leading, spacing: 4) {
                        headline
                        wording
                    }
                    Spacer(minLength: 0)
                }
            }
            if let notice = banner.notice {
                Label(notice, systemImage: banner.noticeSymbol)
                    .font(SteddiTheme.body(screen.base(.detail), highContrast: highContrast).weight(.semibold))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .legibleOverMap()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .padding(screen.bannerPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mapGlassScrim(in: SteddiGlass.cardShape)
        .steddiGlass(tint: nil, interactive: false, in: SteddiGlass.cardShape)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(banner.spoken)
        .onChange(of: hasArrived) { _, arrived in
            if arrived { celebrate() }
        }
    }

    private var icon: some View {
        Image(systemName: banner.symbol)
            .font(.system(size: screen.bannerIcon * 0.56, weight: .bold))
            .foregroundStyle(SteddiTheme.accent)
            .frame(width: screen.bannerIcon, height: screen.bannerIcon)
            .background(
                hasArrived ? SteddiTheme.accent.opacity(0.28) : SteddiTheme.accentSubtle,
                in: RoundedRectangle(cornerRadius: 18)
            )
            .scaleEffect(celebrating ? 1.3 : 1)
            .animation(TransitionKit.arrivalBounce, value: celebrating)
    }

    private var headline: some View {
        HStack(spacing: 10) {
            Text(banner.headline)
                .font(SteddiTheme.mono(screen.base(.distance)))
                .foregroundStyle(SteddiTheme.textPrimary)
                .legibleOverMap()
                .lineLimit(1)
                .minimumScaleFactor(0.45)
                .opacity(banner.isDimmed ? 0.55 : 1)
            if let exit = banner.exit {
                Text("Exit \(exit)")
                    .font(SteddiTheme.heading(screen.base(.detail)))
                    .foregroundStyle(SteddiTheme.onAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(SteddiTheme.accentBrand, in: RoundedRectangle(cornerRadius: 6))
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    @ViewBuilder private var wording: some View {
        if !banner.title.isEmpty {
            Text(NavDisplay.fitted(
                banner.title, road: banner.road, perLine: screen.titleCharacters, maxLines: titleLines
            ))
            .font(SteddiTheme.body(screen.base(.title), highContrast: highContrast).weight(.semibold))
            .foregroundStyle(SteddiTheme.textPrimary)
            .legibleOverMap()
            .lineLimit(titleLines)
            .minimumScaleFactor(0.7)
        }
        if showsToward, let toward = banner.toward {
            Text("toward \(toward)")
                .font(SteddiTheme.body(screen.base(.detail), highContrast: highContrast).weight(.medium))
                .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
                .legibleOverMap()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }

    private func celebrate() {
        guard SteddiMotion.shouldAnimate else { return }
        celebrating = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(TransitionKit.springArrival.response))
            celebrating = false
        }
    }
}

/// The turn after the next one.
struct NavNextTurnView: View {
    let next: NavNextTurn
    let screen: NavScreen
    let highContrast: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: next.symbol)
                .font(.system(
                    size: next.close == nil ? screen.points(.detail) : NavLayout.closeTurnIcon(on: screen),
                    weight: next.close == nil ? .semibold : .bold
                ))
                .foregroundStyle(SteddiTheme.accent)
            if let close = next.close {
                Text(close.distance)
                    .font(SteddiTheme.mono(screen.base(.title)))
                    .foregroundStyle(SteddiTheme.textPrimary)
                    .legibleOverMap()
                    .lineLimit(1)
                    .fixedSize()
            }
            Text(next.close?.action ?? next.text)
                .font(SteddiTheme.body(screen.base(.detail), highContrast: highContrast).weight(.medium))
                .foregroundStyle(SteddiTheme.textSecondary(highContrast: highContrast))
                .legibleOverMap()
                .lineLimit(2)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
        }
        .frame(height: next.close == nil ? nil : NavLayout.closeTurnHeight(on: screen))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .mapGlassScrim(in: SteddiGlass.mediumShape)
        .steddiGlass(tint: nil, interactive: false, in: SteddiGlass.mediumShape, fallbackStrokeOpacity: 0.08)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(next.spoken)
    }
}
