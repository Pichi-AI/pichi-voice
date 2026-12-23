import AppKit
import SwiftUI

/// The AI agents on this Mac, one quiet row each: a switch connects the plugin or takes it away.
/// The page that shows the list also holds the permissions; the list only repeats what they allow.
struct AgentPluginList: View {
    @Environment(\.theme) private var theme
    @StateObject private var model: AgentPluginListModel
    private let readable: [String]

    /// - Parameter readable: the kinds of recordings that agents may read now, already in the interface language.
    init(readable: [String], model: AgentPluginListModel? = nil) {
        self.readable = readable
        _model = StateObject(wrappedValue: model ?? AgentPluginListModel())
    }

    var body: some View {
        FluidManagementGroup(title: "Agents on this Mac") {
            self.caption(Self.permission(self.readable))
            ForEach(self.model.present) { host in
                Divider()
                self.row(host)
            }
            if !self.model.absent.isEmpty {
                Divider()
                self.caption(Self.absence(self.model.absent, nothingElse: self.model.present.isEmpty))
            }
        }
        .task { await self.model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await self.model.applicationBecameActive() }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(self.theme.typography.caption)
            .foregroundStyle(self.theme.palette.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ host: AgentPluginHost) -> some View {
        let status = self.model.statuses[host]
        let line = Self.line(for: host, status: status, change: self.model.changes[host], note: self.model.notes[host], answer: self.model.answer)
        return HStack(spacing: self.theme.metrics.spacing.md) {
            Image(host == .codex ? "Provider_OpenAI" : "Provider_Anthropic")
                .resizable()
                .scaledToFit()
                .frame(width: 18, height: 18)
                .padding(5)
                // The logos are drawn for a white ground in both appearances.
                .background(Color(nsColor: .white), in: RoundedRectangle(cornerRadius: self.theme.metrics.corners.sm))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.title(host))
                    .font(self.theme.typography.bodyStrong)
                    .foregroundStyle(self.theme.palette.primaryText)
                Text(line.text)
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.color(line.tone))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: self.theme.metrics.spacing.md)
            self.control(host, status)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agentPlugin.\(host.rawValue)")
    }

    @ViewBuilder
    private func control(_ host: AgentPluginHost, _ status: AgentPluginStatus?) -> some View {
        if let change = self.model.changes[host] {
            ProgressView().controlSize(.small)
            if change != .disconnecting {
                Button("Cancel") { self.model.cancel(host) }.controlSize(.small)
            }
        } else {
            switch status {
            case .notConnected, .connected, .needsUpdate:
                if status == .needsUpdate {
                    Button("Update") { self.model.connect(host) }.controlSize(.small)
                }
                Toggle(Self.title(host), isOn: Binding(
                    get: { status?.isInstalled == true },
                    set: { $0 ? self.model.connect(host) : self.model.disconnect(host) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            case .unreadable:
                Button("Check again") { Task { await self.model.refresh([host]) } }.controlSize(.small)
            case .absent, .foreign, nil:
                EmptyView()
            }
        }
    }

    private func color(_ tone: Tone) -> Color {
        switch tone {
        case .good: self.theme.palette.success
        case .attention: self.theme.palette.warning
        case .neutral: self.theme.palette.secondaryText
        }
    }

    // MARK: - Words

    enum Tone: Equatable {
        case good
        case attention
        case neutral
    }

    static func title(_ host: AgentPluginHost) -> String {
        host == .codex ? AppLocalization.text("Codex and ChatGPT") : host.displayName
    }

    private static func place(_ host: AgentPluginHost) -> String {
        switch host {
        case .claudeCode: AppLocalization.text("In the terminal and on the Code tab of the Claude app")
        case .claudeApp: AppLocalization.text("Chats in the Claude app")
        case .codex: AppLocalization.text("Codex in the terminal and in the ChatGPT app")
        }
    }

    /// Said before anything is connected, so nobody learns afterwards what an agent can see.
    static func permission(_ readable: [String]) -> String {
        guard !readable.isEmpty else {
            return AppLocalization.text("Agents cannot read anything yet: you have not allowed any recordings on this page.")
        }
        return AppLocalization.format("A connected agent can read: %@. It cannot change or delete anything.", readable.joined(separator: ", "))
    }

    static func absence(_ hosts: [AgentPluginHost], nothingElse: Bool) -> String {
        let names = hosts.map(self.title).joined(separator: ", ")
        return nothingElse
            ? AppLocalization.format("None of these agents is on this Mac: %@. Install one and open this page again.", names)
            : AppLocalization.format("Not on this Mac: %@", names)
    }

    /// The one line under an agent's name: the most important thing to know about it now.
    static func line(
        for host: AgentPluginHost,
        status: AgentPluginStatus?,
        change: AgentPluginListModel.Change?,
        note: AgentPluginListModel.Note?,
        answer: AgentPluginProbe.Outcome?
    ) -> (text: String, tone: Tone) {
        switch change {
        case .connecting: return (AppLocalization.text("Connecting…"), .neutral)
        case .updating: return (AppLocalization.text("Updating…"), .neutral)
        case .disconnecting: return (AppLocalization.text("Disconnecting…"), .neutral)
        case nil: break
        }
        switch note {
        case let .failed(message): return (message, .attention)
        case .finishInClaude: return (AppLocalization.text("Confirm the installation in the Claude window."), .neutral)
        case .removeInClaude: return (AppBrand.text("Claude removes extensions only by hand: open Settings > Extensions in Claude and remove FluidVoice."), .neutral)
        case .startNewChat, .keptEditedSkill, nil: break
        }
        switch status {
        case nil: return (AppLocalization.text("Checking…"), .neutral)
        case .absent: return (AppLocalization.text("Not on this Mac"), .neutral)
        case .notConnected: return (self.place(host), .neutral)
        case .needsUpdate: return (AppBrand.text("The plugin is from another version or an old location of FluidVoice."), .attention)
        case let .foreign(place): return (AgentPluginError.foreign(place).localizedDescription, .attention)
        case let .unreadable(message): return (message, .attention)
        case .connected: break
        }
        if case let .silent(reason) = answer { return (AppLocalization.format("Connected, but there is no answer: %@", reason), .attention) }
        if case let .keptEditedSkill(path) = note {
            return (AppLocalization.format("Connected. The older skill was edited by hand, so it stays: %@", path), .neutral)
        }
        guard answer == .answers else { return (AppLocalization.text("Connected"), .neutral) }
        return note == .startNewChat
            ? (AppLocalization.text("Connected and working. Start a new chat with the agent to use it."), .good)
            : (AppLocalization.text("Connected and working"), .good)
    }
}
