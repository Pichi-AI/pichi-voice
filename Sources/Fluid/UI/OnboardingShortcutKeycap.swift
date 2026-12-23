import SwiftUI

/// A row wraps between shortcuts, keeping the keys in each chord together.
struct OnboardingShortcutKeycaps: View {
    let shortcuts: [String]
    let isPressed: Bool
    let isListening: Bool

    @Environment(\.theme) private var theme

    /// Our onboarding follows the window's theme, in light and dark.
    private var look: AppTheme.Look {
        self.theme.look
    }

    var body: some View {
        let spacing = self.theme.metrics.spacing
        let groups = self.shortcuts.map { ShortcutKeycaps.localizedCaps(for: $0, preservingModifierSides: true) }

        if groups.isEmpty {
            Text("No shortcut set")
                .font(self.theme.typography.bodySmallStrong)
                .foregroundStyle(self.look.secondaryText)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: spacing.md) { self.shortcutGroups(groups) }
                FlowLayout(spacing: spacing.sm) { self.shortcutGroups(groups) }
                    .id(self.shortcuts)
            }
            .offset(y: self.isPressed ? spacing.xs : 0)
            .environment(\.theme, .dark)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Dictation shortcut")
            .accessibilityValue(self.shortcuts.joined(separator: AppLocalization.text(" or ")))
        }
    }

    private func shortcutGroups(_ groups: [[String]]) -> some View {
        ForEach(groups.indices, id: \.self) { index in
            HStack(spacing: self.theme.metrics.spacing.xs) {
                if index > 0 {
                    Text("or")
                        .font(self.theme.typography.captionStrong)
                        .foregroundStyle(self.look.secondaryText)
                }
                ForEach(groups[index].indices, id: \.self) { key in
                    FluidKeycap(text: groups[index][key], isActive: self.isListening)
                }
            }
            .fixedSize()
        }
    }
}
