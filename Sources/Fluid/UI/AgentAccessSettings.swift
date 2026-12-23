import SwiftUI

/// Settings > AI Agents: what agents may read, and the agents themselves.
struct AgentAccessSettings: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var settings: SettingsStore
    @StateObject private var agents: FluidServeSettingsModel
    private let isPrivateProfile: Bool

    init(
        settings: SettingsStore = .shared,
        agents: FluidServeSettingsModel? = nil,
        isPrivateProfile: Bool = !PrivateProfileStorage.current.isGuest
    ) {
        self.settings = settings
        self._agents = StateObject(wrappedValue: agents ?? .followingSwitches(in: settings))
        self.isPrivateProfile = isPrivateProfile
    }

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
            FluidManagementGroup(title: "What agents can read") {
                ForEach(PichiAgentRecordKind.allCases, id: \.self) { kind in
                    let text = Self.text(for: kind)
                    if kind != PichiAgentRecordKind.allCases.first { Divider() }
                    FluidManagementRow(title: text.title, detail: text.detail) {
                        Toggle(AppLocalization.text(text.title), isOn: self.isOpen(kind))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .accessibilityIdentifier("agent-access-\(kind.rawValue)")
                    }
                }
                .disabled(self.isPrivateProfile)
                Label(AppLocalization.text(self.notice), systemImage: "lock.fill")
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            MeetingAgentIntegrations(model: self.agents)
        }
        .onChange(of: self.settings.isOpenToAgents(.meeting)) { Task { await self.agents.refresh() } }
    }

    private var notice: String {
        if self.isPrivateProfile { return "Recordings of an account profile are never open to agents." }
        return PichiAgentRecordKind.allCases.contains(where: self.settings.isOpenToAgents)
            ? "Agents can only read. What an agent reads is sent to its developer."
            : "Nothing is open yet: agents you connect can read only what you turn on here."
    }

    private func isOpen(_ kind: PichiAgentRecordKind) -> Binding<Bool> {
        Binding(
            get: { !self.isPrivateProfile && self.settings.isOpenToAgents(kind) },
            set: { self.settings.setOpenToAgents(kind, $0) }
        )
    }

    static func text(for kind: PichiAgentRecordKind) -> (title: String, detail: String) {
        switch kind {
        case .meeting: ("Meetings", "Transcript, speakers, notes and summaries")
        case .transcription: ("File transcriptions", "Text of the audio and video you transcribed")
        case .dictation: ("Dictations", "Final text, date and the app you dictated in")
        }
    }
}

extension FluidServeSettingsModel {
    /// The parent opens meetings when an agent is added and closes them with the last one. Here the
    /// user decides with the switches, so adding or removing an agent changes no access.
    static func followingSwitches(
        in settings: SettingsStore,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        toolURL: @escaping () -> URL? = { FluidServeSkillInstaller.bundledToolURL() },
        selfCheck: @escaping @Sendable (URL) -> FluidServeSelfCheck.Outcome = { FluidServeSelfCheck.run(tool: $0) }
    ) -> FluidServeSettingsModel {
        FluidServeSettingsModel(
            home: home, toolURL: toolURL, selfCheck: selfCheck,
            isSharing: { settings.isOpenToAgents(.meeting) }, setSharing: { _ in },
            isOtherAgentsShared: { false }, setOtherAgentsShared: { _ in }
        )
    }
}
