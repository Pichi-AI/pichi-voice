import AppKit
import SwiftUI

struct PichiMeetingSummaryView: View {
    var session: MeetingSession?
    var asrService: ASRService?
    var isQuiescent: Bool
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var interfaceLocale
    @StateObject private var preferences = PichiMeetingSummarySettings()
    @ObservedObject private var controller: PichiMeetingSummaryController
    @ObservedObject private var settings = SettingsStore.shared
    @State private var showingConfiguration = false

    init(session: MeetingSession?, asrService: ASRService?, isQuiescent: Bool) {
        self.session = session
        self.asrService = asrService
        self.isQuiescent = isQuiescent
        self.controller = AppServices.shared.meetingSummaryController(for: session?.id)
    }

    private var requestConfiguration: PichiMeetingSummaryConfiguration? {
        self.controller.requestConfiguration(current: self.configuration)
    }

    private var interfaceLanguage: PichiInterfaceLanguage { PichiInterfaceLanguage(rawValue: self.interfaceLocale.identifier) ?? .russian }

    private var configuration: PichiMeetingSummaryConfiguration? {
        try? self.preferences.configuration(sessionLanguage: self.session?.languageCode ?? "ru", settings: self.settings)
    }

    private var refreshIdentity: String {
        (self.session?.id.uuidString ?? "") + "|" + (self.session.map(PichiMeetingSummaryInput.fingerprint) ?? "") + "|"
            + self.preferences.selectionIdentity + "|" + (self.configuration?.cacheIdentity ?? "")
    }

    /// The templates read the notes and this summary does not, so a meeting with notes says which one does.
    static func notesNotice(_ notes: String?) -> String? {
        MeetingSummaryInput.notesSection(notes).isEmpty ? nil : AppLocalization.text(
            "Your notes are not used here: every conclusion must point to the transcript. Templates and custom prompts read them too."
        )
    }

    private var canGenerate: Bool {
        self.isQuiescent && !self.controller.generating && !self.controller.checking && self.requestConfiguration != nil
            && self.session.map { !PichiMeetingSummaryInput.turns(for: $0).isEmpty } == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
            HStack(alignment: .top, spacing: self.theme.metrics.spacing.lg) {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                    Text("Meeting summary")
                        .font(self.theme.typography.sectionTitle)
                        .foregroundStyle(self.theme.palette.primaryText)
                        .accessibilityAddTraits(.isHeader)
                    Text("A factual recap, decisions and follow-ups with transcript sources.")
                        .font(self.theme.typography.bodySmall)
                        .foregroundStyle(self.theme.palette.secondaryText)
                    if let notesNotice = Self.notesNotice(self.session?.notes) {
                        Text(notesNotice)
                            .font(self.theme.typography.caption)
                            .foregroundStyle(self.theme.palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("meeting.summary.notes-unused")
                    }
                }
                Spacer(minLength: self.theme.metrics.spacing.md)
                if self.controller.generating {
                    Button("Cancel") { self.controller.cancel() }.meetingGlassAction()
                } else {
                    Button(AppLocalization.text(self.controller.document == nil ? "Generate summary" : "Regenerate")) {
                        guard let session = self.session, let config = self.requestConfiguration else { return }
                        self.controller.summarize(session: session, configuration: config,
                                                  asr: self.asrService ?? AppServices.shared.asr)
                    }
                    .meetingGlassAction(prominent: true)
                    .disabled(!self.canGenerate)
                }
            }

            DisclosureGroup(isExpanded: self.$showingConfiguration) {
                self.configurationControls.padding(.top, self.theme.metrics.spacing.md)
            } label: {
                Text("Summary model and language").font(self.theme.typography.bodySmallStrong)
            }
            .disabled(self.controller.generating)

            if let config = self.requestConfiguration {
                Label(config.transcriptDestinationText(language: self.interfaceLanguage), systemImage: "network")
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                self.note(Text(self.configurationIssue), color: self.theme.palette.warning)
            }

            if self.controller.generating || self.controller.checking {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    ProgressView().controlSize(.small)
                    Text(self.controller.generating ? (self.controller.progressState?.text(language: self.interfaceLanguage) ?? "") : AppLocalization.text("Loading saved summary…", locale: self.interfaceLocale))
                        .font(self.theme.typography.bodySmall)
                }
            }
            if self.controller.generating, let config = self.requestConfiguration {
                self.note(Text(verbatim: config.generationNotice(language: self.interfaceLanguage)))
            }
            if let error = self.controller.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(self.theme.palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let document = self.controller.document {
                if self.controller.documentIsHistorical {
                    self.note(Label("Saved summary. The local server is unavailable, so the current model version could not be checked.", systemImage: "clock.arrow.circlepath"))
                }
                if !(self.session?.transcriptCoverageGaps ?? []).isEmpty {
                    Label("The transcript has gaps. Conclusions cover only the captured speech.", systemImage: "exclamationmark.circle")
                        .font(self.theme.typography.caption)
                        .foregroundStyle(self.theme.palette.warning)
                }
                self.summarySection(AppLocalization.text("Recap"), items: document.summary)
                self.summarySection(AppLocalization.text("Decisions"), items: document.decisions)
                self.summarySection(AppLocalization.text("Action items"), items: document.actions, actions: true)
                self.summarySection(AppLocalization.text("Questions and answers"), items: document.openQuestions, questions: true)
                if let changes = document.changes, !changes.isEmpty {
                    self.summarySection(AppLocalization.text("Corrections"), items: changes)
                }
                if let answers = document.answers, !answers.isEmpty {
                    self.summarySection(AppLocalization.text("Answers"), items: answers)
                }
                HStack(spacing: self.theme.metrics.spacing.md) {
                    Button("Copy summary", systemImage: "doc.on.doc") { self.copy(document) }
                        .meetingGlassAction()
                    Text("AI output should be checked against the linked sources.")
                        .font(self.theme.typography.caption)
                        .foregroundStyle(self.theme.palette.secondaryText)
                }
            } else if !self.controller.generating, !self.controller.checking {
                Text(self.controller.savedMismatch?.text ?? AppLocalization.text(self.session == nil ? "Record or open a meeting to generate its summary."
                     : "Finish the transcript, choose a model, then generate a summary. Russian is the default output language."))
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, self.theme.metrics.spacing.md)
        .task(id: self.refreshIdentity) {
            await self.controller.refresh(session: self.session, configuration: self.configuration)
            if self.configuration == nil { self.showingConfiguration = true }
        }
    }

    private var configurationIssue: String {
        do { _ = try self.preferences.configuration(sessionLanguage: self.session?.languageCode ?? "ru", settings: self.settings) }
        catch { return error.localizedDescription }
        return ""
    }

    private var configurationControls: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
            Picker("Summary provider", selection: self.$preferences.mode) {
                ForEach(PichiMeetingSummarySettings.Mode.allCases) { mode in Text(mode.title).tag(mode) }
            }
            .pickerStyle(.menu)
            if self.preferences.mode == .local {
                TextField("Local API endpoint", text: self.$preferences.baseURL)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Local summary API endpoint")
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    TextField("Installed model ID", text: self.$preferences.modelID)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Local summary model")
                    if !self.preferences.models.isEmpty {
                        Menu("Installed models") {
                            ForEach(self.preferences.models, id: \.self) { id in
                                Button(id) { self.preferences.modelID = id }
                            }
                        }
                        .fluidDropdownStyle()
                    }
                    Button(AppLocalization.text(self.preferences.discovering ? "Refreshing…" : "Refresh models")) {
                        Task { await self.preferences.discoverModels() }
                    }
                    .meetingGlassAction()
                    .disabled(self.preferences.discovering)
                }
                if let providerID = ModelRepository.shared.localTextModelProvider(for: self.preferences.baseURL) {
                    LocalTextModelLibraryMenu(providerID: providerID, installedModels: self.preferences.models,
                                              selectedModel: self.$preferences.modelID)
                }
                self.note(Text("Start an OpenAI-compatible local server in Ollama or LM Studio. Install models separately, refresh the list, and choose the model to use. Model availability does not confirm summary quality."))
                if let issue = self.preferences.discoveryIssue {
                    Text(issue.text(language: self.interfaceLanguage)).font(self.theme.typography.caption).foregroundStyle(self.theme.palette.warning)
                }
            } else {
                self.note(Text("Uses the provider and model selected in AI Enhancement settings. Choose an OpenAI-compatible API. Review the destination above before generating."))
            }
            if self.preferences.mode == .local, let config = self.configuration,
               PichiMeetingSummaryTransport.usesNativeOllama(LLMClient.Config(messages: [], model: config.modelID,
                   baseURL: config.baseURL, apiKey: "", streaming: false)) {
                Picker("Local model thinking", selection: Binding(
                    get: { self.preferences.localReasoningSelection(settings: self.settings) },
                    set: { self.preferences.setLocalReasoningSelection($0, settings: self.settings) }
                )) {
                    Text("Application default").tag("default")
                    Text("Enabled").tag("enabled")
                    Text("Disabled").tag("disabled")
                    if self.preferences.localReasoningSelection(settings: self.settings) == "configured" {
                        Text("Configured model reasoning").tag("configured")
                    }
                }
                .pickerStyle(.menu)
                self.note(Text("Enable only if the installed model supports thinking. This updates the model's shared reasoning setting; unsupported models may reject the request."))
            }
            Picker("Summary time budget", selection: self.$preferences.timeBudget) {
                ForEach(PichiMeetingSummarySettings.TimeBudget.allCases) { budget in Text(budget.title).tag(budget) }
            }
            .pickerStyle(.menu)
            if let config = self.requestConfiguration {
                self.note(Text(verbatim: config.timeBudgetNotice(language: self.interfaceLanguage)))
            }
            Picker("Summary language", selection: self.$preferences.language) {
                Text("Русский").tag("ru")
                Text("English").tag("en")
                Text("Transcript language").tag("transcript")
            }
            .pickerStyle(.menu)
        }
    }

    private func summarySection(_ title: String, items: [PichiMeetingSummaryItem], questions: Bool = false, actions: Bool = false) -> some View {
        FluidManagementGroup(title: title) {
            if items.isEmpty {
                Text("None stated in the transcript.")
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(self.theme.palette.secondaryText)
            } else {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        PichiMeetingSummaryItemRow(item: item, isAction: actions, isQuestion: questions, language: self.interfaceLanguage, source: self.source)
                    }
                }
            }
        }
    }

    private func note(_ content: some View, color: Color? = nil) -> some View {
        content
            .font(self.theme.typography.caption)
            .foregroundStyle(color ?? self.theme.palette.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func source(_ evidence: PichiMeetingSummaryEvidence) -> some View {
        let turn = (self.controller.documentSourceSession ?? self.session).flatMap { PichiMeetingSummaryInput.turns(for: $0).first { $0.id == evidence.segmentID } }
        let seconds = Int(max(0, turn?.seconds ?? 0))
        return VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
            Text(verbatim: "\(seconds / 60):\(String(format: "%02d", seconds % 60)) · \(turn.map { PichiMeetingSummaryDocument.readableName($0.speaker, language: self.interfaceLanguage) } ?? AppLocalization.text("Speaker"))")
                .font(self.theme.typography.captionStrong)
            Text(evidence.quote).textSelection(.enabled)
        }
        .padding(.vertical, self.theme.metrics.spacing.xs)
    }

    private func copy(_ document: PichiMeetingSummaryDocument) {
        let language = self.controller.documentConfiguration.flatMap { PichiInterfaceLanguage(rawValue: $0.language) } ?? self.interfaceLanguage
        NSPasteboard.general.clearContents()
        let sources = (self.controller.documentSourceSession ?? self.session).map(PichiMeetingSummaryInput.turns(for:)) ?? []
        NSPasteboard.general.setString(document.copyMarkdown(language: language, sources: sources), forType: .string)
    }
}

/// One point of the summary. It says only what the meeting stated, and its sources open from a small button
/// beside the text, so a long summary repeats neither empty fields nor a line for the sources under every point.
struct PichiMeetingSummaryItemRow<Source: View>: View {
    let item: PichiMeetingSummaryItem
    var isAction = false
    var isQuestion = false
    let language: PichiInterfaceLanguage
    @ViewBuilder let source: (PichiMeetingSummaryEvidence) -> Source

    @Environment(\.theme) private var theme
    @State private var showsSources = false

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            HStack(alignment: .top, spacing: self.theme.metrics.spacing.md) {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                    if self.isAction, let title = self.item.title {
                        Text(title)
                            .font(self.theme.typography.bodySmallStrong)
                            .foregroundStyle(self.theme.palette.primaryText)
                            .accessibilityAddTraits(.isHeader)
                    }
                    CommandMarkdownContent(text: self.item.text)
                        .strikethrough(self.item.superseded == true || self.item.status == .cancelled)
                }
                Button { self.showsSources.toggle() } label: {
                    Image(systemName: "text.quote").font(self.theme.typography.caption)
                }
                .buttonStyle(FluidHoverIconButtonStyle())
                .help(AppLocalization.text("Sources", language: self.language, bundle: .main))
                .accessibilityLabel(AppLocalization.text("Sources", language: self.language, bundle: .main))
                .accessibilityAddTraits(self.showsSources ? .isSelected : [])
            }
            let facts = self.facts(self.theme.palette)
            if !facts.characters.isEmpty {
                Text(facts)
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if self.showsSources {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(self.item.evidence.enumerated()), id: \.offset) { _, evidence in self.source(evidence) }
                }
                .font(self.theme.typography.caption)
                .foregroundStyle(self.theme.palette.secondaryText)
            }
        }
    }

    /// The state of the point on one line. A field the meeting left out is not mentioned.
    func facts(_ palette: AppTheme.Palette) -> AttributedString {
        var facts = AttributedString()
        func add(_ text: String, _ color: Color? = nil) {
            if !facts.characters.isEmpty { facts += AttributedString(" · ") }
            var part = AttributedString(text)
            part.foregroundColor = color
            facts += part
        }
        func text(_ key: String) -> String { AppLocalization.text(key, language: self.language, bundle: .main) }
        if self.item.superseded == true {
            let isDone = self.item.status == .completed
            add(text(isDone ? "Completed later" : "Updated later"), isDone ? palette.success : palette.warning)
        }
        if self.isQuestion, self.item.resolved == true { add(text("Answered later"), palette.success) }
        if self.isAction {
            if self.item.superseded != true, let status = self.item.status {
                add(AppLocalization.format("Status: %@", language: self.language, bundle: .main, arguments: [status.text(language: self.language)]),
                    status == .completed ? palette.success : nil)
            }
            if let urgency = self.item.urgency?.text(language: self.language) {
                add(AppLocalization.format("Urgency: %@", language: self.language, bundle: .main, arguments: [urgency]),
                    self.item.urgency == .urgent ? palette.warning : nil)
            }
        }
        if let owner = self.item.owner {
            add(text("Owner: ") + PichiMeetingSummaryDocument.readableName(owner, language: self.language))
        }
        if let deadline = self.item.deadline { add(text("Due: ") + deadline) }
        return facts
    }
}
