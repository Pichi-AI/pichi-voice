import Foundation

/// Pichi: why a live preview row on the Overlay page can show nothing with the other choices there, or nil when it
/// works. The page switches the row off and shows this in place of its description.
enum OverlayPreviewSettingNote {
    static func livePreview(position: SettingsStore.OverlayPosition, size: SettingsStore.OverlaySize) -> String? {
        guard position == .bottom, !BottomOverlayView.LayoutConstants.get(for: size).showsPreview else { return nil }
        return AppLocalization.text("This overlay size has no room for text. Choose a larger one to see it.")
    }

    static func previewLength(
        position: SettingsStore.OverlayPosition,
        size: SettingsStore.OverlaySize,
        livePreviewEnabled: Bool
    ) -> String? {
        if let note = self.livePreview(position: position, size: size) { return note }
        return livePreviewEnabled ? nil : AppLocalization.text("Turn on Live Preview to use this setting.")
    }
}
