import SwiftUI

extension AppTheme.Look {
    /// The same look in a brand package's colors. Surfaces and text come from the package's palette, whose contrast
    /// is checked on import; neutral fills are the palette's own ink, so they stay visible on any surface. The brand
    /// accent marks the main action, switches and data, where the plain look is monochrome.
    func branded(by palette: AppTheme.Palette) -> AppTheme.Look {
        let ink = palette.primaryText
        // The palette's line colors are made for full-strength strokes; the look draws hairlines.
        let edge = palette.cardBorder.opacity(0.5)
        return AppTheme.Look(
            // Every page lies on the window's one card; the window color, which the sidebar shares, would hide the card.
            canvas: palette.contentBackground,
            snow: self.snow,
            sun: self.sun,
            sidebar: palette.sidebarBackground,
            sheet: palette.contentBackground,
            card: .flat(palette.cardBackground, edge: edge),
            surface: ink.opacity(0.025),
            edge: edge,
            divider: palette.separator.opacity(0.5),
            text: ink,
            secondaryText: palette.secondaryText,
            tertiaryText: palette.tertiaryText,
            highlight: ink.opacity(0.85),
            highlightText: ink.opacity(0.8),
            highlightFill: ink.opacity(0.08),
            quietFill: ink.opacity(0.06),
            field: palette.elevatedCardBackground,
            fieldEdge: palette.cardBorder,
            data: palette.accent,
            tileGlyph: ink.opacity(0.8),
            selection: Self.mix(ink, 0.14, into: palette.cardBackground),
            switchOn: palette.accent,
            switchOnKnob: palette.accentForeground,
            switchOff: ink.opacity(0.16),
            switchOffKnob: self.switchOffKnob,
            removed: self.removed,
            added: self.added,
            destructive: palette.readableText(self.destructive),
            primaryAction: Action(body: .flat(palette.accent), label: palette.accentForeground),
            secondaryAction: Action(body: .flat(ink.opacity(0.08)), label: ink.opacity(0.9)),
            glow: self.glow,
            fieldGlow: self.fieldGlow
        )
    }

    /// Opaque, because a system list paints its selection as a solid fill and ignores transparency.
    private static func mix(_ ink: Color, _ share: Float, into surface: Color) -> Color {
        let environment = EnvironmentValues()
        let ink = ink.resolve(in: environment), surface = surface.resolve(in: environment)
        func channel(_ part: KeyPath<Color.Resolved, Float>) -> Double {
            Double(ink[keyPath: part] * share + surface[keyPath: part] * (1 - share))
        }
        return Color(.sRGB, red: channel(\.red), green: channel(\.green), blue: channel(\.blue))
    }
}
