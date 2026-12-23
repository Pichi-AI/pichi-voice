import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

enum CommandModeRecordingOwnershipPolicy {
    static func ownsRecording(after outcome: AudioCaptureStartOutcome, isRunning: Bool) -> Bool {
        outcome == .started && isRunning
    }

    static func shouldStopOnDeactivate(ownsRecording: Bool, isRunning: Bool) -> Bool {
        ownsRecording && isRunning
    }

    static func shouldStopAfterStart(ownsRecording: Bool, isPresentationActive: Bool) -> Bool {
        ownsRecording && !isPresentationActive
    }
}

struct CommandModeView: View {
    @ObservedObject var service: CommandModeService
    let isActive: Bool
    @EnvironmentObject var appServices: AppServices
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var chatStore = ChatHistoryStore.shared
    @Environment(\.theme) private var theme
    @Environment(\.fluidPagePrewarmState) private var prewarmState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var onClose: (() -> Void)?

    @AppStorage("CommandHistoryInspectorVisible", store: PrivateProfileDefaults.shared) private var prefersHistoryVisible = true
    @State private var compactHistoryPresented = false
    @State private var drafts = CommandSessionDrafts()
    @State private var showingArchiveLimit = false
    @State private var showModelPicker = false
    @State private var modelOptions: [CommandModelOption] = []
    @State private var selectedModelProviderID = ""
    @State private var selectedModelID = ""
    @State private var ownsASRRecording = false
    @State private var privateCapture: PrivateDirectDictationCapture?
    @State private var isASRStartPending = false
    @State private var isASRStopPending = false
    @State private var recordingSessionID: String?
    @State private var isSubmissionPending = false
    @State private var isPresentationActive = false
    @State private var followsLatestMessage = true
    @State private var isUserScrolling = false
    @State private var isThinkingExpanded = false
    @State private var attachments: [String: CommandImageAttachment] = [:]
    @State private var attachmentError: String?
    @State private var isDropTargeted = false
    @FocusState private var composerFocused: Bool

    private var asr: ASRService {
        self.appServices.asr
    }

    private var inputText: Binding<String> {
        Binding(
            get: { self.drafts.text(for: self.service.currentChatID) },
            set: { self.drafts.set($0, for: self.service.currentChatID) }
        )
    }

    private var attachment: CommandImageAttachment? {
        self.service.currentChatID.flatMap { self.attachments[$0] }
    }

    private var selectedModelDoesAcceptImages: Bool? {
        self.modelOptions.first { $0.providerID == self.selectedModelProviderID && $0.modelID == self.selectedModelID }?.doesAcceptImages
    }

    private var attachmentBlockingReason: String? {
        if self.selectedModelDoesAcceptImages == false { return AppLocalization.text("The selected model can't view images") }
        return self.sessionBlockingReason
    }

    private var isPrewarming: Bool {
        self.prewarmState?.isPrewarming == true
    }

    var body: some View {
        GeometryReader { geometry in
            let isWide = geometry.size.width >= CommandWorkspaceLayout.dockedHistoryMinimumWidth
            let dockedHistory = CommandWorkspaceLayout.showsDockedHistory(width: geometry.size.width, preferred: self.prefersHistoryVisible)
            let overlayHistory = !isWide && self.compactHistoryPresented
            VStack(spacing: 0) {
                ZStack(alignment: .trailing) {
                    self.workspace
                        .padding(.trailing, dockedHistory ? CommandWorkspaceLayout.sidebarWidth : 0)
                        .allowsHitTesting(!overlayHistory)
                        .disabled(overlayHistory)
                        .accessibilityHidden(overlayHistory)
                    if overlayHistory {
                        Button { self.compactHistoryPresented = false } label: {
                            self.theme.palette.windowBackground.opacity(0.65)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(AppLocalization.text("Close session history"))
                    }
                    if dockedHistory || overlayHistory {
                        CommandSessionSidebar(
                            canChangeSession: self.canChangeSession,
                            blockingReason: self.sessionBlockingReason,
                            onNewSession: self.newSession,
                            onSelect: { id in
                                guard self.canChangeSession, self.service.switchToChat(id: id) else { return }
                                self.compactHistoryPresented = false
                                if !isWide { self.composerFocused = true }
                            },
                            onArchive: self.archiveSession,
                            onRestore: { id in
                                guard self.canChangeSession else { return }
                                self.service.restoreChat(id: id)
                            }
                        )
                        .frame(width: min(CommandWorkspaceLayout.sidebarWidth, geometry.size.width))
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(self.theme.palette.separator)
                                .frame(width: 1)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
            }
            .fluidPageActions {
                self.headerView(historyVisible: dockedHistory || overlayHistory, isWide: isWide)
            }
            .onChange(of: isWide) { _, _ in self.compactHistoryPresented = false }
        }
        .background(self.theme.palette.contentBackground)
        .clipped()
        .onFluidPagePresented { self.updatePresentationActivity(self.isActive) }
        .onDisappear {
            guard !self.isPrewarming else { return }
            self.updatePresentationActivity(false)
        }
        .onChange(of: self.isActive) { _, active in self.updatePresentationActivity(active) }
        .onReceive(NotificationCenter.default.publisher(for: PrivateProfileService.willConceal)) { _ in
            self.showModelPicker = false
            self.compactHistoryPresented = false
            self.composerFocused = false
        }
        .onChange(of: self.compactHistoryPresented) { _, presented in
            if presented { self.composerFocused = false }
        }
        .onChange(of: self.asr.isRunning) { _, running in
            if !running { self.ownsASRRecording = false }
        }
        .onChange(of: self.service.currentChatID) { _, _ in
            self.followsLatestMessage = true
            self.isThinkingExpanded = false
        }
        .onChange(of: self.chatStore.sessions.map(\.id)) { _, ids in self.drafts.retain(sessionIDs: ids) }
        .onReceive(self.settings.objectWillChange.debounce(for: .milliseconds(80), scheduler: RunLoop.main)) { _ in
            if self.isPresentationActive { self.refreshModelCatalog() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if self.isPresentationActive { self.refreshModelCatalog() }
        }
        .onChange(of: self.canChangeSession) { _, canChange in
            if !canChange { self.showModelPicker = false }
        }
        .alert("Archive is full", isPresented: self.$showingArchiveLimit) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Restore a session from Archived before archiving another.")
        }
    }

    // MARK: - Workspace

    private var workspace: some View {
        VStack(spacing: 0) {
            self.chatArea
            if let pending = self.service.pendingCommand {
                self.pendingCommandView(pending)
                    .commandImageConsent(pending, service: self.service) // Pichi: the first image waits for consent
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, FluidPageLayout.inset)
                    .padding(.bottom, 12)
            }
            self.inputArea
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, FluidPageLayout.inset)
                .padding(.bottom, 16)
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: \.isFileURL), self.attachmentBlockingReason == nil else { return false }
            self.attachImage(at: url)
            return true
        } isTargeted: { self.isDropTargeted = $0 }
    }

    private func headerView(historyVisible: Bool, isWide: Bool) -> some View {
        Group {
            if !historyVisible {
                Button(action: self.newSession) {
                    Label {
                        Text("New session")
                    } icon: {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 17, weight: .regular))
                            .symbolRenderingMode(.monochrome)
                    }
                }
                .disabled(!self.canChangeSession)
                .help(self.sessionBlockingReason ?? AppLocalization.text("New session"))
                .accessibilityLabel(AppLocalization.text("New session"))
            }
            Button { self.toggleHistory(isWide: isWide) } label: {
                Label("Sessions", systemImage: historyVisible ? "rectangle.righthalf.inset.filled" : "sidebar.right")
                    .foregroundStyle(historyVisible ? self.theme.palette.accentText : self.theme.palette.primaryText)
            }
            .help(AppLocalization.text(historyVisible ? "Hide sessions" : "Show sessions"))
            .accessibilityLabel(AppLocalization.text(historyVisible ? "Hide sessions" : "Show sessions"))
        }
    }

    private var chatArea: some View {
        ScrollViewReader { proxy in
            FluidScrollView {
                if self.service.conversationHistory.isEmpty && !self.service.isProcessing {
                    self.emptyState
                        .frame(maxWidth: .infinity)
                        .padding(.top, 56)
                        .padding(.horizontal, FluidPageLayout.inset)
                } else {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        if let session = self.chatStore.currentSession {
                            Text(session.title)
                                .font(self.theme.typography.sectionTitle)
                                .editableTitle(session.title, id: session.id, enabled: self.canChangeSession) {
                                    self.chatStore.renameChat(id: session.id, to: $0)
                                }
                        }
                        ForEach(self.service.conversationHistory) { message in
                            CommandMessageView(message: message, onExpand: { self.followsLatestMessage = false })
                                .id(message.id)
                        }
                        if self.service.isProcessing {
                            self.processingIndicator
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, FluidPageLayout.inset)
                    .padding(.vertical, 24)
                }
            }
            .onScrollPhaseChange { _, phase in
                self.isUserScrolling = phase == .interacting || phase == .decelerating
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY < 80
            } action: { _, nearBottom in
                if self.isUserScrolling { self.followsLatestMessage = nearBottom }
            }
            .onChange(of: self.service.conversationHistory.count) { _, _ in
                if self.followsLatestMessage { self.scrollToBottom(proxy) }
            }
            .onChange(of: self.service.currentChatID) { _, _ in self.scrollToBottom(proxy) }
            .onChange(of: self.service.isProcessing) { _, processing in
                if processing { self.isThinkingExpanded = false }
                if self.followsLatestMessage { self.scrollToBottom(proxy) }
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentSize.height
            } action: { _, _ in
                // Follow rendered block heights, including deferred Markdown, not individual tokens.
                if self.followsLatestMessage { self.scrollToBottom(proxy) }
            }
            .onAppear { self.scrollToBottom(proxy) }
            .overlay(alignment: .bottom) {
                if !self.followsLatestMessage {
                    Button {
                        self.followsLatestMessage = true
                        self.scrollToBottom(proxy)
                    } label: {
                        Label("Latest", systemImage: "arrow.down")
                    }
                    .fluidGlassAction()
                    .padding(.bottom, 8)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "terminal")
                .font(self.theme.typography.titleIcon)
                .foregroundStyle(self.theme.palette.secondaryText)
            Text("What would you like to do?")
                .font(self.theme.typography.title)
            Text("Ask a question, work with files, or run a command on your Mac.")
                .font(self.theme.typography.body)
                .foregroundStyle(self.theme.palette.secondaryText)
            VStack(alignment: .leading, spacing: 8) {
                self.suggestion("List files in my Downloads folder", icon: "folder")
                self.suggestion("Show my Mac’s storage usage", icon: "internaldrive")
                self.suggestion("Explain how to check a Git repository’s status", icon: "chevron.left.forwardslash.chevron.right")
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func suggestion(_ text: String, icon: String) -> some View {
        Button {
            self.inputText.wrappedValue = AppLocalization.text(text)
            self.composerFocused = true
        } label: {
            Label(AppLocalization.text(text), systemImage: icon)
                .font(self.theme.typography.bodySmall)
                .multilineTextAlignment(.leading)
                .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
        .foregroundStyle(self.theme.palette.secondaryText)
        .help(AppLocalization.text("Add this example to your message"))
    }

    private var processingIndicator: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                if self.reduceMotion {
                    Image(systemName: "ellipsis")
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(self.currentStepLabel)
                    .font(self.theme.typography.bodySmall)
                    .lineLimit(2)
            }
            .foregroundStyle(self.theme.palette.secondaryText)
            if self.settings.showThinkingTokens, !self.service.streamingThinkingText.isEmpty {
                DisclosureGroup("Thinking", isExpanded: self.$isThinkingExpanded) {
                    FluidScrollView {
                        Text(self.service.streamingThinkingText)
                            .font(self.theme.typography.bodySmall)
                            .foregroundStyle(self.theme.palette.secondaryText)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 150)
                }
                .font(self.theme.typography.caption)
            }
            if !self.service.streamingText.isEmpty {
                CommandMarkdownContent(text: self.service.streamingText)
            }
        }
    }

    private var currentStepLabel: String {
        guard let step = self.service.currentStep else { return AppLocalization.text("Working…") }
        switch step {
        case .thinking: return AppLocalization.text(self.service.streamingText.isEmpty ? "Thinking…" : "Writing…")
        case let .checking(command): return AppLocalization.format("Checking · %@", String(command.prefix(90)))
        case let .executing(command): return AppLocalization.format("Running · %@", String(command.prefix(90)))
        case .verifying: return AppLocalization.text("Verifying…")
        case let .completed(success): return AppLocalization.text(success ? "Done" : "Stopped")
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            guard self.followsLatestMessage else { return }
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }

    // MARK: - Approval

    private func pendingCommandView(_ pending: CommandModeService.PendingCommand) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Review command", systemImage: "checkmark.shield")
                .font(self.theme.typography.bodyStrong)
            if let purpose = pending.purpose {
                Text(purpose).font(self.theme.typography.bodySmall).foregroundStyle(self.theme.palette.secondaryText)
            }
            FluidScrollView {
                Text(pending.command)
                    .font(.fluidSystem(size: 13, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 88)
            if let directory = pending.workingDirectory {
                Text(directory).font(self.theme.typography.caption).foregroundStyle(self.theme.palette.secondaryText).lineLimit(1)
            }
            FluidGlassControlGroup {
                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel") {
                        guard self.service.pendingCommand?.id == pending.id, !self.service.isProcessing else { return }
                        self.service.cancelPendingCommand()
                    }.fluidGlassAction(quiet: true)
                    Button {
                        Task {
                            guard self.service.pendingCommand?.id == pending.id, !self.service.isProcessing else { return }
                            await self.service.confirmAndExecute()
                        }
                    } label: {
                        Label("Run command", systemImage: "play.fill")
                    }
                    .fluidGlassAction(prominent: true)
                }
            }
        }
        .padding(16)
        .background(self.theme.palette.elevatedCardBackground, in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(self.theme.palette.separator) }
    }

    // MARK: - Composer

    private var inputArea: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let issue = self.settings.commandModeReadinessIssue {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(self.theme.palette.primaryText)
                    Text(issue).font(self.theme.typography.caption)
                }
                .foregroundStyle(self.theme.palette.secondaryText)
            }
            VStack(alignment: .leading, spacing: 16) {
                if let attachment = self.attachment {
                    self.attachmentPreview(attachment)
                }
                if let error = self.attachmentError {
                    Text(error)
                        .font(self.theme.typography.caption)
                        .foregroundStyle(self.theme.palette.primaryText)
                }
                TextField("Ask anything…", text: self.inputText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(self.theme.typography.statement)
                    .lineLimit(1...8)
                    .background(DictationTextTarget())
                    .focused(self.$composerFocused)
                    .onSubmit { self.submitCommand() }
                    .accessibilityLabel(AppLocalization.text("Message"))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        self.approvalMenu
                        Spacer(minLength: 8)
                        self.composerActions
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        self.approvalMenu
                        HStack { Spacer(minLength: 0); self.composerActions }
                    }
                }
            }
            .padding(20)
            .background(self.theme.look.card.top, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(
                        self.isDropTargeted ? self.theme.palette.accent : self.theme.palette.cardBorder.opacity(self.composerFocused ? 0.9 : 0.55),
                        lineWidth: self.isDropTargeted ? 2 : 1
                    )
                    .allowsHitTesting(false)
            }
            // Where the page starts: the box you type in.
            .fluidLeadGlow(cornerRadius: 24, isEmphasized: self.isDropTargeted)
        }
    }

    private func attachmentPreview(_ attachment: CommandImageAttachment) -> some View {
        HStack(spacing: 10) {
            if let image = NSImage(data: attachment.jpeg) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel("Attached image")
            }
            Button {
                self.setAttachment(nil)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.fluidSystem(size: 16))
                    .foregroundStyle(self.theme.palette.secondaryText)
            }
            .fluidGlassAction(circular: true, quiet: true)
            .help("Remove image")
            .accessibilityLabel("Remove image")
            if self.selectedModelDoesAcceptImages == false {
                Text("The selected model can't view images. Pick another model or remove the image.")
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.primaryText)
            }
        }
    }

    private var approvalMenu: some View {
        Menu {
            Picker("Command approval", selection: self.$settings.commandModeConfirmBeforeExecute) {
                Text("Ask before risky commands").tag(true)
                Text("Run without asking").tag(false)
            }
            .pickerStyle(.inline)
            CommandImageSharingToggle(settings: self.settings) // Pichi
        } label: {
            Label(self.settings.commandModeConfirmBeforeExecute ? "Ask first" : "Run directly", systemImage: self.settings.commandModeConfirmBeforeExecute ? "checkmark.shield" : "exclamationmark.shield")
        }
        .fluidDropdownStyle(appearance: .inline, tone: self.settings.commandModeConfirmBeforeExecute ? self.theme.palette.secondaryText : self.theme.palette.primaryText)
        .accessibilityLabel(AppLocalization.text("Command approval"))
        .accessibilityValue(AppLocalization.text(self.settings.commandModeConfirmBeforeExecute ? "Ask before risky commands" : "Run without asking"))
        .help(AppLocalization.text("Choose whether potentially destructive commands require your approval"))
    }

    private var composerActions: some View {
        HStack(spacing: 10) {
            self.modelSelector
            FluidGlassControlGroup {
                HStack(spacing: 8) {
                    Button(action: self.chooseImage) {
                        Image(systemName: "paperclip")
                            .font(.fluidSystem(size: 18))
                            .frame(width: 24, height: 24)
                            .foregroundStyle(self.theme.palette.secondaryText)
                    }
                    .fluidGlassAction(circular: true, quiet: true)
                    .disabled(self.attachmentBlockingReason != nil || self.ownsASRRecording)
                    .help(self.attachmentBlockingReason ?? AppLocalization.text("Attach an image, or drop one here"))
                    .accessibilityLabel("Attach image")
                    Button(action: self.toggleRecording) {
                        Image(systemName: self.ownsASRRecording ? "mic.fill" : "mic")
                            .font(.fluidSystem(size: 20))
                            .frame(width: 24, height: 24)
                            .foregroundStyle(self.ownsASRRecording ? self.theme.palette.readableText(.red) : self.theme.palette.secondaryText)
                    }
                    .fluidGlassAction(circular: true, quiet: true)
                    .disabled(self.isSubmissionPending || self.service.isProcessing || self.service.pendingCommand != nil || self.isASRStartPending || self.isASRStopPending || (self.asr.isRunning && !self.ownsASRRecording))
                    .help(AppLocalization.text(self.ownsASRRecording ? "Stop recording and send" : "Speak a command"))
                    .accessibilityLabel(AppLocalization.text(self.ownsASRRecording ? "Stop recording and send" : "Speak a command"))
                    Button {
                        if self.ownsASRRecording { self.toggleRecording() } else { self.submitCommand() }
                    } label: {
                        Image(systemName: self.ownsASRRecording ? "stop.fill" : "arrow.up")
                            .font(.fluidSystem(size: 17, weight: .semibold))
                            .frame(width: 24, height: 24)
                    }
                    .fluidGlassAction(prominent: true, circular: true, tone: self.theme.palette.primaryText)
                    .disabled(self.ownsASRRecording ? self.isASRStopPending : !self.canSubmitCommand)
                    .help(AppLocalization.text(self.ownsASRRecording ? "Stop recording and send" : "Send message"))
                    .accessibilityLabel(AppLocalization.text(self.ownsASRRecording ? "Stop recording and send" : "Send message"))
                }
            }
        }
    }

    private var modelSelector: some View {
        Button {
            self.refreshModelCatalog()
            self.showModelPicker.toggle()
        } label: {
            HStack(spacing: 8) {
                Text(self.selectedModelID.isEmpty ? AppLocalization.text("Choose model") : ModelDisplayName.forID(self.selectedModelID))
                    .lineLimit(1).truncationMode(.middle)
                FluidDropdownChevron()
            }
            .font(self.theme.typography.statement)
            .foregroundStyle(self.theme.palette.secondaryText)
            .padding(.horizontal, 12)
            .frame(width: 220, height: 36)
            .fluidDropdownSurface(appearance: .inline)
        }
        .buttonStyle(.plain)
        .disabled(!self.canChangeSession)
        .help(self.sessionBlockingReason ?? AppLocalization.text("Search models across verified providers"))
        .accessibilityLabel(AppLocalization.text("Choose model"))
        .fluidPopover(isPresented: self.$showModelPicker, arrowEdge: .top) {
            CommandModelPicker(
                options: self.modelOptions,
                selectedProviderID: self.selectedModelProviderID,
                selectedModelID: self.selectedModelID,
                onSelect: self.selectModel,
                onDismiss: { self.showModelPicker = false }
            )
        }
    }

    // MARK: - Actions

    private var sessionBlockingReason: String? {
        if self.service.pendingCommand != nil { return AppLocalization.text("Run or cancel the pending command before switching sessions.") }
        if self.service.isProcessing { return AppLocalization.text("You can switch sessions when this command finishes.") }
        if self.isSubmissionPending { return AppLocalization.text("Sending your message…") }
        if self.asr.isRunning || self.isASRStartPending || self.isASRStopPending { return AppLocalization.text("Finish recording before switching sessions.") }
        return nil
    }

    private var canChangeSession: Bool {
        self.sessionBlockingReason == nil
    }

    private var canSubmitCommand: Bool {
        (!self.inputText.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || self.attachment != nil) &&
            (self.attachment == nil || self.selectedModelDoesAcceptImages != false) &&
            !self.compactHistoryPresented && self.canChangeSession && self.settings.commandModeReadinessIssue == nil
    }

    private func toggleHistory(isWide: Bool) {
        withAnimation(self.reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            if isWide { self.prefersHistoryVisible.toggle() } else { self.compactHistoryPresented.toggle() }
        }
    }

    private func newSession() {
        guard self.canChangeSession else { return }
        self.service.createNewChat()
        self.compactHistoryPresented = false
        self.composerFocused = true
    }

    private func archiveSession(_ id: String) {
        guard self.canChangeSession,
              self.chatStore.sessions.contains(where: { $0.id == id && !$0.isArchived }) else { return }
        if !self.service.archiveChat(id: id) { self.showingArchiveLimit = true }
    }

    private func updatePresentationActivity(_ active: Bool) {
        self.isPresentationActive = active
        self.service.enableNotchOutput = !active
        if active { self.refreshModelCatalog() }
        guard !active, self.privateCapture?.isVisible == true, CommandModeRecordingOwnershipPolicy.shouldStopOnDeactivate(ownsRecording: self.ownsASRRecording, isRunning: self.asr.isRunning) else { return }
        self.ownsASRRecording = false
        Task {
            guard let capture = self.privateCapture else { return }
            _ = await capture.stop()
            capture.acknowledgeVisibleResult()
            await capture.complete()
            if self.privateCapture?.output.id == capture.output.id { self.privateCapture = nil }
        }
    }

    private func toggleRecording() {
        if self.asr.isRunning {
            guard self.ownsASRRecording, !self.isASRStopPending else { return }
            self.ownsASRRecording = false
            self.isASRStopPending = true
            let sessionID = self.recordingSessionID
            guard let capture = self.privateCapture else { return }
            self.recordingSessionID = nil
            Task {
                defer { self.isASRStopPending = false }
                let command = await capture.stop().trimmingCharacters(in: .whitespacesAndNewlines)
                if capture.isVisible, !command.isEmpty, let sessionID,
                   self.chatStore.sessions.contains(where: { $0.id == sessionID }) {
                    self.drafts.appendSpoken(command, for: sessionID)
                    let image = self.attachments[sessionID]
                    if self.isPresentationActive, self.service.currentChatID == sessionID,
                       !self.service.isProcessing, self.service.pendingCommand == nil,
                       self.settings.commandModeReadinessIssue == nil,
                       image == nil || self.selectedModelDoesAcceptImages != false,
                       !self.isRefusedByMeetingSummary() {
                        let message = self.drafts.text(for: sessionID)
                        self.drafts.set("", for: sessionID)
                        self.attachments[sessionID] = nil
                        self.attachmentError = nil
                        self.followsLatestMessage = true
                        await self.service.processUserCommand(message, image: image)
                    }
                }
                capture.acknowledgeVisibleResult()
                await capture.complete()
                if self.privateCapture?.output.id == capture.output.id { self.privateCapture = nil }
            }
        } else {
            guard !self.isSubmissionPending, !self.isASRStartPending, !self.isASRStopPending, !self.service.isProcessing,
                  self.service.pendingCommand == nil else { return }
            guard let capture = try? PrivateDirectDictationCapture(asr: self.asr,
                savesHistory: self.settings.saveTranscriptionHistory,
                savesAudio: self.settings.saveAudioWithTranscriptionHistory,
                transcriptionModel: self.settings.selectedSpeechModel.displayName) else { return }
            self.privateCapture = capture
            self.isASRStartPending = true
            self.recordingSessionID = self.service.currentChatID
            Task {
                defer { self.isASRStartPending = false }
                let outcome = await capture.start()
                self.ownsASRRecording = !capture.isFinished && CommandModeRecordingOwnershipPolicy.ownsRecording(after: outcome, isRunning: self.asr.isRunning)
                if !self.ownsASRRecording {
                    self.recordingSessionID = nil
                    if self.privateCapture?.output.id == capture.output.id { self.privateCapture = nil }
                }
                if CommandModeRecordingOwnershipPolicy.shouldStopAfterStart(ownsRecording: self.ownsASRRecording, isPresentationActive: self.isPresentationActive) {
                    self.updatePresentationActivity(false)
                }
            }
        }
    }

    /// Pichi: the service refuses commands during a summary on this Mac, so the draft and its image stay here.
    private func isRefusedByMeetingSummary() -> Bool {
        guard MeetingSummaryActivityCoordinator.shared.isSummarizing else { return false }
        MeetingSummaryActivityCoordinator.presentBusyError()
        return true
    }

    private func submitCommand() {
        guard self.canSubmitCommand else { return }
        let sessionID = self.service.currentChatID
        let draft = self.inputText.wrappedValue
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let image = self.attachment
        self.isSubmissionPending = true
        Task {
            defer { self.isSubmissionPending = false }
            guard self.isPresentationActive, self.service.currentChatID == sessionID,
                  !self.service.isProcessing, self.service.pendingCommand == nil,
                  self.settings.commandModeReadinessIssue == nil, !self.isRefusedByMeetingSummary() else { return }
            if self.drafts.text(for: sessionID) == draft { self.drafts.set("", for: sessionID) }
            if let sessionID, self.attachments[sessionID] == image { self.attachments[sessionID] = nil }
            self.attachmentError = nil
            self.followsLatestMessage = true
            await self.service.processUserCommand(text, image: image)
        }
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = AppLocalization.text("Choose an image to send with your message")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        self.attachImage(at: url)
    }

    private func attachImage(at url: URL) {
        let sessionID = self.service.currentChatID
        Task {
            guard await CommandImageSharingPrompt.allowsSending() else { return } // Pichi: images leave only with consent
            do {
                let image = try await CommandImageAttachment.load(path: url.path)
                guard self.service.currentChatID == sessionID else { return }
                self.setAttachment(image)
            } catch {
                self.attachmentError = error.localizedDescription
            }
        }
    }

    private func setAttachment(_ image: CommandImageAttachment?) {
        guard let sessionID = self.service.currentChatID else { return }
        self.attachments[sessionID] = image
        self.attachmentError = nil
    }

    private func refreshModelCatalog() {
        let options = self.settings.commandModeModelCatalog(includeAppleIntelligence: true)
        let providerKey = ModelRepository.shared.providerKey(for: self.settings.effectiveCommandModeProviderID)
        let modelID = self.settings.effectiveCommandModeSelectedModel
        let selected = options.first {
            ModelRepository.shared.providerKey(for: $0.providerID) == providerKey && $0.modelID == modelID
        }
        self.modelOptions = options
        self.selectedModelProviderID = selected?.providerID ?? ""
        self.selectedModelID = selected?.modelID ?? ""
    }

    private func selectModel(_ option: CommandModelOption) {
        guard self.canChangeSession else { return }
        let didSelect = self.settings.selectCommandModeModel(option)
        self.refreshModelCatalog()
        if didSelect { self.showModelPicker = false }
    }
}
