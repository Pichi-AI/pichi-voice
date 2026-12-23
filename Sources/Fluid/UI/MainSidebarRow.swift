import SwiftUI

enum MainSidebarLayout {
    static let expandedWidth: CGFloat = 264
    static let collapsedWidth: CGFloat = 56
    static let transition: Animation = .timingCurve(0.23, 1, 0.32, 1, duration: 0.1)
}

/// The icon column keeps the same position in both sidebar states.
struct MainSidebarLabel: View {
    @Environment(\.theme) private var theme
    let title: String
    let systemImage: String
    let isCollapsed: Bool
    var isSelected = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: self.systemImage)
                .symbolRenderingMode(.hierarchical)
                .frame(width: 20, height: 20)
                .foregroundStyle(self.isSelected ? self.theme.palette.accentForeground : self.theme.palette.secondaryText)
                .accessibilityHidden(true)

            if !self.isCollapsed {
                Text(self.title)
                    .foregroundStyle(self.isSelected ? self.theme.palette.accentForeground : self.theme.palette.primaryText)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .font(self.theme.typography.sidebarItem)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct MainSidebarButtonStyle: ButtonStyle {
    @Environment(\.theme) private var theme
    var isSelected = false
    var highlightInset: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        MainSidebarButtonSurface(
            label: configuration.label,
            isSelected: self.isSelected,
            isPressed: configuration.isPressed,
            highlightInset: self.highlightInset,
            palette: self.theme.palette
        )
    }
}

private struct MainSidebarButtonSurface<Label: View>: View {
    let label: Label
    let isSelected: Bool
    let isPressed: Bool
    let highlightInset: CGFloat
    let palette: AppTheme.Palette
    @State private var isHovered = false

    var body: some View {
        self.label
            .background(
                MainSidebarRowSurface(
                    isSelected: self.isSelected,
                    isHighlighted: self.isPressed || self.isHovered,
                    palette: self.palette
                )
                .padding(self.highlightInset)
            )
            .onHover { self.isHovered = $0 }
    }
}
