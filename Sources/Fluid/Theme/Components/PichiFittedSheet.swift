import AppKit
import SwiftUI

/// The room a sheet can have on the screen under a window's title bar: what the menu bar and the Dock
/// leave free. A test puts a small screen here. FluidVoice's pop-ups need none of this: they never
/// grow past their window.
private struct PichiSheetRoomKey: EnvironmentKey {
    static var defaultValue: CGSize {
        guard let visible = NSScreen.main?.visibleFrame.size else { return CGSize(width: CGFloat.infinity, height: .infinity) }
        return CGSize(width: visible.width, height: visible.height - 52)
    }
}

extension EnvironmentValues {
    var pichiSheetRoom: CGSize {
        get { self[PichiSheetRoomKey.self] }
        set { self[PichiSheetRoomKey.self] = newValue }
    }
}

private struct PichiSheetHeight: ViewModifier {
    let minimum: CGFloat?
    let ideal: CGFloat?
    let maximum: CGFloat?
    @Environment(\.pichiSheetRoom) private var room

    func body(content: Content) -> some View {
        let room = self.room.height
        // Without a bound of its own the sheet gets one only on a screen too short for it.
        let tight = room < (self.ideal ?? self.minimum ?? 0)
        content.frame(minHeight: self.minimum.map { min($0, room) }, idealHeight: self.ideal.map { min($0, room) },
                      maxHeight: self.maximum.map { min($0, room) } ?? (tight ? room : nil))
    }
}

extension View {
    /// A sheet whose height follows its content between two bounds, neither above what the screen holds.
    /// The content must scroll.
    func pichiSheetHeight(min minimum: CGFloat? = nil, ideal: CGFloat? = nil, max maximum: CGFloat? = nil) -> some View {
        self.modifier(PichiSheetHeight(minimum: minimum, ideal: ideal, maximum: maximum))
    }
}
