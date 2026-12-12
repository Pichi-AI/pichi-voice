import SwiftUI

/// Pichi: the surface behind a main sidebar row, drawn with theme roles. The parent's
/// `Color.primary` opacities vanish on brand surfaces and its white selected ink fails on light
/// accents. A hovered or pressed row gets the elevated fill and an outline, so it stays visible
/// when a brand gives the sidebar and elevated cards the same color.
struct MainSidebarRowSurface: View {
    let isSelected: Bool
    let isHighlighted: Bool
    let palette: AppTheme.Palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        shape
            .fill(self.isSelected ? self.palette.accent : (self.isHighlighted ? self.palette.elevatedCardBackground : .clear))
            .overlay {
                shape.strokeBorder(self.isHighlighted && !self.isSelected ? self.palette.secondaryText : .clear, lineWidth: 1)
            }
            .allowsHitTesting(false)
    }
}
