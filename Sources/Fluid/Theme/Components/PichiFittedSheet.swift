import AppKit
import SwiftUI

/// A sheet no larger than the window under it. With room it looks as before; in a shorter window the
/// illustrations go first, as in FluidVoice, and what still does not fit scrolls under the title.
struct PichiFittedSheet<Page: View>: View {
    let limit: CGSize?
    @ViewBuilder let page: (_ illustrated: Bool, _ scrolls: Bool) -> Page

    var body: some View {
        if let limit {
            PichiSizeProposal(size: limit) {
                ViewThatFits(in: .vertical) {
                    self.page(true, false)
                    self.page(false, false)
                    self.page(false, true)
                }
            }
        } else {
            self.page(true, false)
        }
    }
}

/// Proposes `size` to its content and takes the size the content chooses. A sheet is sized without a
/// proposal, so nothing inside it could otherwise know how much room there is.
struct PichiSizeProposal: Layout {
    let size: CGSize

    func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(self.size)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// The content as it is, or in a scroll view when it does not fit the height it gets.
struct PichiScrollIfNeeded<Content: View>: View {
    let scrolls: Bool
    let spacing: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        if self.scrolls {
            ScrollView {
                VStack(alignment: .leading, spacing: self.spacing) { self.content }
            }
        } else {
            self.content
        }
    }
}

extension View {
    /// Keeps `room` at the size a sheet over this view can have without leaving it.
    func pichiMeasuresRoom(_ room: Binding<CGSize?>) -> some View {
        self.onGeometryChange(for: CGSize.self) { proxy in
            CGSize(width: proxy.size.width - proxy.safeAreaInsets.leading - proxy.safeAreaInsets.trailing,
                   height: proxy.size.height - proxy.safeAreaInsets.top - proxy.safeAreaInsets.bottom)
        } action: { room.wrappedValue = $0 }
    }
}

/// The room a sheet can have on the screen under a window's title bar: what the menu bar and the Dock
/// leave free. A test puts a small screen here.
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

private struct PichiSheetFrame: ViewModifier {
    let width: CGFloat
    let height: CGFloat
    @Environment(\.pichiSheetRoom) private var room

    func body(content: Content) -> some View {
        content.frame(width: min(self.width, self.room.width), height: min(self.height, self.room.height))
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
    /// A sheet's size on a screen that holds it, smaller on one that does not. The content must scroll.
    func pichiSheetFrame(width: CGFloat, height: CGFloat) -> some View {
        self.modifier(PichiSheetFrame(width: width, height: height))
    }

    /// The same for a sheet whose height follows its content between two bounds.
    func pichiSheetHeight(min minimum: CGFloat? = nil, ideal: CGFloat? = nil, max maximum: CGFloat? = nil) -> some View {
        self.modifier(PichiSheetHeight(minimum: minimum, ideal: ideal, maximum: maximum))
    }
}

