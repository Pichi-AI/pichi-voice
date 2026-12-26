import AppKit
import Combine
import Foundation

/// What the list of agents shows and does. Agents are asked when the page appears and after a change; nothing polls.
@MainActor
final class AgentPluginListModel: ObservableObject {
    /// Explicitly nonisolated for the same runtime defect as in `FluidServeSettingsModel`.
    nonisolated deinit {}

    /// One for the whole app: a change goes on when the person leaves the page, and is still shown when they return.
    static let shared = AgentPluginListModel()

    enum Change: Equatable {
        case connecting
        case updating
        case disconnecting
    }

    /// What the last press left to say about one agent, until the next press.
    enum Note: Equatable {
        case startNewChat
        case finishInClaude
        case removeInClaude
        case keptEditedSkill(String)
        case failed(String)
    }

    @Published private(set) var statuses: [AgentPluginHost: AgentPluginStatus] = [:]
    @Published private(set) var changes: [AgentPluginHost: Change] = [:]
    @Published private(set) var notes: [AgentPluginHost: Note] = [:]
    /// Whether the helper that every connected agent starts really answers. Nil until it was asked.
    @Published private(set) var answer: AgentPluginProbe.Outcome?

    private let installer: () -> AgentPluginInstaller
    private let probe: @Sendable (AgentPluginEnvironment) async -> AgentPluginProbe.Outcome
    private var tasks: [AgentPluginHost: Task<Void, Never>] = [:]
    /// Agents share one folder of plugin files, so changes go one after another.
    private var lastChange: Task<Void, Never>?
    /// Counts looks at an agent, so a slow one that ends late cannot replace a newer answer.
    private var looks: [AgentPluginHost: Int] = [:]
    private var isQuitting = false

    init(
        installer: @escaping () -> AgentPluginInstaller = { AgentPluginInstaller(environment: .current()) },
        probe: @escaping @Sendable (AgentPluginEnvironment) async -> AgentPluginProbe.Outcome = { environment in
            guard let helper = environment.helper else { return .silent(AgentPluginError.notInThisBuild.localizedDescription) }
            return await AgentPluginProbe.run(helper: helper, variables: environment.variables)
        }
    ) {
        self.installer = installer
        self.probe = probe
    }

    /// The agents that are on this Mac, or that have not answered yet.
    var present: [AgentPluginAgent] { AgentPluginAgent.allCases.filter { !self.row($0).parts.isEmpty } }
    var absent: [AgentPluginAgent] { AgentPluginAgent.allCases.filter { self.row($0).parts.isEmpty } }

    func row(_ agent: AgentPluginAgent) -> AgentPluginRow {
        AgentPluginRow(agent: agent, parts: agent.hosts.filter { self.statuses[$0] != .absent }.map {
            .init(host: $0, status: self.statuses[$0], change: self.changes[$0], note: self.notes[$0])
        })
    }

    func refresh(_ hosts: [AgentPluginHost] = AgentPluginHost.allCases) async {
        let installer = self.installer()
        await withTaskGroup(of: Void.self) { group in
            for host in hosts where self.changes[host] == nil {
                group.addTask { await self.look(at: host, with: installer) }
            }
        }
        await self.askHelper(installer.environment)
    }

    /// The person answers Claude in its own window and comes back; its files say what they chose.
    func applicationBecameActive() async {
        guard self.statuses[.claudeApp] != nil else { return }
        await self.refresh([.claudeApp])
    }

    private func look(at host: AgentPluginHost, with installer: AgentPluginInstaller) async {
        let look = (self.looks[host] ?? 0) + 1
        self.looks[host] = look
        let status = await installer.status(of: host)
        guard self.looks[host] == look, !Task.isCancelled else { return }
        self.statuses[host] = status
        switch self.notes[host] {
        case .finishInClaude where status == .connected: self.notes[host] = .startNewChat
        case .removeInClaude where status == .notConnected: self.notes[host] = nil
        default: break
        }
    }

    private func askHelper(_ environment: AgentPluginEnvironment) async {
        guard self.statuses.values.contains(where: \.isInstalled) else {
            self.answer = nil
            return
        }
        let answer = await self.probe(environment)
        if !Task.isCancelled { self.answer = answer }
    }

    // MARK: - Presses

    /// The switch of a row: connects every part that is missing, or takes away every part that is there.
    func turn(_ agent: AgentPluginAgent, on: Bool) {
        let row = self.row(agent)
        if on { row.missing.forEach(self.connect) } else { row.installed.forEach(self.disconnect) }
    }

    func connect(_ host: AgentPluginHost) {
        self.start(self.statuses[host] == .needsUpdate ? .updating : .connecting, host) { try await $0.connect(host) }
    }

    func disconnect(_ host: AgentPluginHost) {
        self.start(.disconnecting, host) { try await $0.disconnect(host) }
    }

    /// Stops a connection under way. What it already did is taken back.
    func cancel(_ host: AgentPluginHost) {
        guard self.changes[host] != .disconnecting else { return }
        self.tasks[host]?.cancel()
    }

    /// Waits for the changes under way.
    func settle() async { await self.lastChange?.value }

    /// An update can stand between the removal of the old plugin and the installation of the new one, and a process that
    /// ended there would leave the agent with none. Before that point an update stops and the old plugin stays; from it
    /// on, and for every other change, this waits for the end. Nothing is read again for a page that is closing, and
    /// the Claude app, where the person would have to answer, is not brought up any more.
    func finishBeforeQuit() async {
        self.isQuitting = true
        for (host, change) in self.changes where change == .updating || host == .claudeApp { self.tasks[host]?.cancel() }
        await self.settle()
    }

    /// A press while the same agent is still changing does nothing.
    private func start(_ change: Change, _ host: AgentPluginHost, _ work: @escaping @Sendable (AgentPluginInstaller) async throws -> AgentPluginInstaller.Outcome) {
        guard !self.isQuitting, self.changes[host] == nil else { return }
        // What the row said about the press before, also when that one concerned its other part.
        for part in host.agent.hosts where self.changes[part] == nil { self.notes[part] = nil }
        self.changes[host] = change
        self.looks[host, default: 0] += 1
        let previous = self.lastChange
        let task = Task {
            await previous?.value
            let installer = self.installer()
            var note: Note?
            do {
                try Task.checkCancellation()
                note = Self.note(after: change, try await work(installer))
            } catch is CancellationError {
                note = nil
            } catch {
                note = .failed(error.localizedDescription)
            }
            // The state is read again even after a cancelled press, so not in the cancelled task.
            await Task { await self.finish(host, note: note, with: installer) }.value
        }
        self.tasks[host] = task
        self.lastChange = task
    }

    private func finish(_ host: AgentPluginHost, note: Note?, with installer: AgentPluginInstaller) async {
        self.notes[host] = note
        if !self.isQuitting { await self.look(at: host, with: installer) }
        self.changes[host] = nil
        self.tasks[host] = nil
        if !self.isQuitting { await self.askHelper(installer.environment) }
    }

    private static func note(after change: Change, _ outcome: AgentPluginInstaller.Outcome) -> Note? {
        switch outcome {
        case .done: change == .disconnecting ? nil : .startNewChat
        case .continueInClaude: change == .disconnecting ? .removeInClaude : .finishInClaude
        case let .keptEditedSkill(path): .keptEditedSkill(path)
        }
    }
}

/// An agent as a person knows it: one row with one switch.
nonisolated enum AgentPluginAgent: String, CaseIterable, Identifiable, Sendable {
    /// Claude Code and the chats of the Claude app take the plugin in two ways, which is no concern of the person.
    case claude
    case codex

    var id: String { self.rawValue }
    var hosts: [AgentPluginHost] { self == .claude ? [.claudeCode, .claudeApp] : [.codex] }
}

nonisolated extension AgentPluginHost {
    var agent: AgentPluginAgent { self == .codex ? .codex : .claude }
}

/// What one row knows about the parts of its agent that are on this Mac.
nonisolated struct AgentPluginRow {
    struct Part {
        var host: AgentPluginHost
        /// Nil until the agent has answered.
        var status: AgentPluginStatus?
        var change: AgentPluginListModel.Change?
        var note: AgentPluginListModel.Note?
    }

    /// A button beside the switch.
    enum Offer: Hashable {
        case update([AgentPluginHost])
        case checkAgain([AgentPluginHost])
        /// Only a part of the agent is connected; this connects the rest.
        case connectRest([AgentPluginHost])
    }

    var agent: AgentPluginAgent
    var parts: [Part]

    var isChecking: Bool { self.parts.contains { $0.status == nil } }
    /// On as soon as any part can read, so the switch never says less than what is open.
    var isOn: Bool { !self.installed.isEmpty }
    /// While a part cannot be read, nobody knows that it is off, so there is no switch to say so.
    var hasSwitch: Bool { !self.isChecking && (self.isOn || (self.unreadable.isEmpty && !self.missing.isEmpty)) }
    var installed: [AgentPluginHost] { self.hosts { $0?.isInstalled == true } }
    var missing: [AgentPluginHost] { self.hosts { $0 == .notConnected } }
    private var unreadable: [AgentPluginHost] { self.hosts { if case .unreadable = $0 { true } else { false } } }

    var offers: [Offer] {
        if self.isChecking { return [] }
        let outdated = self.hosts { $0 == .needsUpdate }
        if !outdated.isEmpty { return [.update(outdated)] }
        let canConnectRest = !self.missing.isEmpty && (self.isOn || !self.unreadable.isEmpty)
        return (self.unreadable.isEmpty ? [] : [.checkAgain(self.unreadable)]) + (canConnectRest ? [.connectRest(self.missing)] : [])
    }

    private func hosts(_ condition: (AgentPluginStatus?) -> Bool) -> [AgentPluginHost] {
        self.parts.filter { condition($0.status) }.map(\.host)
    }
}
