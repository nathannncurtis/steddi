import SwiftUI

/// Colors for a panel that floats on a map. Glass takes its light from the map and not from the page,
/// so these never follow the weather the way the page colors do.
struct PanelColors: Equatable {
    var surface: RGBColor
    var text: RGBColor
    var secondaryText: RGBColor

    static let day = PanelColors(.light, surface: ThemePalette.light.surfacePrimary)
    static let night = PanelColors(.dark, surface: SteddiTheme.mapGlassDarkScrimSurface)
    /// The car's cards are dark day and night, like CarPlay's own turn card.
    static let car = PanelColors(.dark, surface: ThemePalette.dark.surfaceSecondary)

    private init(_ palette: ThemePalette, surface: RGBColor) {
        self.surface = surface
        text = palette.textPrimary
        secondaryText = palette.textSecondary
    }

    /// Nil where the page itself is behind the words: high contrast and Reduce Transparency.
    @MainActor static var overMap: PanelColors? {
        guard SteddiGlass.isAvailable else { return nil }
        return SteddiTheme.prefersDarkChrome ? .night : .day
    }

    @MainActor static var accentOverMap: Color {
        overMap?.legible(SteddiTheme.currentAccentOption.rgb).color ?? SteddiTheme.accent
    }

    /// `hue`, shifted until it reads on this panel.
    func legible(_ hue: RGBColor) -> RGBColor { SteddiTheme.legibleText(hue, onSurface: surface) }
}
