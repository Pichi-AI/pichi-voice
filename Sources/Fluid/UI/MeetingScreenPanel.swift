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
    var index = 0
    var region: CGRect?
    var microphones: [MeetingMicrophoneIdentity] = []
    var microphoneIndex: Int = -1
    var applications: [MeetingApplicationIdentity] = []
    var soundIndex: Int = -1
    var quality = MeetingVideoQuality.p1080

    var choices: [MeetingVideoWindow] { self.targets.filter { $0.screenTarget == self.kind.target } }
    var selection: MeetingVideoWindow? {
        let list = self.choices
        guard list.indices.contains(self.index) else { return nil }
        return list[self.index]
    }

    var request: MeetingScreenRecorder.Request? {
        guard var target = self.selection else { return nil }
        if self.kind == .region {
            guard let region, let cropped = target.cropping(to: region) else { return nil }
            target = cropped
        }
        let sound: MeetingApplicationAudioSource?
        switch self.soundIndex {
        case -1: sound = nil
        case -2: sound = .systemAudio
        default:
            guard self.applications.indices.contains(self.soundIndex) else { return nil }
            sound = .application(self.applications[self.soundIndex])
        }
        guard self.microphoneIndex == -1 || self.microphones.indices.contains(self.microphoneIndex) else { return nil }
        return .init(video: target, sound: sound, microphone: self.microphoneIndex == -1 ? nil : self.microphones[self.microphoneIndex],
                     quality: self.quality)
    }

    mutating func change(_ kind: Kind) {
        self.kind = kind
        self.index = 0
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
    @ObservedObject private var recorder = MeetingScreenRecorder.shared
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

struct MeetingScreenPanel: View {
    @ObservedObject var recorder: MeetingScreenRecorder
    let onStarted: () -> Void
    @State private var importing = false
    @State private var importFailure = false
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
                Label("Record screen", systemImage: "rectangle.dashed.badge.record")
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
                if !CGPreflightScreenCaptureAccess() {
                    Button("Screen Recording Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                            NSWorkspace.shared.open(url)
                        }
                    }.fluidAction()
                }
            } else {
                self.sources
            }
            Text("Saved in your meeting history. No camera or automatic upload.")
                .fluidText(.label).foregroundStyle(self.theme.look.secondaryText).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Import a screen recording…") { self.importMovies() }
                    .buttonStyle(.link)
                    .disabled(self.importing || self.choosing || !MeetingScreenRecorder.allowed)
                    .accessibilityIdentifier("meeting.screen.import")
                if self.importing { ProgressView().controlSize(.small) }
                Spacer()
                Button("Start recording") {
                    guard let request = self.plan.request else { return }
                    self.recorder.start(request)
                    if self.recorder.phase.busy { self.onStarted() } else { self.failure = self.recorder.failure }
                }
                .keyboardShortcut(.defaultAction)
                .fluidAction(.primary)
                .disabled(self.loading || self.choosing || self.importing || self.failure != nil || self.plan.request == nil || self.recorder.phase.busy)
                .accessibilityIdentifier("meeting.screen.begin")
            }
        }
        .alert("Could not import the recording. Your original file is unchanged.", isPresented: self.$importFailure) {
            Button("OK", role: .cancel) {}
        }
        .frame(maxWidth: 650, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: self.refresh) { await self.load() }
        .onDisappear { self.selectionTask?.cancel() }
    }

    private var sources: some View {
        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 16) {
            GridRow {
                Text("Video source").fluidText(.rowTitle)
                if self.plan.choices.isEmpty {
                    Text("No source available.").foregroundStyle(.secondary)
                } else {
                    Picker("Video source", selection: Binding(get: { self.plan.index }, set: { self.plan.choose($0) })) {
                        ForEach(Array(self.plan.choices.enumerated()), id: \.offset) { i, target in
                            Text(verbatim: self.label(target, index: i)).tag(i)
                        }
                    }
                    .labelsHidden().accessibilityIdentifier("meeting.screen.source")
                }
            }
            if self.plan.kind == .region {
                GridRow {
                    Text("Selected area").fluidText(.rowTitle)
                    HStack {
                        Button("Select area…") { self.selectArea() }.fluidAction()
                            .disabled(self.choosing || self.plan.selection == nil)
                            .accessibilityIdentifier("meeting.screen.area")
                        if let region = self.plan.region {
                            Text(verbatim: "\(Int(region.width)) × \(Int(region.height))").monospacedDigit()
                        }
                    }
                }
            }
            GridRow {
                Text("Computer audio").fluidText(.rowTitle)
                Picker("Computer audio", selection: self.$plan.soundIndex) {
                    Text("Off").tag(-1)
                    Text("All system audio").tag(-2)
                    Divider()
                    ForEach(Array(self.plan.applications.enumerated()), id: \.offset) { i, app in
                        Text(verbatim: app.displayName).tag(i)
                    }
                }.labelsHidden().accessibilityIdentifier("meeting.screen.audio")
            }
            GridRow {
                Text("Microphone").fluidText(.rowTitle)
                Picker("Microphone", selection: self.$plan.microphoneIndex) {
                    Text("Off").tag(-1)
                    ForEach(Array(self.plan.microphones.enumerated()), id: \.offset) { i, microphone in
                        Text(verbatim: microphone.displayName).tag(i)
                    }
                }.labelsHidden().accessibilityIdentifier("meeting.screen.microphone")
            }
            GridRow {
                Text("Video quality").fluidText(.rowTitle)
                Picker("Video quality", selection: self.$plan.quality) {
                    Text("720p · Compact").tag(MeetingVideoQuality.p720)
                    Text("1080p · More detail").tag(MeetingVideoQuality.p1080)
                }.labelsHidden().pickerStyle(.segmented)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func label(_ target: MeetingVideoWindow, index: Int) -> String {
        switch target.screenTarget {
        case .window: return target.application + " · " + target.title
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
            if let area = await MeetingRegionPicker.select(displayID: display), !Task.isCancelled,
               self.plan.kind == .region, self.plan.selection?.displayID == display {
                self.plan.region = area
            }
        }
    }

    private func load() async {
        self.loading = true
        self.failure = nil
        self.plan = MeetingScreenPlan()
        defer { if !Task.isCancelled { self.loading = false } }
        guard MeetingScreenRecorder.allowed else { self.failure = MeetingWindowMovie.Status.restricted.message; return }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            self.failure = MeetingWindowMovie.Status.permission.message
            return
        }
        let profile = PrivateProfileStorage.current
        do {
            async let inputs = MeetingCaptureSourceCatalog.availableMicrophones()
            async let apps = try? MeetingCaptureSourceCatalog.availableApplications()
            let targets = try await MeetingWindowScreenSource.screenChoices(profile: profile)
            let (microphones, applications) = await (inputs, apps)
            try Task.checkCancellation()
            guard PrivateProfileStorage.isReadable(profile) else { throw MeetingWindowMovie.Status.profile }
            self.plan.targets = targets
            self.plan.microphones = microphones
            self.plan.applications = (applications ?? []).filter { $0.processID != nil && $0.capturesAllInstances != true }
            if targets.isEmpty { self.failure = MeetingWindowMovie.Status.unavailable.message }
        } catch let error as MeetingWindowMovie.Status { self.failure = error.message }
        catch { self.failure = MeetingWindowMovie.Status.unavailable.message }
    }

    private func importMovies() {
        let profile = PrivateProfileStorage.current
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.quickTimeMovie]
        panel.allowsMultipleSelection = true
        panel.directoryURL = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first?.appendingPathComponent("Pichi Voice")
        panel.prompt = AppLocalization.text("Import")
        guard panel.runModal() == .OK, PrivateProfileStorage.isReadable(profile) else { return }
        let urls = panel.urls
        self.importing = true
        let owner = PrivateProfileOperationOwner(registerForTransitions: true)
        Task {
            defer { self.importing = false }
            do {
                try await owner.perform {
                    for url in urls {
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
                        self.recorder.savedRecording.send(saved)
                    }
                }
                self.onStarted()
            } catch {
                if owner.isCurrent { self.importFailure = true }
            }
        }
    }
}
#endif
