import SwiftUI

/// Settings > AI Agents: what agents may read, and the agents themselves.
struct AgentAccessSettings: View {
    @ObservedObject private var settings: SettingsStore
    private let agents: AgentPluginListModel?
    private let isPrivateProfile: Bool
    private let startLocalAPI: @MainActor () -> Void

    init(
        settings: SettingsStore = .shared,
        agents: AgentPluginListModel? = nil,
        isPrivateProfile: Bool = !PrivateProfileStorage.current.isGuest,
        startLocalAPI: @escaping @MainActor () -> Void = { LocalAPIServer.shared.start() }
    ) {
        self.settings = settings
        self.agents = agents
        self.isPrivateProfile = isPrivateProfile
        self.startLocalAPI = startLocalAPI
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
                if self.needsLocalAPI {
                    FluidSettingsRow(
                        title: "Turn on the local API",
                        description: "Agents ask this app to transcribe a file, or to read a call that is recording, through its local API. Turning it on opens the whole local API to every program on this Mac, which can then also read your dictation history and meetings. It is off now."
                    ) {
                        Button("Turn on") {
                            self.settings.localAPIEnabled = true
                            self.startLocalAPI()
                        }
                        .fluidAction()
                        .accessibilityIdentifier("agent-access-local-api")
                    }
                }
            }
            AgentPluginList(model: self.agents)
        }
    }

    /// File transcriptions or meetings are open to agents, so they may ask for a new file or for the call that is
    /// recording, and both go through the local API.
    private var needsLocalAPI: Bool {
        !self.isPrivateProfile && (self.settings.isOpenToAgents(.transcription) || self.settings.isOpenToAgents(.meeting))
            && !self.settings.localAPIEnabled
    }

    private var notice: String {
        if self.isPrivateProfile { return "Recordings of an account profile are never open to agents." }
        return PichiAgentRecordKind.allCases.contains(where: self.settings.isOpenToAgents)
            ? "Agents read only what you open. With file transcriptions open they can also ask this app to transcribe a file. With meetings open they can also read a call while it is recording. What an agent reads is sent to its developer."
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
        case .meeting: ("Meetings", "Transcript, speakers, notes and summaries. Agents can also read a call while it is recording")
        case .transcription: ("File transcriptions", "Text of the audio and video you transcribed. Agents can also have a new file transcribed here")
        case .dictation: ("Dictations", "Final text, date and the app you dictated in")
        }
    }
}
