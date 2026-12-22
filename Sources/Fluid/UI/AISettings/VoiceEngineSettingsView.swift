import SwiftUI

struct VoiceEngineSettingsView: View {
    @ObservedObject var viewModel: VoiceEngineSettingsViewModel
    @ObservedObject var settings: SettingsStore
    @Environment(\.colorScheme) var colorScheme
    @State var isShowingNemotronLanguagePicker = false
    @State var isShowingWhisperLanguagePicker = false
    @State var isShowingSpeechModelDetails = false
    @State var whisperLanguageSearchText = ""
    @State var isShowingAppleSpeechLocalePicker = false
    @State var appleSpeechLocaleSearchText = ""
    @State var pendingModelDeletion: ModelDeletionRequest?
    @State var appleSpeechLocaleOptions: [AppleSpeechLocaleOption] = []
    let theme: AppTheme

    var voiceEngineTitleText: Color {
        self.theme.palette.primaryText
    }

    var voiceEngineSecondaryText: Color {
        self.theme.palette.primaryText
    }

    var voiceEngineTertiaryText: Color {
        self.theme.palette.secondaryText
    }

    var body: some View {
        self.speechRecognitionCard
            .confirmsModelDeletion(self.$pendingModelDeletion)
            .onAppear { self.viewModel.onAppear() }
            .onFluidPagePresented { self.viewModel.refreshCatalog() }
            .onChange(of: self.settings.selectedSpeechModel) { _, newValue in
                self.viewModel.handleSelectedSpeechModelChange(newValue)
            }
    }
}
