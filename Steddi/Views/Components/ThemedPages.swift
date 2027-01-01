import SwiftUI
import UIKit

/// The two colors of a list page. They keep to the theme and leave out the weather, because the system's
/// own gray words have to stay readable on them.
struct PageColors: Equatable {
    var page: RGBColor
    var row: RGBColor

    static func colors(for mode: ThemeModeEx, isDark: Bool) -> PageColors {
        if mode == .grey {
            return PageColors(
                page: ThemePalette.grey.surfacePrimary,
                row: .lerp(ThemePalette.dark.surfaceSecondary, ThemePalette.grey.surfaceSecondary, 0.4)
            )
        }
        return isDark
            ? PageColors(page: ThemePalette.dark.surfacePrimary, row: ThemePalette.dark.surfaceSecondary)
            : PageColors(page: ThemePalette.light.surfaceSecondary, row: ThemePalette.light.surfacePrimary)
    }

    /// Nil with Increase Contrast, which has colors of its own.
    @MainActor static func current(_ scheme: ColorScheme) -> PageColors? {
        guard !UIAccessibility.isDarkerSystemColorsEnabled else { return nil }
        return colors(for: ThemeEngine.shared.baseMode, isDark: scheme == .dark)
    }
}

/// A `List` in the theme's colors.
struct SteddiList<Content: View>: View {
    @Environment(\.glassRevision) private var glassRevision
    @Environment(\.colorScheme) private var colorScheme
    @ViewBuilder let content: () -> Content

    var body: some View {
        let _ = glassRevision
        let colors = PageColors.current(colorScheme)
        List {
            Group(content: content).listRowBackground(colors?.row.color)
        }
        .themedPage()
    }
}

/// A `Form` in the theme's colors.
struct SteddiForm<Content: View>: View {
    @Environment(\.glassRevision) private var glassRevision
    @Environment(\.colorScheme) private var colorScheme
    @ViewBuilder let content: () -> Content

    var body: some View {
        let _ = glassRevision
        let colors = PageColors.current(colorScheme)
        Form {
            Group(content: content).listRowBackground(colors?.row.color)
        }
        .themedPage()
    }
}

extension View {
    func themedPage() -> some View { modifier(ThemedPage()) }

    /// Switches, links and icons in the driver's color. Increase Contrast keeps the system's.
    func wearsAccent() -> some View { modifier(AccentTint()) }
}

private struct ThemedPage: ViewModifier {
    @Environment(\.glassRevision) private var glassRevision
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let _ = glassRevision
        let colors = PageColors.current(colorScheme)
        content
            .scrollContentBackground(colors == nil ? .automatic : .hidden)
            .background { colors?.page.color.ignoresSafeArea() }
    }
}

private struct AccentTint: ViewModifier {
    @AppStorage("accentColor") private var accentColor = SteddiTheme.AccentOption.lavender.rawValue
    @Environment(\.glassRevision) private var glassRevision

    func body(content: Content) -> some View {
        let _ = (accentColor, glassRevision)
        content.tint(UIAccessibility.isDarkerSystemColorsEnabled ? nil : SteddiTheme.accent)
    }
}

/// Fades the old look out over the new one when the driver picks a color or a theme.
@MainActor
enum LookFade {
    static let seconds: TimeInterval = 0.33

    /// Call in the same turn as the change, while the old look is still on the screen.
    static func start() {
        guard SteddiMotion.shouldAnimate else { return }
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow),
              let old = window.snapshotView(afterScreenUpdates: false) else { return }
        old.isUserInteractionEnabled = false
        window.addSubview(old)
        UIView.animate(withDuration: seconds, delay: 0, options: [.allowUserInteraction, .curveEaseInOut]) {
            old.alpha = 0
        } completion: { _ in
            old.removeFromSuperview()
        }
    }
}
