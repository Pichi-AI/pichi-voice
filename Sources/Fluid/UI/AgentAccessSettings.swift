import SwiftUI

/// Settings > AI Agents: what agents may read, and the agents themselves.
struct AgentAccessSettings: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var settings: SettingsStore
    private let agents: AgentPluginListModel?
    private let isPrivateProfile: Bool

    init(
        settings: SettingsStore = .shared,
        agents: AgentPluginListModel? = nil,
        isPrivateProfile: Bool = !PrivateProfileStorage.current.isGuest
    ) {
        self.settings = settings
        self.agents = agents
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
                if self.needsLocalAPI {
                    Divider()
                    FluidManagementRow(
                        title: "Turn on the local API",
                        detail: "Agents ask this app to transcribe a file through its local API. Turning it on opens the whole local API to every program on this Mac, which can then also read your dictation history and meetings. It is off now."
                    ) {
                        Button("Turn on") {
                            self.settings.localAPIEnabled = true
                            LocalAPIServer.shared.start()
                        }
                        .accessibilityIdentifier("agent-access-local-api")
                    }
                }
                Label(AppLocalization.text(self.notice), systemImage: "lock.fill")
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            AgentPluginList(model: self.agents)
        }
    }

    /// File transcriptions are open to agents, so they may ask for a new file, which goes through the local API.
    private var needsLocalAPI: Bool {
        !self.isPrivateProfile && self.settings.isOpenToAgents(.transcription) && !self.settings.localAPIEnabled
    }

    private var notice: String {
        if self.isPrivateProfile { return "Recordings of an account profile are never open to agents." }
        return PichiAgentRecordKind.allCases.contains(where: self.settings.isOpenToAgents)
            ? "Agents read only what you open. With file transcriptions open they can also ask this app to transcribe a file. What an agent reads is sent to its developer."
            : "Nothing is open yet: agents you connect can read only what you turn on here. What an agent reads is sent to its developer."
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
        case .transcription: ("File transcriptions", "Text of the audio and video you transcribed. Agents can also have a new file transcribed here")
        case .dictation: ("Dictations", "Final text, date and the app you dictated in")
        }
    }
}
