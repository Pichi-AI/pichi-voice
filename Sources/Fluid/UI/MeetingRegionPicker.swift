#if os(macOS)
import AppKit

/// An explicit, temporary choice. No screen images or global input monitors.
@MainActor
enum MeetingRegionPicker {
    private static var current: MeetingRegionPanel?

    static func select(displayID: UInt32) async -> CGRect? {
        guard !Task.isCancelled, self.current == nil, displayID != 0,
              let display = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
              }) else { return nil }
        let panel = MeetingRegionPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.worksWhenModal = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.setFrame(display.frame, display: false)
        let view = MeetingRegionView(frame: CGRect(origin: .zero, size: display.frame.size))
        panel.contentView = view
        self.current = panel
        defer { self.current = nil }
        let selected = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CGRect?, Never>) in
                panel.showPicker(view) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            Task { @MainActor [weak panel] in panel?.cancelSelection() }
        }
        return Task.isCancelled ? nil : selected
    }
}

@MainActor
private final class MeetingRegionPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    func showPicker(_ view: MeetingRegionView, completion: @escaping (CGRect?) -> Void) {
        view.onFinish = { [weak self] result in
            if let self {
                self.orderOut(nil)
                self.close()
            }
            completion(result)
        }
        for name in [NSApplication.didChangeScreenParametersNotification, NSApplication.didResignActiveNotification,
                     NSApplication.willTerminateNotification, NSApplication.didHideNotification] {
            NotificationCenter.default.addObserver(view, selector: #selector(view.interrupted(_:)), name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            view,
            selector: #selector(view.interrupted(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        self.makeKeyAndOrderFront(nil)
        if !self.isKeyWindow || !self.makeFirstResponder(view) { self.cancelSelection() }
    }

    func cancelSelection() { (self.contentView as? MeetingRegionView)?.cancelOperation(nil) }

    override func resignKey() {
        super.resignKey()
        self.cancelSelection()
    }
}

/// Both the input surface and SCStreamConfiguration.sourceRect use local points from the upper left.
@MainActor
final class MeetingRegionView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var onFinish: ((CGRect?) -> Void)?
    private var anchor: CGPoint?
    private var selection: CGRect?
    private let hint = AppLocalization.text("Drag to select an area. Press Esc to cancel.")

    static func rectangle(from start: CGPoint, to end: CGPoint, size: CGSize) -> CGRect? {
        guard [start.x, start.y, end.x, end.y, size.width, size.height].allSatisfy({ $0.isFinite }),
              size.width >= 32, size.height >= 32 else { return nil }
        let x = max(0, min(start.x, end.x)).rounded(.up)
        let y = max(0, min(start.y, end.y)).rounded(.up)
        let width = min(size.width, max(start.x, end.x)).rounded(.down) - x
        let height = min(size.height, max(start.y, end.y)).rounded(.down) - y
        guard width >= 32, height >= 32 else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    @objc func interrupted(_ notification: Notification) { self.finish(nil) }
    override func resetCursorRects() { self.addCursorRect(self.bounds, cursor: .crosshair) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { self.begin(at: self.convert(event.locationInWindow, from: nil)) }
    override func mouseDragged(with event: NSEvent) { self.update(at: self.convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) { self.complete(at: self.convert(event.locationInWindow, from: nil)) }
    override func rightMouseDown(with event: NSEvent) { self.cancelOperation(nil) }
    override func cancelOperation(_ sender: Any?) { self.finish(nil) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { self.cancelOperation(nil) } else { super.keyDown(with: event) }
    }

    func begin(at point: CGPoint) {
        self.anchor = point
        self.selection = nil
        self.needsDisplay = true
    }

    private func update(at point: CGPoint) {
        guard let anchor else { return }
        self.selection = Self.rectangle(from: anchor, to: point, size: self.bounds.size)
        self.needsDisplay = true
    }

    func complete(at point: CGPoint) {
        self.update(at: point)
        self.anchor = nil
        if let selection { self.finish(selection) }
    }

    private func finish(_ rect: CGRect?) {
        guard let callback = self.onFinish else { return }
        self.onFinish = nil
        callback(rect)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        NSColor.black.withAlphaComponent(0.42).setFill()
        self.bounds.fill()
        if let selection {
            NSColor.clear.setFill()
            selection.fill(using: .copy)
            NSColor.white.setStroke()
            let outline = NSBezierPath(rect: selection.insetBy(dx: -1, dy: -1))
            outline.lineWidth = 2
            outline.stroke()
            return
        }
        let label = NSAttributedString(string: self.hint, attributes: [
            .font: NSFont.fluidSystemFont(ofSize: 15, weight: .medium), .foregroundColor: NSColor.white,
        ])
        let size = label.size()
        let box = CGRect(x: (self.bounds.width - size.width) / 2, y: 56, width: size.width, height: size.height)
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: box.insetBy(dx: -16, dy: -10), xRadius: 14, yRadius: 14).fill()
        label.draw(in: box)
    }
}
#endif
