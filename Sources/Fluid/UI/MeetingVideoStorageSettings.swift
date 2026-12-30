import Combine
import SwiftUI

@MainActor
final class MeetingVideoStorageModel: ObservableObject {
    typealias Candidate = MeetingVideoFiles.Candidate
    enum Request: Equatable {
        case refresh, review, remove([Candidate]), idle
    }

    @Published private(set) var budget: MeetingVideoBudget?
    @Published private(set) var candidates: [Candidate] = []
    @Published private(set) var request: Request = .refresh
    @Published private(set) var message: String?
    @Published var selection = Set<UUID>()
    @Published var confirmation: [Candidate] = []
    private let storage: MeetingVideoStorage
    private let profile: PrivateProfileSnapshot

    init(storage: MeetingVideoStorage, profile: PrivateProfileSnapshot) {
        self.storage = storage
        self.profile = profile
    }

    func refresh() { self.request = .refresh }
    func review() { self.request = .review }

    func preview() {
        guard self.request == .idle else { return }
        self.confirmation = self.candidates.filter { self.selection.contains($0.id) }
    }

    func confirm(_ preview: [Candidate]) {
        guard self.request == .idle, !preview.isEmpty else { return }
        self.request = .remove(preview)
    }

    func clear() {
        self.confirmation = []
        self.candidates = []
        self.selection = []
        self.message = nil
        self.budget = nil
        self.request = .idle
    }

    /// SwiftUI owns the task and cancels it on dismissal. An idle view never repeats a deletion.
    func run() async {
        let request = self.request
        guard request != .idle else { return }
        self.message = nil
        self.selection = []
        self.candidates = []
        self.confirmation = []
        defer { if self.request == request { self.request = .idle } }
        do {
            switch request {
            case .review:
                let items = try await self.storage.review(profile: self.profile)
                guard self.request == request else { return }
                self.candidates = items
                if items.isEmpty { self.message = AppLocalization.text("No eligible videos older than 7 days.") }
            case let .remove(preview):
                let count = try await self.storage.deleteConfirmed(preview, profile: self.profile)
                guard self.request == request else { return }
                self.message = count == preview.count
                    ? AppLocalization.text("Selected videos deleted. Audio and transcripts are unchanged.")
                    : AppLocalization.text("Some videos could not be deleted or are now in use. Review the list again.")
            case .refresh, .idle: break
            }
            let budget = try await self.storage.budget(profile: self.profile)
            if self.request == request { self.budget = budget }
        } catch is CancellationError {
            if self.request == request { self.clear() }
        } catch {
            guard self.request == request else { return }
            self.budget = nil
            self.message = AppLocalization.text("Could not check video storage. Try again.")
        }
    }
}

struct MeetingVideoStorageSettings: View {
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @StateObject private var model = MeetingVideoStorageModel(storage: .shared, profile: PrivateProfileStorage.current)
    @StateObject private var settings = SettingsStore.shared.boundToCurrentPrivateProfile()

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            MeetingVideoSetting(settings: self.settings)
            FluidHairline()
            MeetingAdaptiveSetupRow(
                title: "Video quality",
                detail: "Applies to the next recording of a source you choose. The automatic call window has its own quality."
            ) {
                Menu {
                    Picker("Video quality", selection: self.$settings.meetingVideoQuality) {
                        ForEach(MeetingVideoQuality.allCases, id: \.self) { option in
                            Text(self.qualityText(option)).tag(option)
                        }
                    }.pickerStyle(.inline)
                } label: { Text(self.qualityText(self.settings.meetingVideoQuality)) }
                .fluidDropdownStyle(fillsWidth: true)
                .accessibilityLabel("Video quality")
            }
            FluidHairline()
            MeetingAdaptiveSetupRow(title: "Video storage limit", detail: "Changes apply immediately. Nothing is deleted automatically.") {
                Menu {
                    Picker("Video storage limit", selection: self.$settings.meetingVideoLimitGB) {
                        ForEach(MeetingVideoBudget.limitsGB, id: \.self) { limit in
                            Text(self.size(Int64(limit) * 1_000_000_000)).tag(limit)
                        }
                    }.pickerStyle(.inline)
                } label: { Text(self.limitText) }
                .fluidDropdownStyle(fillsWidth: true)
                .accessibilityLabel("Video storage limit")
            }
            if let budget = self.model.budget {
                Text(AppLocalization.format("%@ of %@ used for video", self.size(budget.used), self.limitText))
                    .fluidText(.label)
                if let warning = Self.warning(budget.status(limitGB: self.settings.meetingVideoLimitGB)) {
                    Text(warning).fluidText(.label).foregroundStyle(self.theme.palette.readableText(self.theme.palette.warning))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let message = self.model.message {
                Text(message).fluidText(.label).fixedSize(horizontal: false, vertical: true)
            }
            self.cleanup
        }
        .onAppear { self.model.refresh() }
        .task(id: self.model.request) { await self.model.run() }
        .onReceive(NotificationCenter.default.publisher(for: SettingsStore.privateProfileWillChange)) { _ in self.model.clear() }
        .onDisappear { self.model.clear() }
    }

    private var cleanup: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            if self.model.request != .idle {
                ProgressView().controlSize(.small)
            } else if self.model.candidates.isEmpty {
                HStack {
                    Button("Review old videos") { self.model.review() }.fluidAction()
                    Button("Refresh") { self.model.refresh() }.fluidAction()
                }
            } else {
                Text("Select videos older than 7 days. Audio and transcripts will stay.")
                    .fluidText(.label).fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(self.model.candidates) { item in
                            Toggle(isOn: self.selected(item.id)) {
                                HStack {
                                    Text(verbatim: item.title).lineLimit(1)
                                    Spacer()
                                    Text(item.endedAt, format: .dateTime.day().month().year().hour().minute())
                                    Text(self.size(item.bytes))
                                }.fluidText(.label)
                            }.toggleStyle(.checkbox)
                        }
                    }
                }
                .frame(maxHeight: 180)
                HStack {
                    Button("Cancel") { self.model.refresh() }.fluidAction()
                    Button("Delete selected videos", role: .destructive) { self.model.preview() }
                        .fluidAction(.destructive)
                        .disabled(self.model.selection.isEmpty)
                        .confirmationDialog(
                            AppLocalization.text("Delete selected videos permanently?"),
                            isPresented: Binding(get: { !self.model.confirmation.isEmpty }, set: { if !$0 { self.model.confirmation = [] } }),
                            titleVisibility: .visible,
                            presenting: self.model.confirmation
                        ) { preview in
                            Button("Delete", role: .destructive) { self.model.confirm(preview) }
                            Button("Cancel", role: .cancel) {}
                        } message: { preview in
                            Text(AppLocalization.format(
                                "Selected: %d. Video size: %@. Audio and transcripts will stay.",
                                preview.count,
                                self.size(preview.reduce(0) { $0 + $1.bytes })
                            ))
                        }
                }
            }
        }
    }

    private func selected(_ id: UUID) -> Binding<Bool> {
        Binding(get: { self.model.selection.contains(id) }, set: { value in
            if value { self.model.selection.insert(id) } else { self.model.selection.remove(id) }
        })
    }

    private var limitText: String { self.size(Int64(self.settings.meetingVideoLimitGB) * 1_000_000_000) }

    private func size(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file).locale(self.locale))
    }

    private func qualityText(_ quality: MeetingVideoQuality) -> String {
        AppLocalization.format("%dp, %d fps", quality.height, quality.fps)
    }

    static func warning(_ status: MeetingVideoBudget.Status) -> String? {
        switch status {
        case .ready: nil
        case .nearLimit: AppLocalization.text("Video storage is nearly full. Review old videos or increase the limit.")
        case .limitReached: AppLocalization.text("Video limit reached. Audio and transcription can continue.")
        case .lowDiskSpace: AppLocalization.text("Too little disk space for video. The remaining space is reserved for audio and transcription.")
        case .unavailable: AppLocalization.text("Could not check video storage. Try again.")
        case .restricted: AppLocalization.text("Video is unavailable for this recording.")
        }
    }
}
