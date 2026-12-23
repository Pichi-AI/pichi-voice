import Foundation

nonisolated extension TranscriptionResult {
    /// Shared bytes for direct service exports and immutable FileDocument snapshots.
    var textExportData: Data {
        Data(self.textExport.utf8)
    }

    func jsonExportData() throws -> Data {
        try self.jsonExport
    }
}

/// Stable UI state survives interface-language changes while transcription continues.
/// Only these known catalog keys are localized; file names and transcript content remain data.
nonisolated enum FileTranscriptionStatus: Equatable, Sendable {
    case idle, preparingModels, modelsReady, analyzingAudio, identifyingSpeakers, complete
    case transcribingAudio(durationSeconds: Int?)
    case transcribing(percent: Int)
    case transcribingSpeakerSegments(index: Int, total: Int)

    func text(language: PichiInterfaceLanguage = AppLocalization.language, bundle: Bundle = .main) -> String {
        switch self {
        case .idle: return ""
        case .preparingModels: return AppLocalization.text("Preparing ASR models...", language: language, bundle: bundle)
        case .modelsReady: return AppLocalization.text("Models ready", language: language, bundle: bundle)
        case .analyzingAudio: return AppLocalization.text("Analyzing audio file...", language: language, bundle: bundle)
        case .identifyingSpeakers: return AppLocalization.text("Identifying speakers...", language: language, bundle: bundle)
        case .complete: return AppLocalization.text("Complete!", language: language, bundle: bundle)
        case let .transcribingAudio(durationSeconds):
            if let durationSeconds {
                return AppLocalization.format("Transcribing audio (%llds)...", language: language, bundle: bundle, arguments: [durationSeconds])
            }
            return AppLocalization.text("Transcribing audio...", language: language, bundle: bundle)
        case let .transcribing(percent):
            return AppLocalization.format("Transcribing... %lld%%", language: language, bundle: bundle, arguments: [percent])
        case let .transcribingSpeakerSegments(index, total):
            return AppLocalization.format("Transcribing speaker segments (%lld/%lld)...", language: language, bundle: bundle, arguments: [index, total])
        }
    }
}

nonisolated extension SpeakerLabeledTranscriptionPolicy {
    /// The diarizer numbers voices in English, as "Speaker 1". A file transcript names them in the
    /// interface language, like a meeting does.
    static func speakerName(_ label: String, language: PichiInterfaceLanguage = AppLocalization.language) -> String {
        guard let number = label.split(separator: " ").last.flatMap({ Int($0) }) else { return label }
        return AppLocalization.format("Speaker %lld", language: language, bundle: .main, arguments: [number])
    }
}

nonisolated extension ASRTranscriptionResult {
    /// What the model tells about the time of its words: of each one, or only of its phrases. For dictations too.
    /// From a model that tells nothing, a later piece of a long sound is at least known to begin there. The first piece
    /// stands before it without a time, or its words would be looked for in the second one.
    func heard(from offset: TimeInterval = 0) -> [TranscriptWordTimes.Heard] {
        if !self.wordTimings.isEmpty { return self.wordTimings.map { .init(text: $0.text, start: $0.start + offset) } }
        if !self.segmentTimings.isEmpty { return self.segmentTimings.map { .init(text: $0.text, start: $0.start + offset) } }
        return [.init(text: self.text, start: offset > 0 ? offset : nil)]
    }
}
