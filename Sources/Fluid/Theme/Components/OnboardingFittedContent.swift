import SwiftUI

/// Fits the page above its fixed navigation footer. On the Mac, a window so short that the page's text
/// would become unreadable stops the scaling at `smallestScale` and scrolls instead.
struct OnboardingFittedContent<Content: View>: View {
    let width: CGFloat
    var heightAnimation: Animation? = nil
    @ViewBuilder let content: () -> Content
    @State private var measuredHeight: CGFloat = 1

    #if os(macOS)
    static var smallestScale: CGFloat { 0.72 }
    #else
    /// An iPhone or iPad fits the whole page, as before.
    static var smallestScale: CGFloat { 0 }
    #endif

    static func scale(content: CGSize, in room: CGSize) -> CGFloat {
        let widthFit = min(1, room.width / max(1, content.width))
        let heightFit = room.height / max(1, content.height)
        return max(0, max(min(widthFit, heightFit), min(widthFit, self.smallestScale)))
    }

    var body: some View {
        GeometryReader { geometry in
            let scale = Self.scale(content: CGSize(width: self.width, height: self.measuredHeight), in: geometry.size)
            #if os(macOS)
            // One scroll view in every window keeps the page's state when the window is resized.
            ScrollView(.vertical) {
                self.page(scale: scale, width: geometry.size.width,
                          height: max(geometry.size.height, self.measuredHeight * scale))
            }
            .scrollBounceBehavior(.basedOnSize)
            // A page that fits keeps the glows that reach past it, as before.
            .scrollClipDisabled(self.measuredHeight * scale <= geometry.size.height + 0.5)
            #else
            self.page(scale: scale, width: geometry.size.width, height: geometry.size.height)
            #endif
        }
    }

    private func page(scale: CGFloat, width: CGFloat, height: CGFloat) -> some View {
        self.content()
            .frame(width: self.width)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                GeometryReader { contentGeometry in
                    Color.clear.preference(key: OnboardingContentHeightKey.self, value: contentGeometry.size.height)
                }
            }
            .onPreferenceChange(OnboardingContentHeightKey.self) { height in
                guard abs(height - self.measuredHeight) > 0.5 else { return }
                withAnimation(self.measuredHeight > 1 ? self.heightAnimation : nil) {
                    self.measuredHeight = height
                }
            }
            .scaleEffect(scale)
            .frame(width: width, height: height)
    }
}

private struct OnboardingContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 1
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
