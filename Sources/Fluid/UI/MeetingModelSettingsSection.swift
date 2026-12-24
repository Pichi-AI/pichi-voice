import SwiftUI

struct MeetingModelSettingsSection: View {
    let processingMode: MeetingSpeakerProcessingMode
    let onModelImported: @MainActor () -> Void
    @Environment(\.theme) private var theme
    @ObservedObject private var store: MeetingDiarizationModelStore

    init(store: MeetingDiarizationModelStore, processingMode: MeetingSpeakerProcessingMode,
         onModelImported: @escaping @MainActor () -> Void) {
        self._store = ObservedObject(wrappedValue: store)
        self.processingMode = processingMode
        self.onModelImported = onModelImported
    }

    var body: some View {
        FluidManagementGroup(title: AppLocalization.text("Speaker labels")) {
            HStack(spacing: self.theme.metrics.spacing.lg) {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                    Text("Identify each speaker")
                        .fluidText(.rowTitle)
                        .foregroundStyle(self.theme.look.text)
                    self.status
                    Text(self.details)
                        .fluidText(.label)
                        .foregroundStyle(self.theme.look.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: self.theme.metrics.spacing.md)
                if case .failed = self.store.state {
                    Button("Try again") { self.store.prepareInBackground() }
                        .fluidAction()
                        .disabled(!CPUArchitecture.isAppleSilicon)
                }
            }
        }
        .task(id: ObjectIdentifier(self.store)) { self.store.prepareInBackground() }
        .onChange(of: self.store.state) { _, state in
            if case .ready = state { self.onModelImported() }
        }
    }

    private var details: String {
        guard CPUArchitecture.isAppleSilicon else {
            return AppLocalization.text("Automatic speaker separation requires Apple Silicon. GigaAM can transcribe recordings on Intel with unknown speaker identities.")
        }
        if case let .ready(installed) = self.store.state {
            let size = installed.totalByteCount.formatted(.byteCount(style: .file).locale(AppLocalization.locale))
            return AppLocalization.format("Nemotron 3 Diarization · %@ · stays on this Mac", size)
        }
        return self.processingMode == .streaming
            ? AppLocalization.text("Downloads once and stays on this Mac. Speaker identification runs locally during recording.")
            : AppLocalization.text("Downloads once and stays on this Mac. Speaker identification runs locally after recording.")
    }

    @ViewBuilder private var status: some View {
        switch self.store.state {
        case .idle, .checking:
            HStack(spacing: self.theme.metrics.spacing.sm) {
                ProgressView().controlSize(.small)
                Text("Checking model…")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
            }
        case let .downloading(fraction):
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                FluidProgressBar(fraction: fraction)
                    .frame(maxWidth: 220)
                Text(fraction < 1 ? "Downloading · \(Int(fraction * 100))%" : AppLocalization.text("Installing…"))
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .fluidMonospacedDigit()
            }
        case .ready:
            Label(self.processingMode == .streaming
                ? AppLocalization.text("Ready · runs during recording")
                : AppLocalization.text("Ready · runs after recording"), systemImage: "checkmark.circle.fill")
                .fluidText(.label)
                .foregroundStyle(self.theme.look.secondaryText)
        case let .failed(message):
            FluidWarningLabel(message)
        }
    }
}
