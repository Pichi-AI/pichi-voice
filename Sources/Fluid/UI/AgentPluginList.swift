import AppKit
import SwiftUI

/// The AI agents on this Mac, one quiet row each: a switch connects the plugin or takes it away.
/// It stands on the page right below the permissions, so what an agent can read is seen before it is connected.
struct AgentPluginList: View {
    @Environment(\.theme) private var theme
    @ObservedObject private(set) var model: AgentPluginListModel

    init(model: AgentPluginListModel? = nil) {
        self.model = model ?? .shared
    }

    var body: some View {
        let absence = self.model.absent.isEmpty ? nil : Self.absence(self.model.absent, nothingElse: self.model.present.isEmpty)
        FluidSettingsGroup(title: "Agents on this Mac", footnote: self.model.present.isEmpty ? nil : absence) {
            ForEach(self.model.present) { agent in
                self.row(self.model.row(agent))
            }
            if self.model.present.isEmpty, let absence {
                FluidSettingsBlock {
                    Text(absence)
                        .fluidText(.body)
                        .foregroundStyle(self.theme.look.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .task { await self.model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await self.model.applicationBecameActive() }
        }
    }

    private func row(_ row: AgentPluginRow) -> some View {
        FluidSettingsBlock {
            HStack(spacing: self.theme.metrics.spacing.md) {
                Image(row.agent == .codex ? "Provider_OpenAI" : "Provider_Anthropic")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
                    .padding(5)
                    // The logos are drawn for a white ground in both appearances.
                    .background(Color(nsColor: .white), in: RoundedRectangle(cornerRadius: self.theme.metrics.corners.sm))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.title(row.agent))
                        .fluidText(.rowTitle)
                        .foregroundStyle(self.theme.look.text)
                    self.state(Self.line(for: row, answer: self.model.answer))
                        .textSelection(.enabled)
                }
                Spacer(minLength: self.theme.metrics.spacing.md)
                self.control(row)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agentPlugin.\(row.agent.rawValue)")
    }

    @ViewBuilder
    private func control(_ row: AgentPluginRow) -> some View {
        let changing = row.parts.filter { $0.change != nil }
        if !changing.isEmpty {
            ProgressView().controlSize(.small)
            if changing.contains(where: { $0.change != .disconnecting }) {
                Button("Cancel") { changing.forEach { self.model.cancel($0.host) } }.fluidAction()
            }
        } else {
            ForEach(row.offers, id: \.self) { offer in
                switch offer {
                case let .update(hosts): Button("Update") { hosts.forEach(self.model.connect) }.fluidAction()
                case let .checkAgain(hosts): Button("Check again") { Task { await self.model.refresh(hosts) } }.fluidAction()
                case let .connectRest(hosts): Button("Connect") { hosts.forEach(self.model.connect) }.fluidAction()
                }
            }
            if row.hasSwitch {
                Toggle(Self.title(row.agent), isOn: Binding(get: { row.isOn }, set: { self.model.turn(row.agent, on: $0) }))
                    .fluidSettingsSwitch()
                    .accessibilityLabel(Self.title(row.agent))
            }
        }
    }

    @ViewBuilder
    private func state(_ line: (text: String, tone: Tone)) -> some View {
        if line.tone == .attention {
            FluidWarningLabel(line.text)
        } else {
            Text(line.text)
                .fluidText(.body)
                .foregroundStyle(line.tone == .good ? self.theme.palette.accentText : self.theme.look.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Words

    enum Tone: Equatable {
        case good
        case attention
        case neutral
    }

    static func title(_ agent: AgentPluginAgent) -> String {
        agent == .codex ? AppLocalization.text("Codex and ChatGPT") : AgentPluginHost.claudeApp.displayName
    }

    private static func place(_ hosts: [AgentPluginHost]) -> String {
        switch hosts {
        case [.claudeCode]: AppLocalization.text("In the terminal and on the Code tab of the Claude app")
        case [.claudeApp]: AppLocalization.text("Chats in the Claude app")
        case [.codex]: AppLocalization.text("Codex in the terminal and in the ChatGPT app")
        default: AppLocalization.text("Chats in the Claude app and Claude Code")
        }
    }

    static func absence(_ agents: [AgentPluginAgent], nothingElse: Bool) -> String {
        let names = agents.map(self.title).joined(separator: ", ")
        return nothingElse
            ? AppLocalization.format("None of these agents is on this Mac: %@. Install one and open this page again.", names)
            : AppLocalization.format("Not on this Mac: %@", names)
    }

    /// The one line under an agent's name: the most important thing to know about it now.
    static func line(for row: AgentPluginRow, answer: AgentPluginProbe.Outcome?) -> (text: String, tone: Tone) {
        switch row.parts.lazy.compactMap(\.change).first {
        case .connecting: return (AppLocalization.text("Connecting…"), .neutral)
        case .updating: return (AppLocalization.text("Updating…"), .neutral)
        case .disconnecting: return (AppLocalization.text("Disconnecting…"), .neutral)
        case nil: break
        }
        let notes = row.parts.compactMap(\.note)
        for case let .failed(message) in notes { return (message, .attention) }
        if notes.contains(.finishInClaude) { return (AppLocalization.text("Confirm the installation in the Claude window."), .neutral) }
        if notes.contains(.removeInClaude) {
            return (AppBrand.text("Claude removes extensions only by hand: open Settings > Extensions in Claude and remove FluidVoice."), .neutral)
        }
        if row.isChecking { return (AppLocalization.text("Checking…"), .neutral) }
        // In the order of `AgentPluginRow.offers`, so the line explains the button beside it.
        let statuses = row.parts.compactMap(\.status)
        if statuses.contains(.needsUpdate) {
            return (AppBrand.text("The plugin is from another version or an old location of FluidVoice."), .attention)
        }
        for case let .unreadable(message) in statuses { return (message, .attention) }
        for case let .foreign(place) in statuses { return (AgentPluginError.foreign(place).localizedDescription, .attention) }
        guard row.isOn else { return (self.place(row.parts.map(\.host)), .neutral) }
        if case let .silent(reason) = answer { return (AppLocalization.format("Connected, but there is no answer: %@", reason), .attention) }
        if row.missing == [.claudeCode] { return (AppLocalization.text("Connected in chats. Claude Code is not connected yet."), .neutral) }
        if row.missing == [.claudeApp] { return (AppLocalization.text("Connected in Claude Code. Chats in the Claude app are not connected yet."), .neutral) }
        for case let .keptEditedSkill(path) in notes {
            return (AppLocalization.format("Connected. The older skill was edited by hand, so it stays: %@", path), .neutral)
        }
        guard answer == .answers else { return (AppLocalization.text("Connected"), .neutral) }
        return notes.contains(.startNewChat)
            ? (AppLocalization.text("Connected and working. Start a new chat with the agent to use it."), .good)
            : (AppLocalization.text("Connected and working"), .good)
    }
}
