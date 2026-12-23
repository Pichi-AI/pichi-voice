import AppKit
import ApplicationServices
import Combine
import QuartzCore
import SwiftUI

/// Free rectangles around the editor, in AppKit screen coordinates. The whole
/// text field is protected, including when the popup grows or is dragged.
enum DictionaryCorrectionOverlayPlacement {
    static func appKitFrame(accessibilityFrame: CGRect, primaryScreenTop: CGFloat) -> CGRect {
        CGRect(x: accessibilityFrame.minX, y: primaryScreenTop - accessibilityFrame.maxY,
               width: accessibilityFrame.width, height: accessibilityFrame.height)
    }

    static func availableRegions(screen: CGRect, editor: CGRect) -> [CGRect] {
        let safe = screen.insetBy(dx: 10, dy: 10)
        let excluded = editor.insetBy(dx: -10, dy: -10).intersection(safe)
        guard !excluded.isNull else { return [safe] }
        return [
            CGRect(x: safe.minX, y: excluded.maxY, width: safe.width, height: max(0, safe.maxY - excluded.maxY)),
            CGRect(x: safe.minX, y: safe.minY, width: safe.width, height: max(0, excluded.minY - safe.minY)),
            CGRect(x: safe.minX, y: safe.minY, width: max(0, excluded.minX - safe.minX), height: safe.height),
            CGRect(x: excluded.maxX, y: safe.minY, width: max(0, safe.maxX - excluded.maxX), height: safe.height),
        ]
    }

    static func region(size: CGSize, screen: CGRect, editor: CGRect, minimumHeight: CGFloat) -> CGRect? {
        let regions = availableRegions(screen: screen, editor: editor).filter { $0.width >= size.width && $0.height >= minimumHeight }
        return regions.first { $0.height >= size.height } ?? regions.max { $0.height < $1.height }
    }

    static func frame(size: CGSize, screen: CGRect, editor: CGRect, manualTopLeft: CGPoint? = nil) -> CGRect? {
        guard size.width > 0, size.height > 0 else { return nil }
        let safe = screen.insetBy(dx: 10, dy: 10)
        guard size.width <= safe.width, size.height <= safe.height else { return nil }
        func clamped(_ point: CGPoint) -> CGRect {
            CGRect(x: min(max(point.x, safe.minX), safe.maxX - size.width),
                   y: min(max(point.y - size.height, safe.minY), safe.maxY - size.height),
                   width: size.width, height: size.height)
        }
        let excluded = editor.insetBy(dx: -10, dy: -10)
        if let manualTopLeft {
            let manual = clamped(manualTopLeft)
            if !manual.intersects(excluded) { return manual }
        }
        guard let region = region(size: size, screen: screen, editor: editor, minimumHeight: size.height) else { return nil }
        let x = min(max(editor.midX - size.width / 2, region.minX), region.maxX - size.width)
        let y: CGFloat
        if region.minY >= editor.maxY { y = region.minY }
        else if region.maxY <= editor.minY { y = region.maxY - size.height }
        else { y = min(max(editor.midY - size.height / 2, region.minY), region.maxY - size.height) }
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }
}

/// Only geometry is read. No text or selection content is copied into the popup.
@MainActor
final class DictionaryCorrectionEditorGeometry {
    private var cached: CGRect?
    /// The first answer decides where the window appears. It waits for one, but not for long.
    private(set) var isSettled = false
    private var pending = false
    private var generation = 0
    private var nextProbe = ContinuousClock.now

    func reset() {
        self.generation += 1
        self.cached = nil
        self.isSettled = false
        self.pending = false
        self.nextProbe = .now
    }

    func frame() -> CGRect? { self.cached }

    func refresh(_ changed: @escaping @MainActor () -> Void) {
        guard !self.pending, ContinuousClock.now >= self.nextProbe, let screen = NSScreen.screens.first else { return }
        self.pending = true
        let top = screen.frame.maxY, generation = self.generation
        if !self.isSettled {
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, self.generation == generation, !self.isSettled else { return }
                self.isSettled = true
                changed()
            }
        }
        Task { [weak self] in
            let result = await Self.probe()
            guard let self, self.generation == generation else { return }
            self.pending = false
            self.nextProbe = .now.advanced(by: .milliseconds(200))
            let frame = result.map { DictionaryCorrectionOverlayPlacement.appKitFrame(accessibilityFrame: $0, primaryScreenTop: top) }
            guard self.cached != frame || !self.isSettled else { return }
            self.isSettled = true
            self.cached = frame
            changed()
        }
    }

    @concurrent private static func probe() async -> CGRect? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.08)
        defer { AccessibilityMessagingTimeout.configure() }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        var element = unsafeBitCast(value, to: AXUIElement.self)
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        guard pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        do {
            var found: AXUIElement?
            for _ in 0..<5 {
                AXUIElementSetMessagingTimeout(element, 0.08)
                var role: CFTypeRef?, subrole: CFTypeRef?
                AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
                AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
                guard (subrole as? String) != (kAXSecureTextFieldSubrole as String) else { return nil }
                if [kAXTextAreaRole as String, kAXTextFieldRole as String, kAXComboBoxRole as String].contains(role as? String ?? "") {
                    found = element; break
                }
                var parent: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent) == .success,
                      let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
                element = unsafeBitCast(parent, to: AXUIElement.self)
            }
            guard let found else { return nil }
            element = found
        }
        var positionValue: CFTypeRef?, sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue,
              CFGetTypeID(positionValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var position = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(positionValue, to: AXValue.self), .cgPoint, &position),
              AXValueGetValue(unsafeBitCast(sizeValue, to: AXValue.self), .cgSize, &size),
              position.x.isFinite, position.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: position, size: size)
    }
}

private struct DictionaryCorrectionDragHandle: NSViewRepresentable {
    let began: () -> Void
    let ended: (CGRect) -> Void
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) { view.began = self.began; view.ended = self.ended }
    final class Handle: NSView {
        var began: (() -> Void)?
        var ended: ((CGRect) -> Void)?
        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            self.began?()
            window.performDrag(with: event)
            self.ended?(window.frame)
        }
        override func resetCursorRects() { self.addCursorRect(self.bounds, cursor: .openHand) }
    }
}

/// SwiftUI observes the collection while each row retains its existing session.
@MainActor
final class DictionaryCorrectionOverlayState: ObservableObject {
    @Published var sessions: [AutomaticDictionaryTrainingSession] = []
    @Published var progressGeneration: UInt64 = 0
    @Published var maximumListHeight: CGFloat = 420
    var chromeHeight: CGFloat = 120
}

/// Independent panels need the same live theme owner as the main window.
struct DictionaryCorrectionOverlayRoot: View {
    @ObservedObject private var settings = SettingsStore.shared
    let content: DictionaryCorrectionOverlayGroupView

    var body: some View {
        AdaptiveAppTheme(accent: self.settings.accentColor) { self.content }
    }
}

struct DictionaryCorrectionOverlayGroupView: View {
    @Environment(\.theme) private var theme

    @ObservedObject var state: DictionaryCorrectionOverlayState
    let onDismissAll: () -> Void
    let onDismissRow: (UUID) -> Void
    let onConfirmRow: (UUID) -> Void
    let onDragBegan: () -> Void
    let onDragEnded: (CGRect) -> Void
    let onIgnore: (UUID) -> Void
    let onFrequencyChange: (SettingsStore.AutomaticDictionarySuggestionFrequency) -> Void
    let onDisableSuggestions: () -> Void
    let onLayout: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var interfaceLocale
    @State private var heights: [UUID: CGFloat] = [:]
    @State private var progress: CGFloat = 1

    static func listHeight(_ rows: [CGFloat], limit: CGFloat) -> CGFloat {
        var height: CGFloat = 0
        for row in rows {
            let next = height + (height > 0 ? 1 : 0) + row
            if next > limit { return height > 0 ? height : limit }
            height = next
        }
        return height
    }

    /// Says once for all rows that they are saved.
    private var title: String { self.state.sessions.contains(where: \.isNewlySaved) ? "Saved to Dictionary" : "Personal Dictionary" }

    private var contentHeight: CGFloat {
        Self.listHeight(self.state.sessions.map { self.heights[$0.candidate.id] ?? ($0.isSavedCorrection ? 48 : 108) },
            limit: self.state.maximumListHeight)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "text.book.closed.fill").foregroundStyle(self.theme.palette.accentText)
                    Text(AppLocalization.text(self.title, locale: self.interfaceLocale)).font(self.theme.typography.bodySmallStrong)
                    Spacer()
                    Image(systemName: "hand.draw").font(self.theme.typography.caption)
                }
                .overlay { DictionaryCorrectionDragHandle(began: self.onDragBegan, ended: self.onDragEnded) }
                .help("Drag to move this notification")
                Button(action: self.onDismissAll) {
                    Image(systemName: "xmark").font(.fluidSystem(size: 10, weight: .semibold))
                        .frame(width: 24, height: 24).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Close notification. Saved words stay in the dictionary.")
                .accessibilityLabel("Close notification")
                .disabled(self.state.sessions.contains(where: \.isUndoingSavedCorrection))
            }
            .foregroundStyle(self.theme.palette.secondaryText)
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 4)
            HStack(spacing: 10) {
                Text("Recognized").frame(maxWidth: .infinity, alignment: .leading)
                Text("Your correction").frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(self.theme.typography.captionSmall)
            .foregroundStyle(self.theme.palette.secondaryText)
            .padding(.horizontal, 14).padding(.top, 4)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(self.state.sessions, id: \.candidate.id) { session in
                        AutomaticDictionaryCorrectionOverlayView(session: session, displayDuration: 10,
                            onDismiss: { self.onDismissRow(session.candidate.id) },
                            onConfirm: { self.onConfirmRow(session.candidate.id) },
                            onIgnore: { self.onIgnore(session.candidate.id) },
                            onFrequencyChange: self.onFrequencyChange, onDisableSuggestions: self.onDisableSuggestions,
                            grouped: true)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("DictionaryCorrection.Row." + session.candidate.id.uuidString)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if self.state.sessions.contains(where: { $0.candidate.id == session.candidate.id }),
                               self.heights[session.candidate.id] != height {
                                self.heights[session.candidate.id] = height
                                self.onLayout()
                            }
                        }
                        if session.candidate.id != self.state.sessions.last?.candidate.id {
                            Divider().overlay(self.theme.palette.separator).padding(.horizontal, 14)
                        }
                    }
                }
            }
            .frame(height: self.contentHeight)
            GeometryReader { proxy in
                Capsule().fill(self.theme.palette.accent)
                    .frame(width: proxy.size.width * self.progress, height: 2)
            }
            .frame(height: 3).padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 12)
            .accessibilityLabel("Time until notification closes")
            .accessibilityValue(Double(self.progress).formatted(.percent.precision(.fractionLength(0)).locale(self.interfaceLocale)))
        }
        .frame(width: 500)
        .onGeometryChange(for: CGFloat.self) { $0.size.height - self.contentHeight } action: { height in
            if height > 0, self.state.chromeHeight != height {
                self.state.chromeHeight = height
                self.onLayout()
            }
        }
        .background(self.theme.palette.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(self.theme.palette.cardBorder, lineWidth: 1).allowsHitTesting(false) }

        .onAppear { self.restartProgress() }
        .onChange(of: self.state.progressGeneration) { _, _ in self.restartProgress() }
        .onChange(of: self.state.sessions.map(\.candidate.id)) { _, ids in
            self.heights = self.heights.filter { ids.contains($0.key) }
        }
    }

    private func restartProgress() {
        var transaction = Transaction(); transaction.disablesAnimations = true
        withTransaction(transaction) { self.progress = 1 }
        guard !self.reduceMotion else { return }
        DispatchQueue.main.async {
            withAnimation(.linear(duration: 10)) { self.progress = 0 }
        }
    }
}

extension DictionaryAudioLearningService.SavedCorrection {
    var noticeStatus: String {
        if self.protectedSpelling, self.audioWasSaved || !self.wasAlreadyPresent {
            return self.audioWasSaved ? "Word and audio saved without automatic replacement." : "Word saved without automatic replacement."
        }
        if self.wasAlreadyPresent { return "Already in Dictionary" }
        if self.audioWasSaved { return "Word and audio saved" }
        return self.addedTrigger == nil ? "Word saved. Audio clip not saved." : "Spelling saved for future dictations."
    }
}

extension AutomaticDictionaryTrainingSession {
    var isNewlySaved: Bool { self.savedCorrection?.wasAlreadyPresent == false && !self.isSaveUndone && !self.didUndoSavedCorrection }

    /// The full outcome of a saved row. Pointing at the words shows it.
    var outcome: String {
        if self.didUndoSavedCorrection || self.isSaveUndone { return self.successTitle }
        return self.savedCorrection?.noticeStatus ?? self.successTitle
    }

    /// nil when the title of the window says it already.
    var ownOutcome: String? {
        guard self.isNewlySaved, let receipt = self.savedCorrection, !receipt.protectedSpelling,
              receipt.audioWasSaved || receipt.addedTrigger != nil else { return self.outcome }
        return nil
    }
}

/// One saved correction in one line. The window names the columns and the outcome once for all of them.
struct DictionaryCorrectionSavedRow: View {
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var interfaceLocale
    @ObservedObject var session: AutomaticDictionaryTrainingSession
    let onConfirm: () -> Void

    private var warnings: [String] {
        [self.session.repeatFailed ? "Could not confirm changes to the other occurrences." : nil,
         self.session.isUndoIncomplete ? "Some words in the text could not be put back. Return to that field and try again, or correct them there." : nil,
         self.session.archiveWarning,
         self.session.hasError ? self.session.statusMessage : nil].compactMap(\.self)
    }

    private func text(_ key: String) -> String { AppLocalization.text(key, locale: self.interfaceLocale) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(verbatim: self.session.candidate.heardText)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(verbatim: self.session.candidate.correctedText)
                        .fontWeight(.semibold)
                        .foregroundStyle(self.theme.palette.accentText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(self.text(self.session.outcome))
                    self.actions
                }
                .frame(maxWidth: .infinity)
            }
            .font(self.theme.typography.bodySmall)
            .fixedSize(horizontal: false, vertical: true)
            if let outcome = self.session.ownOutcome {
                Text(self.text(outcome))
                    .font(self.theme.typography.captionSmall)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(self.warnings, id: \.self) { warning in
                Text(self.text(warning))
                    .font(self.theme.typography.captionSmall)
                    .foregroundStyle(self.theme.palette.readableText(self.theme.palette.warning))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if self.session.canUndo {
            self.icon("arrow.uturn.backward", action: self.session.undoSavedCorrection)
                .help(self.text(self.session.undoesOnlyRepeats
                    ? "Puts back the words changed in the other places. The dictionary stays as it is."
                    : "Removes this save and puts back the words changed in the other places."))
                .accessibilityLabel(self.text(self.session.undoesOnlyRepeats ? "Undo replacements" : "Undo dictionary save"))
                .disabled(self.session.isUndoingSavedCorrection)
        }
        if !self.session.didUndoSavedCorrection {
            self.icon("text.book.closed", action: self.session.openSavedDictionary)
                .help("Listen to or manage this word in the dictionary")
                .accessibilityLabel("Open Dictionary")
                .disabled(self.session.isUndoingSavedCorrection)
        }
        self.icon("checkmark", action: self.onConfirm)
            .help("Keep this save and dismiss its notification")
            .accessibilityLabel("Done")
            .disabled(self.session.isUndoingSavedCorrection || self.session.hasError)
    }

    private func icon(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(self.theme.typography.caption)
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(self.theme.palette.secondaryText)
        .accessibilityIdentifier("DictionaryCorrection." + name)
    }
}

extension DictionaryCorrectionOverlayController {
    /// A submitted message or closed window often has no AX geometry by the time a save completes.
    /// A window that is already open or was moved by hand stays where it is.
    func showAtScreenEdge(_ panel: NSPanel, hostingView: NSView, topLeft: CGPoint? = nil) {
        let topLeft = topLeft ?? (panel.isVisible ? CGPoint(x: panel.frame.minX, y: panel.frame.maxY) : nil)
        let own = topLeft.flatMap { point in NSScreen.screens.first { $0.frame.contains(CGPoint(x: point.x, y: point.y - 1)) } }
        guard let screen = own ?? NSScreen.main ?? NSScreen.screens.first else { return }
        // No field limits the list here.
        if self.state.maximumListHeight != 420 { self.state.maximumListHeight = 420 }
        hostingView.layoutSubtreeIfNeeded()
        let size = hostingView.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        let frame = DictionaryCorrectionOverlayPlacement.edgeFrame(size: size, screen: screen.visibleFrame, topLeft: own == nil ? nil : topLeft)
        hostingView.frame = CGRect(origin: .zero, size: frame.size)
        panel.setFrame(frame, display: true)
        panel.alphaValue = 1
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}

extension DictionaryCorrectionOverlayPlacement {
    static func edgeFrame(size: CGSize, screen: CGRect, topLeft: CGPoint? = nil) -> CGRect {
        let safe = screen.insetBy(dx: 12, dy: 12)
        let width = min(ceil(size.width), safe.width), height = min(ceil(size.height), safe.height)
        let corner = CGPoint(x: safe.maxX - width, y: safe.maxY - height)
        guard let topLeft else { return CGRect(origin: corner, size: .init(width: width, height: height)) }
        return CGRect(x: min(max(topLeft.x, safe.minX), corner.x),
            y: min(max(topLeft.y - height, safe.minY), corner.y),
            width: width,
            height: height)
    }
}
