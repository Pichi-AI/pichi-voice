import SwiftUI

/// One more item under Rename in a title's right-click menu, also usable in other menus for the same thing.
struct EditableTitleMenuAction {
    let title: String
    let systemImage: String
    var isEnabled = true
    let action: () -> Void

    var button: some View {
        Button(self.title, systemImage: self.systemImage, action: self.action)
            .disabled(!self.isEnabled)
    }
}

/// A shared, keyboard-accessible rename affordance. Enter or a click elsewhere saves;
/// Escape or losing focus any other way cancels.
private struct EditableTitleModifier: ViewModifier {
    let title: String
    let identity: String
    let enabled: Bool
    let editorFont: Font?
    let doubleClickEnabled: Bool
    let singleClickEnabled: Bool
    let submitUnchanged: Bool
    let menuAction: EditableTitleMenuAction?
    let onRename: (String) -> Void

    @State private var editing = false
    @State private var draft = ""
    @State private var restingHeight: CGFloat = 0
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.editableTitleDraft) private var keptDraft

    func body(content: Content) -> some View {
        Group {
            if self.editing {
                if let keptDraft {
                    MeetingTitleInput(
                        text: self.$draft,
                        owner: keptDraft,
                        resumed: keptDraft.field(for: self.identity)?.isTyped == true,
                        submit: self.commit,
                        cancel: self.cancel
                    )
                    .padding(.horizontal, 6)
                    .frame(height: max(self.restingHeight, 36))
                    .fluidFieldChrome(isFocused: true, padding: 0)
                    .background(OutsideClickMonitor(onClick: self.commitOrCancel))
                    .accessibilityLabel("Rename \(self.title)")
                } else {
                    TextField("Name", text: self.$draft)
                        .textFieldStyle(.plain)
                        .onSubmit(self.commit)
                        .font(self.editorFont)
                        .focused(self.$focused)
                        .padding(.horizontal, 6)
                        .frame(minHeight: max(self.restingHeight, 24))
                        .fluidFieldChrome(isFocused: self.focused, padding: 0)
                        .background(OutsideClickMonitor(onClick: self.commitOrCancel))
                        .accessibilityLabel("Rename \(self.title)")
                        .onKeyPress(.escape) {
                            self.cancel()
                            return .handled
                        }
                        .task {
                            // Wait until the native field is mounted before requesting focus.
                            await Task.yield()
                            guard !Task.isCancelled, self.editing else { return }
                            self.focused = true
                        }
                }
            } else {
                if self.singleClickEnabled {
                    HStack(alignment: .center, spacing: 8) {
                        content
                            .highPriorityGesture(TapGesture().onEnded { self.begin() })
                            .accessibilityAction(named: Text("Rename"), self.begin)
                        if self.enabled && self.isEnabled {
                            Button(action: self.begin) {
                                FluidPencilShape()
                                    .stroke(style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                                    .frame(width: 20, height: 20)
                            }
                            .fluidAction(size: .icon, quiet: true)
                            .help("Rename")
                            .accessibilityLabel("Rename \(self.title)")
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { self.restingHeight = $0 }
                } else if self.doubleClickEnabled {
                    content
                        .highPriorityGesture(TapGesture(count: 2).onEnded { self.begin() })
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { self.restingHeight = $0 }
                        .accessibilityAction(named: Text("Rename"), self.begin)
                } else {
                    content
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { self.restingHeight = $0 }
                        .accessibilityAction(named: Text("Rename"), self.begin)
                }
            }
        }
        .help(self.renameHelp)
        .contextMenu {
            Button(AppLocalization.text("Rename…"), systemImage: "pencil", action: self.begin)
                .disabled(!self.enabled)
            if let menuAction {
                menuAction.button
            }
        }
        .onChange(of: self.focused) { _, focused in
            if !focused { self.editing = false }
        }
        .onChange(of: self.identity) { _, _ in self.cancel() }
        .onChange(of: self.title) { _, _ in if self.keptDraft == nil { self.cancel() } }
        .onChange(of: self.enabled && self.isEnabled) { _, enabled in
            if !enabled { self.cancel() }
        }
        .modifier(EditableTitleDraftKeeper(
            id: self.identity,
            title: self.title,
            enabled: self.enabled && self.isEnabled,
            editing: self.$editing,
            draft: self.$draft
        ))
    }

    private var renameHelp: String {
        guard self.enabled else { return self.title }
        let key = self.singleClickEnabled ? "Click to rename. Enter saves; Escape cancels."
            : self.doubleClickEnabled ? "Double-click to rename. Enter saves; Escape cancels."
            : "Right-click for Rename. Enter saves; Escape cancels."
        return AppLocalization.text(key, locale: self.interfaceLocale)
    }

    private func begin() {
        guard self.enabled, self.isEnabled else { return }
        self.draft = self.title
        self.editing = true
    }

    private func cancel() {
        self.editing = false
        self.focused = false
    }

    private func commit() {
        guard self.editing, self.enabled, self.isEnabled else { return }
        let value = self.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        self.cancel()
        if self.submitUnchanged || value != self.title { self.onRename(value) }
    }

    /// Unlike Enter, clicking away never confirms an untouched title and never leaves an empty field open.
    private func commitOrCancel() {
        guard self.editing, self.enabled, self.isEnabled else { return }
        self.cancel()
        if let value = EditableTitleDraft.changedTitle(self.draft, original: self.title) { self.onRename(value) }
    }
}

/// AppKit keeps a text field focused when a click lands on something that can't take focus.
private struct OutsideClickMonitor: NSViewRepresentable {
    let onClick: () -> Void

    func makeNSView(context _: Context) -> MonitorView {
        MonitorView()
    }

    func updateNSView(_ view: MonitorView, context _: Context) {
        view.onClick = self.onClick
    }

    final class MonitorView: NSView {
        var onClick: () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            self.stopMonitoring()
            guard self.window != nil else { return }
            self.monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                if !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                    self.onClick()
                }
                return event
            }
        }

        deinit {
            self.stopMonitoring()
        }

        private func stopMonitoring() {
            guard let monitor else { return }
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

extension View {
    func editableTitle(
        _ title: String,
        id: String,
        enabled: Bool = true,
        editorFont: Font? = nil,
        doubleClickEnabled: Bool = true,
        singleClickEnabled: Bool = false,
        submitUnchanged: Bool = false,
        menuAction: EditableTitleMenuAction? = nil,
        onRename: @escaping (String) -> Void
    ) -> some View {
        self.modifier(EditableTitleModifier(
            title: title,
            identity: id,
            enabled: enabled,
            editorFont: editorFont,
            doubleClickEnabled: doubleClickEnabled,
            singleClickEnabled: singleClickEnabled,
            submitUnchanged: submitUnchanged,
            menuAction: menuAction,
            onRename: onRename
        ))
    }
}
