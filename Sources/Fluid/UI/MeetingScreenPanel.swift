#if os(macOS)
import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Each new sheet starts with a new choice. No screen, window title or region
/// is persisted as permission to record again.
struct MeetingScreenPlan {
    enum Kind: Int, CaseIterable {
        case display, region, window, application

        var target: MeetingScreenTarget {
            switch self {
            case .display, .region: .display
            case .window: .window
            case .application: .application
            }
        }

        var title: String {
            switch self {
            case .display: "Entire screen"
            case .region: "Selected area"
            case .window: "One window"
            case .application: "One application"
            }
        }
    }

    var kind = Kind.display
    var targets: [MeetingVideoWindow] = []
    var index: Int?
    var region: CGRect?

    var choices: [MeetingVideoWindow] { self.targets.filter { $0.screenTarget == self.kind.target } }
    var selection: MeetingVideoWindow? {
        let list = self.choices
        guard let index, list.indices.contains(index) else { return nil }
        return list[index]
    }

    var video: MeetingVideoWindow? {
        guard let target = self.selection else { return nil }
        if self.kind == .region {
            guard let region else { return nil }
            return target.cropping(to: region)
        }
        return target
    }

    mutating func change(_ kind: Kind) {
        self.kind = kind
        self.index = nil
        self.region = nil
    }

    mutating func choose(_ index: Int) {
        self.index = index
        self.region = nil
    }
}

struct MeetingScreenStopButton: View {
    @ObservedObject var recorder: MeetingScreenRecorder

    var body: some View {
        Button { self.recorder.requestStop() } label: {
            Label(self.recorder.phase == .finishing ? AppLocalization.text("Saving video…") : AppLocalization.text("Stop screen recording"),
                  systemImage: "stop.circle.fill")
        }
        .tint(.red)
        .fluidAction()
        .disabled(!self.recorder.phase.stoppable)
        .accessibilityIdentifier("meeting.screen.stop")
    }
}

struct MeetingScreenResult: View {
    @ObservedObject var recorder = MeetingScreenRecorder.shared
    @Environment(\.theme) private var theme

    var body: some View {
        if self.recorder.phase.busy {
            HStack(spacing: self.theme.metrics.spacing.md) {
                if let start = self.recorder.began {
                    Image(systemName: "record.circle.fill").foregroundStyle(.red)
                    Text(start, style: .timer).monospacedDigit().fixedSize()
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(AppLocalization.text(self.phaseTitle)).fluidText(.rowTitle)
                Spacer()
                if self.recorder.phase.stoppable {
                    Text("Stop from the menu bar or here.").fluidText(.label)
                }
            }
            if let message = self.recorder.failure { FluidWarningLabel(message) }
            if self.recorder.onHold {
                HStack {
                    FluidWarningLabel(MeetingWindowMovie.Status.waiting.message)
                    Spacer()
                    Button("Record what it shows now") { self.recorder.recordCurrentTitle() }
                        .fluidAction()
                        .accessibilityIdentifier("meeting.screen.acceptTitle")
                }
            }
        } else {
            if let message = self.recorder.failure { FluidWarningLabel(message) }
            if let folder = self.recorder.recoveryFolder {
                Button("Show original tracks") { NSWorkspace.shared.open(folder.appendingPathComponent("tracks")) }
                    .fluidAction()
            }
        }
    }

    private var phaseTitle: String {
        switch self.recorder.phase {
        case .starting: "Preparing screen recording…"
        case .recording: "Recording screen"
        case .audioOnly: "Video stopped. Audio is still recording."
        case .finishing: "Saving video…"
        case .idle: "Record screen"
        }
    }
}

/// Only this explicit picker can enumerate screen sources. Cancelling never
/// substitutes the first display or grants consent for a different window.
struct MeetingScreenPanel: View {
    /// What the picker asks of the Mac.
    struct Sources {
        var allowed: @MainActor () -> Bool = { MeetingScreenRecorder.allowed }
        var hasAccess: @MainActor () -> Bool = { CGPreflightScreenCaptureAccess() }
        var requestAccess: @MainActor () -> Bool = { CGRequestScreenCaptureAccess() }
        var choices: @MainActor (PrivateProfileSnapshot) async throws -> [MeetingVideoWindow] = {
            try await MeetingWindowScreenSource.screenChoices(profile: $0)
        }
        var area: @MainActor (UInt32) async -> CGRect? = { await MeetingRegionPicker.select(displayID: $0) }
    }

    @Binding var selected: MeetingVideoWindow?
    var system = Sources()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var plan = MeetingScreenPlan()
    @State private var loading = true
    @State private var failure: String?
    @State private var choosing = false
    @State private var refresh = 0
    @State private var selectionTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
            HStack {
                Label("Video source", systemImage: "rectangle.dashed.badge.record")
                    .fluidText(.groupTitle)
                Spacer()
                Button { self.refresh += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).disabled(self.loading || self.choosing)
                    .accessibilityLabel(Text("Refresh sources"))
            }
            Picker("Capture", selection: Binding(get: { self.plan.kind }, set: { self.plan.change($0) })) {
                ForEach(MeetingScreenPlan.Kind.allCases, id: \.rawValue) { kind in
                    Text(AppLocalization.text(kind.title)).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("meeting.screen.kind")
            if self.loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            } else if let failure {
                FluidWarningLabel(failure)
                if !self.system.hasAccess() {
                    Button("Screen Recording Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                            NSWorkspace.shared.open(url)
                        }
                    }.fluidAction()
                }
            } else {
                self.sources
            }
            HStack {
                if self.selected != nil {
                    Button("Turn off video") {
                        self.selected = nil
                        self.dismiss()
                    }.buttonStyle(.link)
                }
                Spacer()
                Button("Cancel") { self.dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 540)
        .task(id: self.refresh) { await self.load() }
        .onDisappear { self.selectionTask?.cancel() }
    }

    @ViewBuilder private var sources: some View {
        if self.plan.choices.isEmpty {
            Text("No source available.").foregroundStyle(self.theme.look.secondaryText)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                    ForEach(Array(self.plan.choices.enumerated()), id: \.offset) { index, target in
                        Button {
                            self.plan.choose(index)
                            if self.plan.kind == .region { self.selectArea() } else { self.confirm() }
                        } label: {
                            HStack(spacing: self.theme.metrics.spacing.md) {
                                Image(systemName: self.symbol)
                                    .foregroundStyle(self.theme.look.secondaryText)
                                Text(verbatim: self.label(target, index: index))
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Spacer()
                                if target == self.selected { Image(systemName: "checkmark") }
                            }
                            .padding(self.theme.metrics.spacing.md)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .meetingHoverFeedback()
                        .disabled(self.choosing)
                        .accessibilityIdentifier("meeting.screen.source.\(index)")
                    }
                }
            }
            .frame(height: min(280, CGFloat(self.plan.choices.count) * 56 + 12))
            if self.plan.kind == .region {
                Text("Drag to select an area. Press Esc to cancel.").fluidText(.label)
            }
        }
    }

    private var symbol: String {
        switch self.plan.kind {
        case .display: "display"
        case .window: "macwindow"
        case .application: "app"
        case .region: "rectangle.dashed"
        }
    }

    private func confirm() {
        guard let choice = self.plan.video, self.system.allowed(),
              choice.generation == PrivateProfileStorage.current.generation else { return }
        self.selected = choice
        self.dismiss()
    }

    private func label(_ target: MeetingVideoWindow, index: Int) -> String {
        switch target.screenTarget {
        case .window: return target.application + " · " + target.title + " (#\(target.id))"
        case .application: return target.application + " · " + self.displayLabel(target)
        default: return self.displayLabel(target)
        }
    }

    private func displayLabel(_ target: MeetingVideoWindow) -> String {
        let number = self.plan.targets.filter { $0.screenTarget == .display }.firstIndex { $0.displayID == target.displayID } ?? 0
        let size = target.displaySize ?? .zero
        return AppLocalization.text("Display") + " \(number + 1) · \(Int(size.width)) × \(Int(size.height))"
    }

    private func selectArea() {
        guard let display = self.plan.selection?.displayID, !self.choosing else { return }
        self.choosing = true
        self.selectionTask = Task {
            defer { self.choosing = false }
            if let area = await self.system.area(display), !Task.isCancelled,
               self.plan.kind == .region, self.plan.selection?.displayID == display {
                self.plan.region = area
                self.confirm()
            }
        }
    }

    private func load() async {
        self.loading = true
        self.failure = nil
        self.plan = MeetingScreenPlan()
        defer { if !Task.isCancelled { self.loading = false } }
        guard self.system.allowed() else { self.failure = MeetingWindowMovie.Status.restricted.message; return }
        guard self.system.hasAccess() || self.system.requestAccess() else {
            self.failure = MeetingWindowMovie.Status.permission.message
            return
        }
        let profile = PrivateProfileStorage.current
        do {
            let targets = try await self.system.choices(profile)
            try Task.checkCancellation()
            guard PrivateProfileStorage.isReadable(profile) else { throw MeetingWindowMovie.Status.profile }
            self.plan.targets = targets
            if targets.isEmpty { self.failure = MeetingWindowMovie.Status.unavailable.message }
        } catch let error as MeetingWindowMovie.Status { self.failure = error.message }
        catch { self.failure = MeetingWindowMovie.Status.unavailable.message }
    }

}

/// Secondary operations stay out of the recording controls.
struct MeetingScreenImport: View {
    let onStarted: () -> Void
    @State private var importing = false
    @State private var importFailure = false

    var body: some View {
        Button("Import a screen recording…") { self.importMovies() }
            .buttonStyle(.link)
            .disabled(self.importing || !MeetingScreenRecorder.allowed)
            .accessibilityIdentifier("meeting.screen.import")
            .alert("Could not import the recording. Your original file is unchanged.", isPresented: self.$importFailure) {
                Button("OK", role: .cancel) {}
            }
    }

    private func importMovies() {
        let profile = PrivateProfileStorage.current
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.quickTimeMovie]
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first?.appendingPathComponent("Pichi Voice")
        panel.prompt = AppLocalization.text("Import")
        guard panel.runModal() == .OK, let url = panel.url, PrivateProfileStorage.isReadable(profile) else { return }
        self.importing = true
        let owner = PrivateProfileOperationOwner(registerForTransitions: true)
        Task {
            defer { self.importing = false }
            do {
                try await owner.perform {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let budget = try await MeetingVideoStorage.shared.budget(profile: profile)
                    guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                          let free = budget.free, size > 0, free >= size, budget.used <= Int64.max - Int64(size),
                          MeetingVideoBudget(used: budget.used + Int64(size), free: free - Int64(size))
                              .status(limitGB: SettingsStore.shared.meetingVideoLimitGB).allowsVideo
                    else { throw MeetingWindowMovie.Status.storage }
                    let saved = try await MeetingScreenHistory.save(movie: url, id: UUID(), startedAt: nil, profile: profile)
                    guard owner.isCurrent else { throw CancellationError() }
                    MeetingScreenRecorder.shared.savedRecording.send(saved)
                }
                self.onStarted()
            } catch {
                if owner.isCurrent { self.importFailure = true }
            }
        }
    }
}
#endif
