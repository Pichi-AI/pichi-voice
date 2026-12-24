import SwiftUI

/// Settings > AI Agents: what agents may read, and the agents themselves.
struct AgentAccessSettings: View {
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
        VStack(alignment: .leading, spacing: FluidSettingsLayout.groupSpacing) {
            FluidSettingsGroup(title: "What agents can read", footnote: self.notice) {
                ForEach(PichiAgentRecordKind.allCases, id: \.self) { kind in
                    let text = Self.text(for: kind)
                    FluidSettingsRow(title: text.title, description: text.detail) {
                        Toggle(AppLocalization.text(text.title), isOn: self.isOpen(kind))
                            .fluidSettingsSwitch()
                            .accessibilityLabel(AppLocalization.text(text.title))
                            .accessibilityIdentifier("agent-access-\(kind.rawValue)")
                    }
                }
                .disabled(self.isPrivateProfile)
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
