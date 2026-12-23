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
                Label(AppLocalization.text(self.notice), systemImage: "lock.fill")
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            AgentPluginList(model: self.agents)
        }
    }

    private var notice: String {
        if self.isPrivateProfile { return "Recordings of an account profile are never open to agents." }
        return PichiAgentRecordKind.allCases.contains(where: self.settings.isOpenToAgents)
            ? "Agents can only read. What an agent reads is sent to its developer."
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
        case .transcription: ("File transcriptions", "Text of the audio and video you transcribed")
        case .dictation: ("Dictations", "Final text, date and the app you dictated in")
        }
    }
}
