import SwiftUI

/// What Pichi Voice adds to a speech model's detail panel: what the adapter says about the engine and
/// its hardware, where the files came from, and importing a folder instead of the default download.
struct SpeechModelPichiFacts: View {
    @Environment(\.theme) private var theme
    @ObservedObject var viewModel: VoiceEngineSettingsViewModel
    let model: SettingsStore.SpeechModel

    var body: some View {
        if let metadata = self.viewModel.speechModelLibraryMetadata(self.model) {
            FluidFactRow(label: "Processor", value: AppLocalization.text(metadata.processor))
            FluidFactRow(label: "Memory", value: AppLocalization.text(metadata.recommendedMemory))
                .help("Recommended system RAM, not measured model memory usage. The size above is disk space.")
            self.note(metadata.features)
        }
        if let execution = self.viewModel.speechModelExecutionStatus(self.model) {
            FluidFactRow(label: "Runs on", value: AppLocalization.text(execution.backend.label))
                .help("The configured execution device is not a live utilization measurement.")
            if let reason = execution.fallbackReason {
                Label(AppLocalization.text(reason), systemImage: "exclamationmark.triangle.fill")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.palette.readableText(self.theme.palette.warning))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, self.theme.metrics.spacing.sm)
            }
        }
        if let source = self.model.modelFolderSourceLabel {
            FluidFactRow(label: "Model source") {
                Text(AppLocalization.text(source))
                if self.model.supportsFolderImport, self.model.supportsAutomaticDownload {
                    self.sourceMenu
                }
            }
        }
        if let credit = self.model.creditLine {
            self.note(credit)
        }
    }

    private var sourceMenu: some View {
        Menu("Other options") {
            if let source = self.model.defaultDownloadSourceName {
                Button("Use \(source) model (default)") { self.viewModel.useDefaultSpeechModelSource(self.model) }
            }
            Button("Import model folder...") { self.viewModel.importSpeechModel(self.model) }
        }
        .fixedSize()
        .help("Download the default model or import a supported local model folder.")
        .accessibilityLabel("Other model options")
        .disabled(self.viewModel.areSpeechModelActionsBlocked)
    }

    private func note(_ text: String) -> some View {
        Text(AppLocalization.text(text))
            .fluidText(.label)
            .foregroundStyle(self.theme.look.tertiaryText)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, self.theme.metrics.spacing.sm)
    }
}

/// The picker's footer while a model folder is being copied, or the default source restored.
struct SpeechModelImportStatus: View {
    @Environment(\.theme) private var theme
    @ObservedObject var viewModel: VoiceEngineSettingsViewModel

    var body: some View {
        ProgressView().controlSize(.small)
        Text(AppLocalization.text(self.status))
            .fluidText(.label)
            .foregroundStyle(self.theme.look.secondaryText)
        Spacer(minLength: 0)
        Button("Cancel", action: self.viewModel.cancelModelImport)
            .fluidAction(size: .large)
            .disabled(self.viewModel.isCancellingModelImport)
    }

    private var status: String {
        if self.viewModel.isCancellingModelImport { return "Cancelling…" }
        return self.viewModel.isRestoringDefaultModelSource ? "Changing model source..." : "Importing..."
    }
}
