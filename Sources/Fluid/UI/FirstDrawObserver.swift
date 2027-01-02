import AppKit
import SwiftUI

/// Finish mounting a page after its first draw, unless it has already left the window.
struct FirstDrawObserver: NSViewRepresentable {
    let action: () -> Void

    final class Frame: NSView {
        var action: (() -> Void)?

        override func hitTest(_: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, let action = self.action else { return }
                self.action = nil
                action()
            }
        }
    }

    func makeNSView(context _: Context) -> Frame { Frame() }

    func updateNSView(_ view: Frame, context _: Context) {
        view.action = self.action
        view.needsDisplay = true
    }

    static func dismantleNSView(_ view: Frame, coordinator _: ()) { view.action = nil }
}
