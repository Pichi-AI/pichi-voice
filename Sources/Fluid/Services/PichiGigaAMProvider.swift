import Foundation
import os
import PichiGigaAM
#if os(iOS)
import UIKit
#endif

extension GigaAMModelDescriptor {
    /// The E2E tokenizer identifies formatted exports; older character exports do not
    /// inherit their punctuation claims or the measured v5 CPU speed.
    nonisolated var libraryMetadata: SpeechModelLibraryMetadata {
        if case .gguf = self.format {
            return SpeechModelLibraryMetadata(
                size: String(format: "~%.1f MiB", Double(self.modelByteCount ?? 0) / 1_048_576),
                processor: "GPU preferred; CPU fallback",
                recommendedMemory: "4 GB+ RAM recommended",
                features: "Punctuation, capitalization and text normalization. Quantized Q8 model for GPU and CPU.",
                performanceRatings: .init(speedRating: 4, accuracyRating: 4, speedPercent: 0.90, accuracyPercent: 0.90),
                performanceExplanation: "The published quantized GigaAM model uses the same file on every device. GPU is preferred; CPU is used when GPU execution is unavailable, fails or cannot fit the available memory budget. Library percentages are relative product ratings, not measured accuracy.",
                cardDescription: "Compact Russian speech recognition with automatic punctuation and text normalization. Runs locally on Apple Silicon and Intel Macs.",
                hardwareLabel: "Apple Silicon"
            )
        }
        if case .coreML = self.format {
            #if os(macOS) && arch(arm64)
            let processor = "Neural Engine / CPU"
            #else
            let processor = "GPU preferred; CPU fallback"
            #endif
            return SpeechModelLibraryMetadata(
                size: String(format: "~%.1f MiB", Double(self.artifacts.compactMap(\.byteCount).reduce(0, +)) / 1_048_576),
                processor: processor,
                recommendedMemory: "8 GB+ RAM recommended",
                features: "Punctuation, capitalization and text normalization. Published Core ML model.",
                performanceRatings: .init(speedRating: 4, accuracyRating: 4, speedPercent: 0.90, accuracyPercent: 0.90),
                performanceExplanation: "GigaAM uses one Core ML package for live text, final recognition and acoustic dictionary features. On Apple Silicon, Core ML can use the Neural Engine. Library percentages are relative product ratings, not measured accuracy.",
                cardDescription: "Russian speech recognition with automatic punctuation and text normalization. Runs locally using Core ML.",
                hardwareLabel: "Apple Silicon"
            )
        }
        if let modelBytes = self.modelByteCount, let vocabularyBytes = self.vocabularyByteCount {
            return SpeechModelLibraryMetadata(
                size: String(format: "~%.1f MiB", Double(modelBytes + vocabularyBytes) / 1_048_576),
                processor: "Apple Silicon / Intel CPU",
                recommendedMemory: "4 GB+ RAM recommended",
                features: "Punctuation, capitalization and text normalization. Compact INT8 model.",
                performanceRatings: .init(speedRating: 4, accuracyRating: 4, speedPercent: 0.90, accuracyPercent: 0.90),
                performanceExplanation: "Relative library ratings for Russian: speed 90%, accuracy 90%. These are product scores, not measured transcription accuracy. This compact INT8 export has not been evaluated for WER or benchmarked for CPU speed.",
                cardDescription: "Compact Russian speech recognition with automatic punctuation and text normalization. Runs locally on Apple Silicon and Intel Macs.",
                hardwareLabel: "Apple Silicon / Intel CPU"
            )
        }
        let formatted = self.vocabularyFile != nil
        return SpeechModelLibraryMetadata(
            size: formatted ? "~435.2 MiB" : "~428.8 MiB",
            processor: "Apple Silicon / Intel CPU",
            recommendedMemory: "4 GB+ RAM recommended",
            features: formatted
                ? "Punctuation, capitalization and text normalization. FP16 optimization and a trained end-of-utterance head."
                : "Russian recognition with FP16 optimization and a trained end-of-utterance head. This character export does not add punctuation or capitalization.",
            performanceRatings: .init(speedRating: 4, accuracyRating: 4, speedPercent: 0.90, accuracyPercent: 0.90),
            performanceExplanation: self.id == "gigaam-v3-e2e-eou-v5"
                ? "Relative library ratings for Russian: speed 90%, accuracy 90%. These are product scores, not measured transcription accuracy. Reference speed: 8.48 seconds of synthetic Russian speech processed in 0.97 seconds on an Apple M4 Max CPU, excluding model loading. The publisher reports average WER of 12.0% for the base GigaAM v3 E2E CTC across ten datasets. Lower WER is better. The optimized export has not been evaluated on those datasets."
                : "Relative library ratings for Russian: speed 90%, accuracy 90%. These are product scores, not measured transcription accuracy. CPU speed has not been benchmarked for this export. The publisher reports average WER of 9.1% for the base GigaAM v3 CTC across ten datasets. Lower WER is better. The optimized export has not been evaluated on those datasets.",
            cardDescription: formatted
                ? "Compact Russian speech recognition with automatic punctuation and text normalization. Runs locally on Apple Silicon and Intel Macs."
                : "Local Russian speech recognition on Apple Silicon and Intel CPUs.",
            hardwareLabel: "Apple Silicon / Intel CPU"
        )
    }
}

/// Local, hash-verified optimized GigaAM exports. Import copies only model artifacts
/// into our storage; private recordings, dictionaries and training data stay outside it.
final nonisolated class PichiGigaAMModelStore: @unchecked Sendable {
    typealias Download = @Sendable (URL, Int64, @escaping @Sendable (Int64, Int64) -> Void) async throws -> (URL, URLResponse)
    static let shared = PichiGigaAMModelStore()
    static var defaultDownloadByteCount: Int64 {
        self.shared.downloadDescriptor.artifacts.compactMap(\.byteCount).reduce(0, +)
    }

    static var supportsDefaultDownload: Bool { self.shared.downloadDescriptor.downloadBaseURL != nil }
    static var preferredLibraryMetadata: SpeechModelLibraryMetadata? { self.shared.downloadDescriptor.libraryMetadata }
    var defaultModelFingerprint: String { self.downloadDescriptor.fingerprint }
    private static let directoryPreferenceKey = "pichiGigaAMModelDirectory"
    private static let importedModelPreferenceKey = "pichiGigaAMImportedModelID"
    private let overriddenDirectory: URL?
    private let preferences: UserDefaults
    private let environment: [String: String]
    private let downloadDescriptor: GigaAMModelDescriptor
    private let defaultCPUReason: GigaAMExecutionStatus.FallbackReason?
    private let importDescriptors: [GigaAMModelDescriptor]
    private let download: Download
    private let isCompleteBackup: @Sendable (GigaAMModelDescriptor, URL) throws -> Bool

    /// A cheap catalog scan cannot distinguish an old file from an explicitly selected import.
    /// Freeze the chosen descriptor, directory and write ownership before an async operation.
    struct Selection: Sendable {
        let descriptor: GigaAMModelDescriptor
        let root: URL
        let allowsDownload: Bool
        let fallbackReason: GigaAMExecutionStatus.FallbackReason?
        init(descriptor: GigaAMModelDescriptor, root: URL, allowsDownload: Bool,
             fallbackReason: GigaAMExecutionStatus.FallbackReason? = nil) {
            self.descriptor = descriptor; self.root = root; self.allowsDownload = allowsDownload
            self.fallbackReason = fallbackReason
        }
    }

    init(directory: URL? = nil, downloadDescriptor: GigaAMModelDescriptor? = nil,
         importDescriptors: [GigaAMModelDescriptor] = GigaAMModelCatalog.models,
         preferences: UserDefaults = PrivateProfileDefaults.shared,
         environment: [String: String] = ProcessInfo.processInfo.environment,
         resourcePolicy: GigaAMResourcePolicy = .current,
         download: @escaping Download = { try await PichiStagedModelDirectory.download($0, maximumBytes: $1, progress: $2) },
         isCompleteBackup: @escaping @Sendable (GigaAMModelDescriptor, URL) throws -> Bool = {
             try PichiGigaAMModelStore.backupHolds($0, in: $1)
         }) {
        self.overriddenDirectory = directory
        self.preferences = preferences
        self.environment = environment
        self.downloadDescriptor = downloadDescriptor ?? resourcePolicy.preferredDownload
        self.defaultCPUReason = downloadDescriptor == nil ? resourcePolicy.defaultCPUReason : nil
        self.importDescriptors = importDescriptors
        self.download = download
        self.isCompleteBackup = isCompleteBackup
    }

    // The installation's storage namespace, shared with every other model directory.
    static var defaultDirectory: URL { AppBrand.modelsDirectory.appendingPathComponent("GigaAM", isDirectory: true) }

    /// Legacy directory preferences alone do not opt an existing installation into private weights.
    var directory: URL {
        if let overriddenDirectory { return overriddenDirectory }
        if let path = self.environment["PICHI_GIGAAM_MODEL_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return Self.defaultDirectory
    }

    var usesImportedModelSource: Bool {
        if self.preferences.string(forKey: Self.importedModelPreferenceKey) != nil { return true }
        guard let selection = try? self.selectedArtifact() else { return false }
        return selection.descriptor.id != self.downloadDescriptor.id
    }

    private var registeredDescriptors: [GigaAMModelDescriptor] {
        [self.downloadDescriptor] + self.importDescriptors.filter { $0.id != self.downloadDescriptor.id }
    }

    /// Metadata-only capability used while freezing admission, before model load.
    func encoderDictionarySupported(fingerprint: String) -> Bool {
        #if os(macOS)
        if fingerprint == GigaAMModelCatalog.coreMLModel.fingerprint { return true }
        #endif
        return GigaAMRuntime.encoderFeatureAPIAvailable &&
            self.registeredDescriptors.first(where: { $0.fingerprint == fingerprint })?.format == .gguf
    }

    func selectedArtifact() throws -> Selection {
        let root = self.directory.standardizedFileURL
        // Saved meetings pass the exact installed artifact folder. This explicit reference is
        // independent of the user's current source preference and never starts a download.
        if self.overriddenDirectory != nil,
           let descriptor = self.registeredDescriptors.first(where: { $0.id == root.lastPathComponent }) {
            return Selection(descriptor: descriptor, root: root, allowsDownload: false)
        }
        // The developer environment override remains an explicit, read-only source.
        if self.overriddenDirectory == nil,
           let path = self.environment["PICHI_GIGAAM_MODEL_DIR"], !path.isEmpty {
            let descriptor = self.registeredDescriptors.first { Self.locate($0, in: root) != nil } ?? self.downloadDescriptor
            return Selection(descriptor: descriptor, root: root, allowsDownload: false)
        }
        if let importedID = self.preferences.string(forKey: Self.importedModelPreferenceKey) {
            guard let descriptor = self.registeredDescriptors.first(where: { $0.id == importedID }) else {
                throw GigaAMError.incompatibleModel
            }
            return Selection(descriptor: descriptor, root: root, allowsDownload: false)
        }
        return Selection(descriptor: self.downloadDescriptor, root: root, allowsDownload: true,
                         fallbackReason: self.defaultCPUReason)
    }

    private static func locate(_ descriptor: GigaAMModelDescriptor, in root: URL) -> URL? {
        let direct = [root.appendingPathComponent(descriptor.id, isDirectory: true), root]
        if let found = direct.first(where: { descriptor.filesExist(in: $0) }) { return found }
        // Version 0.3.1 installed these exact pinned bytes as an optional companion.
        // Use them in place so old URLs remain valid and an upgrade works offline.
        if descriptor == GigaAMModelCatalog.coreMLModel {
            let previous = self.previousCoreMLDirectory(in: root)
            if descriptor.filesExist(in: previous) { return previous }
        }
        return nil
    }

    // Disk scans in the model picker remain cheap. Full digests are verified off the
    // main actor during import and preparation, never on a SwiftUI render.
    func modelsExistOnDisk(selection admittedSelection: Selection? = nil) -> Bool {
        (try? self.installedModel(selection: admittedSelection)) != nil
    }

    func installedModel(selection admittedSelection: Selection? = nil) throws -> (descriptor: GigaAMModelDescriptor, directory: URL) {
        let selection = try admittedSelection ?? self.selectedArtifact()
        guard let directory = Self.locate(selection.descriptor, in: selection.root) else {
            throw GigaAMError.missingModels(selection.root)
        }
        return (selection.descriptor, directory)
    }

    /// A resumable meeting binds content identity and its saved directory, not mutable UI selection.
    func installedModel(matchingFingerprint fingerprint: String) throws -> (descriptor: GigaAMModelDescriptor, directory: URL) {
        let root = self.directory.standardizedFileURL
        guard let descriptor = self.registeredDescriptors.first(where: { $0.fingerprint == fingerprint }),
              let directory = Self.locate(descriptor, in: root) else {
            throw GigaAMError.missingModels(root)
        }
        return (descriptor, directory)
    }

    func installedModelFingerprint() throws -> String {
        try self.installedModel().descriptor.fingerprint
    }

    /// Queued meetings retain a fingerprint and owned directory rather than a
    /// live source preference. Recover only the matching automatic policy reason.
    func automaticCPUReason(forFingerprint fingerprint: String, directory: URL) -> GigaAMExecutionStatus.FallbackReason? {
        let owned = Self.defaultDirectory.appendingPathComponent(self.downloadDescriptor.id, isDirectory: true)
        let path = directory.standardizedFileURL.path
        let previousCoreML = self.downloadDescriptor == GigaAMModelCatalog.coreMLModel &&
            path == Self.previousCoreMLDirectory(in: Self.defaultDirectory).standardizedFileURL.path
        guard fingerprint == self.downloadDescriptor.fingerprint,
              path == owned.standardizedFileURL.path || previousCoreML,
              self.preferences.string(forKey: Self.importedModelPreferenceKey) == nil,
              self.environment["PICHI_GIGAAM_MODEL_DIR"]?.isEmpty ?? true else { return nil }
        return self.defaultCPUReason
    }

    private static func previousCoreMLDirectory(in root: URL) -> URL {
        root.appendingPathComponent("DictationPreview", isDirectory: true)
            .appendingPathComponent(GigaAMModelCatalog.coreMLModel.id, isDirectory: true)
    }

    /// Preparation only downloads the pinned public source unless a verified import was
    /// explicitly selected. Existing private files are preserved, but do not select themselves.
    func ensureInstalled(selection admittedSelection: Selection? = nil, progressHandler: ((ModelPreparationProgress) -> Void)? = nil) async throws -> (descriptor: GigaAMModelDescriptor, directory: URL) {
        try Task.checkCancellation()
        let selection = try admittedSelection ?? self.selectedArtifact()
        let destinationRoot = selection.root
        let descriptor = selection.descriptor
        if let installed = Self.locate(descriptor, in: destinationRoot) { return (descriptor, installed) }
        // The restore hashes whole backups: keep it off the caller's actor, as import does.
        let isCompleteBackup = self.isCompleteBackup
        let restore = Task.detached(priority: .userInitiated) {
            self.restoreLegacyBackupUnlessFailedBefore(descriptor, in: destinationRoot, isComplete: isCompleteBackup)
        }
        let restored = await withTaskCancellationHandler { await restore.value } onCancel: { restore.cancel() }
        if let restored { return (descriptor, restored) }
        guard selection.allowsDownload else { throw GigaAMError.missingModels(destinationRoot) }
        let relay = ModelPreparationProgressRelay(progressHandler)
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard let source = descriptor.downloadBaseURL, source.scheme == "https",
                  !descriptor.artifacts.isEmpty,
                  descriptor.artifacts.allSatisfy({ ($0.byteCount ?? 0) > 0 }) else {
                throw GigaAMError.incompatibleModel
            }
            try Self.validateOwned(destinationRoot, in: destinationRoot)
            let manager = FileManager.default
            try manager.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
            try Self.validateOwned(destinationRoot, in: destinationRoot)
            PichiStagedModelDirectory.removeStale(in: destinationRoot, prefixes: Self.stagePrefixes)
            let stage = try PichiStagedModelDirectory.create(in: destinationRoot, prefix: ".download-")
            defer { try? manager.removeItem(at: stage) }
            relay.report(.preparingDownload)
            let totalBytes = descriptor.artifacts.compactMap(\.byteCount).reduce(0, +)
            var completedBytes: Int64 = 0
            for artifact in descriptor.artifacts {
                let filename = artifact.path
                let byteCount = artifact.byteCount!
                try Task.checkCancellation()
                let base = completedBytes
                let (temporaryURL, response) = try await self.download(source.appendingPathComponent(filename), byteCount) { written, _ in
                    relay.report(.downloading(min(0.999, Double(base + written) / Double(totalBytes))))
                }
                defer { try? manager.removeItem(at: temporaryURL) }
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    throw URLError(.badServerResponse)
                }
                try Task.checkCancellation()
                let attributes = try manager.attributesOfItem(atPath: temporaryURL.path)
                guard (attributes[.size] as? NSNumber)?.int64Value == byteCount else {
                    throw GigaAMError.checksumMismatch(filename)
                }
                let targetFile = stage.appendingPathComponent(filename)
                try manager.createDirectory(at: targetFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.moveItem(at: temporaryURL, to: targetFile)
                completedBytes += byteCount
            }
            try descriptor.verify(in: stage)
            try Task.checkCancellation()
            let target = try Self.publish(stage, descriptor: descriptor, destinationRoot: destinationRoot)
            relay.report(.downloading(1))
            return target
        }
        let target = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        return (descriptor, target)
    }

    private static func validateOwned(_ url: URL, in root: URL) throws {
        try PichiStagedModelDirectory.refuseLinks(to: url, in: root, appFolder: AppBrand.applicationSupportDirectory)
    }

    /// An imported model cannot be downloaded again. An update by a build before atomic
    /// publication could leave the only copy under `.backup-<UUID>`: put a verified one back.
    private static func restoreLegacyBackup(_ descriptor: GigaAMModelDescriptor, in root: URL,
                                            isComplete: (GigaAMModelDescriptor, URL) -> Bool) -> URL? {
        let target = root.appendingPathComponent(descriptor.id, isDirectory: true)
        guard (try? Self.validateOwned(root, in: root)) != nil, (try? Self.validateOwned(target, in: root)) != nil,
              PichiStagedModelDirectory.restoreLegacyBackup(in: root, prefix: ".backup-", to: target,
                                                            isComplete: { isComplete(descriptor, $0) })
        else { return nil }
        return Self.locate(descriptor, in: root)
    }

    /// Whether a backup holds exactly `descriptor`'s files. False when a file is missing or
    /// its size or digest differs; any other error (a read error, cancellation) is thrown,
    /// because it says nothing about the copy.
    static func backupHolds(_ descriptor: GigaAMModelDescriptor, in folder: URL) throws -> Bool {
        do {
            try descriptor.verify(in: folder)
            return true
        } catch GigaAMError.checksumMismatch, GigaAMError.incompatibleModel, CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return false
        }
    }

    /// Two complete backups, or one corrupt backup of full size, stay where they are, and
    /// hashing them again would read every copy in full on each preparation. Remember, across
    /// launches, the backups a finished restore could not use; any change to them clears it,
    /// and nothing is deleted. A cancelled hash, a copy that could not be read, a single
    /// complete copy that did not move, or a restore that weighed no copy (a refused root,
    /// for example) is not remembered.
    private func restoreLegacyBackupUnlessFailedBefore(_ descriptor: GigaAMModelDescriptor, in root: URL,
                                                       isComplete: (GigaAMModelDescriptor, URL) throws -> Bool) -> URL? {
        let target = root.appendingPathComponent(descriptor.id, isDirectory: true)
        let key = target.standardizedFileURL.path
        var failed = self.preferences.dictionary(forKey: Self.failedBackupRestoreKey) as? [String: String] ?? [:]
        func forget() {
            if failed.removeValue(forKey: key) != nil { self.preferences.set(failed, forKey: Self.failedBackupRestoreKey) }
        }
        let files = descriptor.artifacts.map(\.path)
        guard let state = PichiStagedModelDirectory.legacyBackupState(in: root, prefix: ".backup-", to: target, files: files) else {
            forget()
            return nil
        }
        let memory = "\(Self.failedBackupRestoreRules)\n\(descriptor.fingerprint)\n\(state)"
        if failed[key] == memory { return nil }
        var checkedCount = 0, completeCount = 0, unreadable = false
        let restored = Self.restoreLegacyBackup(descriptor, in: root) { descriptor, folder in
            checkedCount += 1
            guard let complete = try? isComplete(descriptor, folder) else {
                unreadable = true
                return false
            }
            if complete { completeCount += 1 }
            return complete
        }
        guard restored == nil, !Task.isCancelled, !unreadable, checkedCount > 0, completeCount != 1 else {
            forget()
            return restored
        }
        failed[key] = memory
        self.preferences.set(failed, forKey: Self.failedBackupRestoreKey)
        return nil
    }

    private static let failedBackupRestoreKey = "pichiGigaAMFailedBackupRestores"
    /// Stored with each remembered failure. Change it whenever the restore or the backup check
    /// changes what a copy is weighed by: a failure remembered under other rules is weighed again.
    /// The first rules, which also remembered read errors, stored no revision.
    private static let failedBackupRestoreRules = "restore-rules-2"

    /// Own stage folders. Backups of earlier builds are restored or kept, never swept.
    private static let stagePrefixes = [".download-", ".import-"]

    /// Shared publication for downloads and local imports. The verified complete folder
    /// replaces only its catalog ID after cancellation checks, in one atomic rename.
    private static func publish(_ stage: URL, descriptor: GigaAMModelDescriptor, destinationRoot: URL) throws -> URL {
        try Self.validateOwned(destinationRoot, in: destinationRoot)
        let target = destinationRoot.appendingPathComponent(descriptor.id, isDirectory: true)
        try Self.validateOwned(target, in: destinationRoot)
        try PichiStagedModelDirectory.publish(stage, to: target)
        return target
    }

    func importModel(from sourceDirectory: URL) async throws {
        try Task.checkCancellation()
        let destinationRoot = (self.overriddenDirectory ?? Self.defaultDirectory).standardizedFileURL
        // Discovery and destination are captured once; preferences cannot change this attempt.
        guard let descriptor = self.importDescriptors.first(where: { Self.locate($0, in: sourceDirectory) != nil }),
              let source = Self.locate(descriptor, in: sourceDirectory) else {
            throw GigaAMError.missingModels(sourceDirectory)
        }
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            try descriptor.verify(in: source)
            try Self.validateOwned(destinationRoot, in: destinationRoot)
            let manager = FileManager.default
            try manager.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
            try Self.validateOwned(destinationRoot, in: destinationRoot)
            let target = destinationRoot.appendingPathComponent(descriptor.id, isDirectory: true)
            try Self.validateOwned(target, in: destinationRoot)
            if target.standardizedFileURL.path != source.standardizedFileURL.path {
                PichiStagedModelDirectory.removeStale(in: destinationRoot, prefixes: Self.stagePrefixes)
                let stage = try PichiStagedModelDirectory.create(in: destinationRoot, prefix: ".import-")
                defer { try? manager.removeItem(at: stage) }
                for name in descriptor.artifacts.map(\.path) {
                    try Task.checkCancellation()
                    let targetFile = stage.appendingPathComponent(name)
                    try manager.createDirectory(at: targetFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try manager.copyItem(at: source.appendingPathComponent(name), to: targetFile)
                }
                try descriptor.verify(in: stage)
                try Task.checkCancellation()
                _ = try Self.publish(stage, descriptor: descriptor, destinationRoot: destinationRoot)
            } else {
                try Task.checkCancellation()
            }
            // Publication is the commit point. Persist explicit selection with it, even if the
            // caller cancels while joining native cleanup immediately after successful return.
            self.preferences.set(destinationRoot.path, forKey: Self.directoryPreferenceKey)
            self.preferences.set(descriptor.id, forKey: Self.importedModelPreferenceKey)
        }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Return to the registered public source without deleting any imported artifacts.
    func restoreDefaultModelSource() async throws {
        try Task.checkCancellation()
        self.preferences.removeObject(forKey: Self.importedModelPreferenceKey)
        self.preferences.removeObject(forKey: Self.directoryPreferenceKey)
    }

    /// Remove only the selected owned artifact, retaining other downloaded/imported choices.
    /// Explicit external overrides are read-only even when they reference the owned path.
    func removeOwnedModels(selection admittedSelection: Selection? = nil) throws {
        let selection = try admittedSelection ?? self.selectedArtifact()
        let directory = selection.root.standardizedFileURL
        guard self.overriddenDirectory == nil,
              self.environment["PICHI_GIGAAM_MODEL_DIR"]?.isEmpty != false,
              directory.path == Self.defaultDirectory.standardizedFileURL.path else { return }
        try Self.validateOwned(directory, in: directory)
        if selection.descriptor == GigaAMModelCatalog.coreMLModel {
            let previous = Self.previousCoreMLDirectory(in: directory)
            if selection.descriptor.filesExist(in: previous) {
                try Self.validateOwned(previous, in: directory)
                try FileManager.default.removeItem(at: previous)
            }
        }
        guard let installed = Self.locate(selection.descriptor, in: directory) else { return }
        if installed.path != directory.path {
            try Self.validateOwned(installed, in: directory)
            try FileManager.default.removeItem(at: installed)
        } else {
            for name in selection.descriptor.artifacts.map(\.path) {
                let path = directory.appendingPathComponent(name)
                try Self.validateOwned(path, in: directory)
                try FileManager.default.removeItem(at: path)
            }
        }
    }

}

/// Narrow adapter onto the upstream provider contract. All inference runs in the
/// package actor, so dictation, file processing and the local API share one backend.
/// Native inference is the substitution boundary for deterministic provider tests.
/// Recording, dictionary correction and output still use the production provider.
nonisolated protocol PichiGigaAMInferenceRuntime: AnyObject, Sendable {
    var isReady: Bool { get async }
    var executionStatus: GigaAMExecutionStatus? { get async }
    func load(descriptor: GigaAMModelDescriptor, directory: URL, executionProvider: GigaAMExecutionProvider) async throws
    func beginAttempt() async throws
    func transcribe(_ samples: [Float], captureEncoderFeatures: Bool, reusingWindowsFor session: GigaAMWindowReuseSession?) async throws -> GigaAMTranscript
    #if os(macOS)
    func recognizeCompletedWindow(_ samples: [Float], endingAt end: Int, captureEncoderFeatures: Bool,
                                  session: GigaAMWindowReuseSession) async throws -> [GigaAMWordTiming]
    #endif
    func discardWindowReuse(for sessionID: UUID) async
    func unload() async
}

extension GigaAMRuntime: PichiGigaAMInferenceRuntime {}

#if os(iOS)
/// Numbers the times the app was in use on the screen, for readers on any thread. A reader that gets
/// the same number twice knows that the app did not leave the screen in between.
nonisolated final class PichiScreenTime: Sendable {
    static let shared = PichiScreenTime()
    private let state = OSAllocatedUnfairLock(initialState: (count: 0, isOn: false))
    private let actions = OSAllocatedUnfairLock(initialState: [@Sendable () -> Bool]())

    init(center: NotificationCenter = .default,
         isActive: @escaping @MainActor @Sendable () -> Bool = { UIApplication.shared.applicationState == .active }) {
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.state.withLock { $0.isOn = false }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.state.withLock { $0.isOn = false }
            self?.giveBack()
        }
        center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { [weak self] _ in
            self?.giveBack()
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in self?.begin() }
        Task { @MainActor [weak self] in if isActive() { self?.begin() } }
    }

    /// Nil while the app is not in use: in the background, behind Control Center, during a call.
    var current: Int? { self.state.withLock { $0.isOn ? $0.count : nil } }

    /// Runs each time the app goes to the background or iOS runs short of memory, until the action
    /// says that it has nothing left to do.
    func atEnd(_ action: @escaping @Sendable () -> Bool) { self.actions.withLock { $0.append(action) } }

    private func giveBack() { self.actions.withLock { $0 = $0.filter { $0() } } }

    private func begin() {
        self.state.withLock { if !$0.isOn { $0 = ($0.count + 1, true) } }
    }
}
#endif

final class PichiGigaAMProvider: TranscriptionProvider {
    /// Compiled graphs of the public Core ML model are derived from verified weights, not
    /// user data, so they live in the installation's caches and survive relaunches there.
    static var defaultCompiledModelCacheDirectory: URL {
        AppBrand.cachesDirectory.appendingPathComponent("GigaAMCompiledModels", isDirectory: true)
    }

    func makeRuntime() throws -> GigaAMRuntime {
        #if os(iOS)
        let runtime = try GigaAMRuntime(compiledModelCacheDirectory: self.compiledModelCacheDirectory,
                                        screen: { PichiScreenTime.shared.current })
        PichiScreenTime.shared.atEnd { [weak runtime] in
            guard let runtime else { return false }
            Task { await runtime.leaveScreen() }
            return true
        }
        return runtime
        #else
        return try GigaAMRuntime(compiledModelCacheDirectory: self.compiledModelCacheDirectory)
        #endif
    }

    struct FinalizationMetrics {
        let nativeMilliseconds: Int
        let referencePreparationMilliseconds: Int
        let dictionaryMilliseconds: Int
        let totalMilliseconds: Int
        let inferredWindows: Int?
        let reusedWindows: Int?
        let referenceCacheHit: Bool
        let preparedTerms: Int
        let retryableReferenceIssues: Int
        let succeeded: Bool
    }

    private(set) var lastFinalizationMetrics: FinalizationMetrics?
    let name = "GigaAM v3"
    let isAvailable = true
    let supportsWordTimings = true
    let shouldClearCacheAfterCancellation = false
    private(set) var isReady = false

    private let modelStore: PichiGigaAMModelStore
    private let compiledModelCacheDirectory: URL
    private let expectedModelFingerprint: String?
    private(set) var loadedModelFingerprint: String?
    private(set) var executionStatus: TranscriptionExecutionStatus?
    private var runtime: (any PichiGigaAMInferenceRuntime)?
    private var consentObserver: NSObjectProtocol?
    private var previewReuseSession: GigaAMWindowReuseSession? {
        didSet {
            guard oldValue !== self.previewReuseSession else { return }
            if let observer = self.consentObserver { NotificationCenter.default.removeObserver(observer) }
            self.consentObserver = nil
            guard let session = self.previewReuseSession else { return }
            self.consentObserver = NotificationCenter.default.addObserver(
                forName: DictionaryMatcherExperiment.didChangeNotification, object: nil, queue: nil
            ) { [weak session] _ in session?.revokeFeatures() }
            if !self.admittedFeaturesEnabled { session.revokeFeatures() }
        }
    }

    private var admittedFeaturesEnabled: Bool {
        guard self.dictionaryUsesEncoderFeatures, let snapshot = self.dictionarySnapshot, snapshot.enabled else { return false }
        return DictionaryMatcherExperiment.sharedFeaturesEnabled && DictionaryMatcherExperiment.generation == snapshot.generation
    }

    private func captureFeatures(for count: Int) -> Bool {
        if count > GigaAMWindowReuseSession.featureSampleLimit { self.previewReuseSession?.revokeFeatures() }
        return count <= GigaAMWindowReuseSession.featureSampleLimit && self.admittedFeaturesEnabled
            && self.previewReuseSession?.permitsFeatures != false
    }
    var allowsCompletedWindow: @Sendable () -> Bool = { !ProcessInfo.processInfo.isLowPowerModeEnabled }
    private var neuralDecoder: GigaAMAdaptivePreview.Decoder?
    private var adaptivePreview: GigaAMAdaptivePreview?
    private var previewSampleCount = 0
    private(set) var usesFixedPreviewCadence = false
    private var preparationTask: Task<Void, Error>?
    private var previewPreparation: Task<Void, Never>?
    private var lifecycleGeneration = 0
    private var executionAttemptPending = false
    private var preparedDefaultCPUReason: GigaAMExecutionStatus.FallbackReason?
    private let pronunciationStore: PronunciationDictionaryStore
    private var dictionarySnapshot: GigaAMDictionaryAcoustics.Snapshot?
    private var dictionaryReferenceCache: (key: String, words: [GigaAMDictionaryAcoustics.Word])?
    private var encoderReferenceCache: (key: String, preparation: GigaAMEncoderDictionaryStorage.Preparation)?
    private var referenceWarmup: (key: String, task: Task<GigaAMEncoderDictionaryStorage.Preparation?, Never>)?
    private var dictionaryUsesEncoderFeatures = false

    var pronunciationProfileModelKey: String? {
        guard self.isReady, let fingerprint = self.loadedModelFingerprint else { return nil }
        // The lease flag resets between dictations. History requests still
        // need the key of the loaded artifact while the provider is idle.
        return self.modelStore.encoderDictionarySupported(fingerprint: fingerprint)
            ? GigaAMEncoderDictionaryStorage.modelKey(fingerprint: fingerprint)
            : GigaAMDictionaryAcoustics.modelKey(fingerprint: fingerprint)
    }

    // MARK: - Admitted transcription configuration

    private var admittedSource: (leaseID: UUID, selection: PichiGigaAMModelStore.Selection?)?
    private var admittedEncoderReferenceKey: String?

    func beginAdmittedTranscription(leaseID: UUID) throws {
        if let admitted = self.admittedSource {
            guard admitted.leaseID == leaseID else { throw CancellationError() }
            return
        }
        let selection = self.expectedModelFingerprint == nil ? try self.modelStore.selectedArtifact() : nil
        let fingerprint = self.expectedModelFingerprint ?? selection?.descriptor.fingerprint ?? self.loadedModelFingerprint
        #if os(macOS)
        let dictionaryEnabled = DictionaryMatcherExperiment.sharedFeaturesEnabled
        let automaticLearning = dictionaryEnabled && SettingsStore.shared.automaticDictionaryLearningEnabled
        #else
        let dictionaryEnabled = false
        let automaticLearning = false
        #endif
        let entries = dictionaryEnabled ? SettingsStore.shared.customDictionaryEntries : []
        self.dictionaryUsesEncoderFeatures = fingerprint.map { self.modelStore.encoderDictionarySupported(fingerprint: $0) } ?? false
        let modelKey = fingerprint.map {
            self.dictionaryUsesEncoderFeatures ? GigaAMEncoderDictionaryStorage.modelKey(fingerprint: $0)
                : GigaAMDictionaryAcoustics.modelKey(fingerprint: $0)
        } ?? ""
        let entryIDs = Set(entries.map(\.id))
        let useEncoderReferences = self.dictionaryUsesEncoderFeatures
        let legacyKey = GigaAMEncoderDictionaryStorage.legacyReferenceKey(for: modelKey)
        let pronunciation = dictionaryEnabled && !entryIDs.isEmpty
            ? try self.pronunciationStore.admitCaptureRead(leaseID: leaseID, modelKey: modelKey, entryIDs: entryIDs,
                fallbackModelKey: legacyKey, maximumReferencesPerProfile: useEncoderReferences ? 10 : 3,
                referenceSelection: { profile in
                    useEncoderReferences ? GigaAMEncoderDictionaryStorage.retainedCaptures(profile.enrollments)
                        : GigaAMDictionaryAcoustics.activeCaptures(profile.enrollments)
                }, transfer: GigaAMEncoderDictionaryStorage.transferSelection(modelKey: modelKey, entries: entries, automaticLearning: automaticLearning)) : nil
        let negatives: DictionaryNegativeExampleStore.CaptureRead?
        do {
            let donors = pronunciation?.transferProfiles ?? []
            let legacyEntryIDs = Set(((pronunciation?.profiles ?? []) + donors).filter { $0.modelKey == legacyKey }.map(\.dictionaryEntryID))
            negatives = dictionaryEnabled && DictionaryMatcherExperiment.compareNegatives && !entryIDs.isEmpty
                ? try DictionaryNegativeExampleStore.shared.admitCaptureRead(
                    leaseID: leaseID,
                    modelKey: modelKey,
                    entryIDs: entryIDs,
                    fallbackModelKey: legacyKey,
                    fallbackEntryIDs: legacyEntryIDs,
                    transferEntryIDs: Set(donors.map(\.dictionaryEntryID))
                ) : nil
        } catch {
            pronunciation?.close(leaseID: leaseID)
            throw error
        }
        self.dictionarySnapshot = .init(modelKey: modelKey, generation: DictionaryMatcherExperiment.generation,
            enabled: dictionaryEnabled, entries: entries, pronunciation: pronunciation, negatives: negatives)
        self.admittedSource = (leaseID, selection)
        self.previewReuseSession = nil
        self.admitNeuralPreview()
        self.executionAttemptPending = true
        self.warmReferences()
    }

    func endAdmittedTranscription(leaseID: UUID) async {
        guard self.admittedSource?.leaseID == leaseID else { return }
        let adaptive = self.adaptivePreview
        self.adaptivePreview = nil
        self.previewSampleCount = 0
        self.usesFixedPreviewCadence = false
        let reuseSession = self.previewReuseSession
        let runtime = self.runtime
        let warmup = self.cancelReferenceWarmup()
        reuseSession?.invalidate()
        self.previewReuseSession = nil
        self.dictionarySnapshot?.pronunciation?.close(leaseID: leaseID)
        self.dictionarySnapshot?.negatives?.close(leaseID: leaseID)
        self.dictionarySnapshot = nil
        self.admittedEncoderReferenceKey = nil
        self.dictionaryUsesEncoderFeatures = false
        self.admittedSource = nil
        self.executionAttemptPending = false
        await adaptive?.close()
        _ = await warmup?.value
        if let reuseSession { await runtime?.discardWindowReuse(for: reuseSession.id) }
    }

    private func admitNeuralPreview() {
        guard let decoder = self.neuralDecoder, self.admittedSource?.selection?.descriptor == GigaAMModelCatalog.coreMLModel,
              self.loadedModelFingerprint == GigaAMModelCatalog.coreMLModel.fingerprint else { return }
        var completed: GigaAMAdaptivePreview.CompletedWindow?
        #if os(macOS)
        if let lease = self.admittedSource?.leaseID, let runtime = self.runtime {
            let session = GigaAMWindowReuseSession(id: lease)
            self.previewReuseSession = session
            let generation = self.dictionarySnapshot?.generation
            completed = { samples, end in
                guard session.isOpen else { throw CancellationError() }
                let capture = session.permitsFeatures && DictionaryMatcherExperiment.sharedFeaturesEnabled
                    && generation == DictionaryMatcherExperiment.generation
                return try await runtime.recognizeCompletedWindow(samples, endingAt: end,
                    captureEncoderFeatures: capture, session: session)
            }
        }
        #endif
        let session = self.previewReuseSession
        self.adaptivePreview = GigaAMAdaptivePreview(completedWindow: completed,
            allowsCompletedWindow: self.allowsCompletedWindow) { samples, long in
                guard session?.isOpen != false else { throw CancellationError() }
                let words = try await decoder(samples, long)
                guard session?.isOpen != false else { throw CancellationError() }
                return words
            }
        self.previewSampleCount = 0
        self.usesFixedPreviewCadence = true
    }

    // MARK: - Provider lifecycle

    init(modelStore: PichiGigaAMModelStore = .shared, expectedModelFingerprint: String? = nil,
         pronunciationStore: PronunciationDictionaryStore = .shared,
         compiledModelCacheDirectory: URL? = nil) {
        self.modelStore = modelStore
        self.compiledModelCacheDirectory = compiledModelCacheDirectory ?? Self.defaultCompiledModelCacheDirectory
        self.expectedModelFingerprint = expectedModelFingerprint
        self.pronunciationStore = pronunciationStore
    }

    #if DEBUG
    var hasAdaptiveDecoderForTesting: Bool { self.neuralDecoder != nil }

    func setNeuralDecoderForTesting(_ decoder: GigaAMAdaptivePreview.Decoder?) {
        precondition(self.admittedSource == nil)
        self.neuralDecoder = decoder
    }

    var beforeReferencePreparationForTesting: (@MainActor () async -> Void)?
    var dictionaryDiagnosticsForTesting: (([GigaAMEncoderDictionary.Diagnostic], [Float]) -> Void)?

    func resetPronunciationReferenceCacheForTesting() {
        self.dictionaryReferenceCache = nil
        self.encoderReferenceCache = nil
    }

    func usePreparedRuntimeForTesting(_ runtime: any PichiGigaAMInferenceRuntime, fingerprint: String) {
        precondition(self.runtime == nil)
        self.runtime = runtime
        self.acceptLoadedModel(fingerprint: fingerprint)
    }
    #endif

    /// The model can become ready while a dictation is already being recorded.
    private func acceptLoadedModel(fingerprint: String) {
        self.loadedModelFingerprint = fingerprint
        self.isReady = true
        self.admitNeuralPreview()
        self.warmReferences()
    }

    func prepare(progressHandler: ((ModelPreparationProgress) -> Void)? = nil) async throws {
        try Task.checkCancellation()
        if let task = self.preparationTask {
            let generation = self.lifecycleGeneration
            try await task.value
            try Task.checkCancellation()
            guard self.lifecycleGeneration == generation, self.isReady, self.runtime != nil else {
                throw CancellationError()
            }
            return
        }
        if self.isReady { return }
        let admittedSelection = try self.admittedSource?.selection
            ?? (self.expectedModelFingerprint == nil ? self.modelStore.selectedArtifact() : nil)
        self.preparedDefaultCPUReason = admittedSelection?.fallbackReason
        let runtime = try self.makeRuntime()
        self.lifecycleGeneration += 1
        let generation = self.lifecycleGeneration
        self.runtime = runtime
        let task = Task {
            let model = if let expected = self.expectedModelFingerprint {
                try self.modelStore.installedModel(matchingFingerprint: expected)
            } else {
                try await self.modelStore.ensureInstalled(selection: admittedSelection, progressHandler: progressHandler)
            }
            let fingerprint = model.descriptor.fingerprint
            if self.expectedModelFingerprint != nil, self.preparedDefaultCPUReason == nil {
                self.preparedDefaultCPUReason = self.modelStore.automaticCPUReason(forFingerprint: fingerprint, directory: model.directory)
            }
            if let expected = self.expectedModelFingerprint, expected != fingerprint {
                throw NSError(domain: "PichiGigaAMProvider", code: 1, userInfo: [NSLocalizedDescriptionKey: "The installed GigaAM export has changed since this meeting was scheduled. Restore that export or start a new processing run."])
            }
            try Task.checkCancellation()
            progressHandler?(.loading)
            try await runtime.load(descriptor: model.descriptor, directory: model.directory, executionProvider: .automatic)
            try Task.checkCancellation()
            guard self.lifecycleGeneration == generation, self.runtime === runtime else {
                throw CancellationError()
            }
            if self.expectedModelFingerprint == nil, model.descriptor == GigaAMModelCatalog.coreMLModel,
               await runtime.supportsAdaptivePreview {
                try Task.checkCancellation()
                guard self.lifecycleGeneration == generation, self.runtime === runtime else { throw CancellationError() }
                self.startPreviewPreparation { _ = try? await runtime.prepareAdaptivePreview() }
                self.neuralDecoder = { try await runtime.recognizePreview($0, longContext: $1) }
                DebugLogger.shared.info("GigaAM integrated Core ML preview configured", source: "GigaAM")
            }
            self.acceptLoadedModel(fingerprint: fingerprint)
            await self.refreshExecutionStatus(from: runtime)
            guard self.lifecycleGeneration == generation, self.runtime === runtime else { throw CancellationError() }
        }
        self.preparationTask = task
        defer {
            if self.lifecycleGeneration == generation { self.preparationTask = nil }
        }
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
            guard self.lifecycleGeneration == generation, self.isReady, self.runtime === runtime else {
                throw CancellationError()
            }
        } catch {
            if self.lifecycleGeneration == generation {
                await self.cancelPreviewPreparation()?.value
            }
            await runtime.unload()
            if self.lifecycleGeneration == generation {
                self.runtime = nil
                self.loadedModelFingerprint = nil
                self.isReady = false
                self.executionStatus = nil
            }
            throw error
        }
    }

    // Canonical load has already passed a prediction. The optional short
    // graph can now warm independently and is joined before model release.
    func startPreviewPreparation(_ prepare: @escaping @Sendable () async -> Void) {
        guard self.previewPreparation == nil else { return }
        self.previewPreparation = Task(priority: .utility) { await prepare() }
    }

    private func cancelPreviewPreparation() -> Task<Void, Never>? {
        let task = self.previewPreparation
        self.previewPreparation = nil
        task?.cancel()
        return task
    }

    private func beginExecutionIfNeeded(_ runtime: any PichiGigaAMInferenceRuntime) async throws {
        guard self.executionAttemptPending || self.admittedSource == nil else { return }
        let lease = self.admittedSource?.leaseID
        let generation = self.lifecycleGeneration
        self.executionAttemptPending = false
        try await runtime.beginAttempt()
        try Task.checkCancellation()
        guard self.lifecycleGeneration == generation, self.admittedSource?.leaseID == lease,
              self.runtime === runtime, self.isReady else { throw CancellationError() }
    }

    func transcribeDetailed(_ samples: [Float], captureEncoderFeatures: Bool = false,
                            reusingWindowsFor session: GigaAMWindowReuseSession? = nil) async throws -> GigaAMTranscript {
        try Task.checkCancellation()
        guard self.isReady, let runtime = self.runtime else { throw GigaAMError.notPrepared }
        let generation = self.lifecycleGeneration
        let fingerprint = self.loadedModelFingerprint
        func validateSession() throws {
            guard let session else { return }
            guard session.isOpen, self.previewReuseSession === session,
                  self.admittedSource?.leaseID == session.id else { throw CancellationError() }
        }
        do {
            try await self.beginExecutionIfNeeded(runtime)
            try validateSession()
            let result = try await runtime.transcribe(samples, captureEncoderFeatures: captureEncoderFeatures,
                                                     reusingWindowsFor: session)
            try Task.checkCancellation()
            try validateSession()
            guard self.lifecycleGeneration == generation, self.runtime === runtime,
                  self.loadedModelFingerprint == fingerprint, self.isReady else { throw CancellationError() }
            await self.refreshExecutionStatus(from: runtime)
            guard self.lifecycleGeneration == generation, self.runtime === runtime,
                  self.loadedModelFingerprint == fingerprint, self.isReady else { throw CancellationError() }
            try validateSession()
            return result
        } catch {
            await self.refreshExecutionStatus(from: runtime)
            throw error
        }
    }

    private func refreshExecutionStatus(from runtime: any PichiGigaAMInferenceRuntime) async {
        let value = await runtime.executionStatus
        let ready = await runtime.isReady
        guard self.runtime === runtime else { return }
        guard ready, let value else {
            self.isReady = false
            self.loadedModelFingerprint = nil
            self.executionStatus = nil
            return
        }
        let backend: TranscriptionExecutionStatus.Backend
        switch value.backend {
        case .cpu: backend = .cpu
        case .gpu: backend = .gpu
        case .neuralEngine: backend = .neuralEngine
        }
        let reason: String?
        let reportedReason = backend == .cpu ? (self.preparedDefaultCPUReason ?? value.fallbackReason) : value.fallbackReason
        switch reportedReason {
        case .compatibleExportMissing: reason = "CPU fallback: a compatible GPU export is not installed."
        case .invalidExport: reason = "CPU fallback: the GPU export failed validation."
        case .gpuUnavailable: reason = "CPU is in use because hardware acceleration is unavailable."
        case .acceleratorLoadFailed: reason = "CPU is in use because the accelerator could not load the model."
        case .acceleratorInferenceFailed: reason = "CPU is in use because accelerated recognition failed."
        case .explicitCPU: reason = "CPU was explicitly selected for diagnostics."
        case .unsupportedInputShape: reason = "CPU fallback: the GPU export does not support this input shape."
        case .incompatibleExport: reason = "CPU fallback: this imported export does not support GPU execution."
        case .memoryBudget: reason = "CPU fallback: Not enough available memory to prepare GPU execution."
        case .backgroundExecution: reason = "CPU is used to keep recording available in the background."
        case nil: reason = nil
        }
        let next = TranscriptionExecutionStatus(backend: backend, fallbackReason: reason)
        if self.executionStatus != next {
            DebugLogger.shared.log("GigaAM execution backend=\(value.backend.rawValue) fallback=\(value.fallbackReason?.rawValue ?? "none")", source: "GigaAM")
        }
        self.executionStatus = next
    }

    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        let result = try await self.transcribeDetailed(samples)
        return ASRTranscriptionResult(text: result.text, confidence: result.confidence,
                                      endOfUtteranceProbability: result.endOfUtteranceProbability,
                                      wordTimings: Self.wordTimings(result.words))
    }

    func transcribeStreaming(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        if let preview = self.adaptivePreview {
            do {
                return try await self.neuralResult(preview, samples: samples, total: samples.count, delta: false)
            } catch is CancellationError { throw CancellationError() }
            catch { try await self.disableNeuralPreview(preview) }
        }
        // Meeting captions have no admitted dictation lease and remain stateless.
        // Retain native feature evidence during preview so final correction does
        // not need to run recognition again just to acquire it.
        let session: GigaAMWindowReuseSession?
        if let leaseID = self.admittedSource?.leaseID {
            session = self.previewReuseSession ?? GigaAMWindowReuseSession(id: leaseID)
        } else { session = nil }
        self.previewReuseSession = session
        let captureFeatures = session != nil && self.captureFeatures(for: samples.count)
        let result = try await self.transcribeDetailed(samples, captureEncoderFeatures: captureFeatures,
                                                       reusingWindowsFor: session)
        return ASRTranscriptionResult(text: result.text, confidence: result.confidence,
                                      endOfUtteranceProbability: result.endOfUtteranceProbability)
    }

    func incrementalPreviewDeltaStart(totalSampleCount: Int) -> Int? {
        guard self.adaptivePreview != nil, self.previewSampleCount > 0,
              totalSampleCount > self.previewSampleCount else { return nil }
        return self.previewSampleCount
    }

    func transcribeStreamingDelta(_ samples: [Float], totalSampleCount: Int) async throws -> ASRTranscriptionResult {
        guard let preview = self.adaptivePreview else { throw GigaAMError.notPrepared }
        do {
            return try await self.neuralResult(preview, samples: samples, total: totalSampleCount, delta: true)
        } catch is CancellationError { throw CancellationError() }
        catch let request as IncrementalPreviewRequest { throw request }
        catch {
            try await self.disableNeuralPreview(preview)
            // ASRService replays the full buffer on the canonical provider after a failed delta.
            throw error
        }
    }

    private func neuralResult(_ preview: GigaAMAdaptivePreview, samples: [Float], total: Int,
                              delta: Bool) async throws -> ASRTranscriptionResult {
        guard let lease = self.admittedSource?.leaseID, let runtime = self.runtime else { throw CancellationError() }
        try await self.beginExecutionIfNeeded(runtime)
        if total > GigaAMWindowReuseSession.featureSampleLimit { self.previewReuseSession?.revokeFeatures() }
        let result = if delta {
            try await preview.preview(appendingSamples: samples, totalSampleCount: total)
        } else {
            try await preview.preview(growingSamples: samples)
        }
        try Task.checkCancellation()
        guard self.admittedSource?.leaseID == lease, self.adaptivePreview === preview else { throw CancellationError() }
        if self.previewSampleCount == 0 {
            DebugLogger.shared.info("GigaAM dictation preview using adaptive Core ML", source: "GigaAM")
        }
        let words: [GigaAMWordTiming]
        if result.needsCanonicalCheckpoint {
            if delta { throw IncrementalPreviewRequest.needsFullAudio }
            let session = self.previewReuseSession ?? GigaAMWindowReuseSession(id: lease)
            self.previewReuseSession = session
            let canonical = try await self.transcribeDetailed(samples,
                captureEncoderFeatures: self.captureFeatures(for: total),
                reusingWindowsFor: session)
            try await preview.acceptCanonicalCheckpoint(canonical.words, sampleCount: total)
            guard self.admittedSource?.leaseID == lease, self.adaptivePreview === preview else { throw CancellationError() }
            words = canonical.words
        } else {
            words = result.words
        }
        self.previewSampleCount = total
        let confidence = words.isEmpty ? 0 : words.reduce(Float(0)) { $0 + $1.confidence } / Float(words.count)
        return ASRTranscriptionResult(text: words.map(\.text).joined(separator: " "), confidence: confidence)
    }

    private func disableNeuralPreview(_ preview: GigaAMAdaptivePreview) async throws {
        guard self.adaptivePreview === preview, let lease = self.admittedSource?.leaseID else { throw CancellationError() }
        self.adaptivePreview = nil
        self.previewSampleCount = 0
        self.usesFixedPreviewCadence = false
        await preview.close()
        try Task.checkCancellation()
        guard self.admittedSource?.leaseID == lease else { throw CancellationError() }
        DebugLogger.shared.info("GigaAM dictation preview recovered on canonical engine", source: "GigaAM")
    }

    func transcribeFinal(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        guard self.isReady else { throw GigaAMError.notPrepared }
        guard self.admittedSource == nil else { return try await self.transcribeAdmittedFinal(samples) }
        // Direct callers get the same frozen read scope as executor-admitted dictation.
        let lease = UUID()
        try self.beginAdmittedTranscription(leaseID: lease)
        do {
            let result = try await self.transcribeAdmittedFinal(samples)
            await self.endAdmittedTranscription(leaseID: lease)
            return result
        } catch {
            await self.endAdmittedTranscription(leaseID: lease)
            throw error
        }
    }

    private func transcribeAdmittedFinal(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        let startedAt = ProcessInfo.processInfo.systemUptime
        func elapsed(_ since: TimeInterval) -> Int {
            Int(((ProcessInfo.processInfo.systemUptime - since) * 1_000).rounded())
        }
        var nativeMilliseconds = 0, preparationMilliseconds = 0, dictionaryMilliseconds = 0
        var nativeWork: GigaAMTranscriptionWork?
        var referenceCacheHit = false, succeeded = false
        var preparedTerms = 0, retryableReferenceIssues = 0
        defer {
            let metrics = FinalizationMetrics(nativeMilliseconds: nativeMilliseconds,
                referencePreparationMilliseconds: preparationMilliseconds, dictionaryMilliseconds: dictionaryMilliseconds,
                totalMilliseconds: elapsed(startedAt), inferredWindows: nativeWork?.inferredWindows,
                reusedWindows: nativeWork?.reusedWindows, referenceCacheHit: referenceCacheHit,
                preparedTerms: preparedTerms, retryableReferenceIssues: retryableReferenceIssues, succeeded: succeeded)
            self.lastFinalizationMetrics = metrics
            DebugLogger.shared.info(
                "GIGAAM_FINAL totalMs=\(metrics.totalMilliseconds) nativeMs=\(nativeMilliseconds) " +
                    "referenceMs=\(preparationMilliseconds) dictionaryMs=\(dictionaryMilliseconds) " +
                    "inferredWindows=\(nativeWork?.inferredWindows ?? -1) reusedWindows=\(nativeWork?.reusedWindows ?? -1) " +
                    "referenceCacheHit=\(referenceCacheHit) terms=\(preparedTerms) retryableReferences=\(retryableReferenceIssues) " +
                    "success=\(succeeded)", source: "GigaAM"
            )
        }
        let generation = self.lifecycleGeneration
        guard let fingerprint = self.loadedModelFingerprint else { throw CancellationError() }
        guard let leaseID = self.admittedSource?.leaseID else { throw CancellationError() }
        let admission = Admission(leaseID: leaseID, generation: generation, fingerprint: fingerprint)
        func validateAdmission(_ snapshot: GigaAMDictionaryAcoustics.Snapshot? = nil) throws {
            try self.validate(admission, snapshot)
        }
        let usesEncoder = self.dictionaryUsesEncoderFeatures
        let reuseSession = self.previewReuseSession?.id == self.admittedSource?.leaseID
            ? self.previewReuseSession : nil
        let nativeStartedAt = ProcessInfo.processInfo.systemUptime
        let result = try await self.transcribeDetailed(samples,
            captureEncoderFeatures: self.captureFeatures(for: samples.count),
            reusingWindowsFor: reuseSession)
        nativeMilliseconds = elapsed(nativeStartedAt)
        nativeWork = result.inferenceWork
        try validateAdmission()
        let key = usesEncoder ? GigaAMEncoderDictionaryStorage.modelKey(fingerprint: fingerprint)
            : GigaAMDictionaryAcoustics.modelKey(fingerprint: fingerprint)
        var alignment = DictionaryLearningAlignment(modelKey: key,
            words: Self.wordTimings(result.words), originalText: result.text)
        var text = result.text
        if self.admittedFeaturesEnabled, let snapshot = self.dictionarySnapshot, snapshot.modelKey == key {
            let preparationStartedAt = ProcessInfo.processInfo.systemUptime
            // Warmup and finalization share this immutable lease, even on a cache hit.
            let cacheKey = self.admittedEncoderReferenceKey ?? Self.encoderReferenceKey(snapshot)
            let preparation: GigaAMEncoderDictionaryStorage.Preparation
            var warmed: GigaAMEncoderDictionaryStorage.Preparation?
            if let warmup = self.referenceWarmup, warmup.key == cacheKey {
                warmed = await withTaskCancellationHandler { await warmup.task.value } onCancel: { warmup.task.cancel() }
                try Task.checkCancellation()
                try validateAdmission(snapshot)
                self.referenceWarmup = nil
            }
            if let cached = self.encoderReferenceCache, cached.key == cacheKey {
                preparation = cached.preparation
                referenceCacheHit = warmed == nil
            } else if let warmed {
                preparation = warmed
            } else {
                preparation = try await self.prepareEncoderReferences(snapshot, key: cacheKey, admission: admission)
            }
            preparationMilliseconds = elapsed(preparationStartedAt)
            preparedTerms = preparation.words.count
            retryableReferenceIssues = preparation.diagnostics.filter { $0.reason == .invalidReferences }.count
            let dictionaryStartedAt = ProcessInfo.processInfo.systemUptime
            let corrected = try await GigaAMEncoderDictionary.correct(transcript: result,
                windows: result.encoderWindows, modelKey: key, words: preparation.words, entries: snapshot.entries)
            dictionaryMilliseconds = elapsed(dictionaryStartedAt)
            try Task.checkCancellation()
            try validateAdmission(snapshot)
            #if DEBUG
            self.dictionaryDiagnosticsForTesting?(corrected.diagnostics, result.words.map(\.confidence))
            #endif
            if DictionaryMatcherExperiment.sharedFeaturesEnabled, DictionaryMatcherExperiment.generation == snapshot.generation {
                text = corrected.text
                alignment.acousticOutput = text
                alignment.acousticEvidence = Self.encoderEvidence(
                    corrected.accepted,
                    windows: result.encoderWindows,
                    modelKey: key,
                    feedbackProfileKeys: preparation.feedbackProfileKeys
                )
            }
        } else if !usesEncoder, let snapshot = self.dictionarySnapshot, snapshot.enabled, snapshot.modelKey == key {
            let preparationStartedAt = ProcessInfo.processInfo.systemUptime
            let cacheKey = GigaAMDictionaryAcoustics.referenceCacheKey(snapshot)
            let references: [GigaAMDictionaryAcoustics.Word]
            if let cached = self.dictionaryReferenceCache, cached.key == cacheKey {
                references = cached.words
                referenceCacheHit = true
            } else {
                #if DEBUG
                if let beforeReferencePreparationForTesting { await beforeReferencePreparationForTesting() }
                #endif
                references = try await GigaAMDictionaryAcoustics.preparedWords(snapshot)
                try Task.checkCancellation()
                try validateAdmission(snapshot)
                self.dictionaryReferenceCache = (cacheKey, references)
            }
            preparationMilliseconds = elapsed(preparationStartedAt)
            preparedTerms = references.count
            let dictionaryStartedAt = ProcessInfo.processInfo.systemUptime
            let corrected = try await GigaAMDictionaryAcoustics.correct(transcript: result, samples: samples,
                snapshot: snapshot, words: references)
            dictionaryMilliseconds = elapsed(dictionaryStartedAt)
            try Task.checkCancellation()
            try validateAdmission(snapshot)
            if DictionaryMatcherExperiment.sharedFeaturesEnabled,
               DictionaryMatcherExperiment.generation == snapshot.generation {
                text = corrected.text
                alignment.acousticOutput = text
                alignment.acousticEvidence = corrected.evidence
            }
        }
        // The native call and reference preparation both suspend. Authorize
        // the final handoff only after all of them have returned.
        if self.captureFeatures(for: samples.count) { alignment.featureFrames = Self.learningFrames(result.encoderWindows) }
        succeeded = true
        return ASRTranscriptionResult(text: text, confidence: result.confidence,
            endOfUtteranceProbability: result.endOfUtteranceProbability, dictionaryLearningAlignment: alignment,
            wordTimings: alignment.words)
    }

    // MARK: - Dictionary references

    /// Everything a dictation was admitted with. Work that outlives any of it must not publish.
    nonisolated private struct Admission: Sendable {
        let leaseID: UUID, generation: Int, fingerprint: String
    }

    /// The references of the admitted dictation are prepared while the person speaks, so its text does not
    /// wait for them. Pronunciations recorded with the older model are recomputed after every launch, which
    /// used to add over three seconds to the first wait.
    private func warmReferences() {
        guard self.isReady, self.dictionaryUsesEncoderFeatures, let fingerprint = self.loadedModelFingerprint,
              let leaseID = self.admittedSource?.leaseID, let snapshot = self.dictionarySnapshot, snapshot.enabled,
              snapshot.modelKey == GigaAMEncoderDictionaryStorage.modelKey(fingerprint: fingerprint),
              let read = snapshot.pronunciation, !read.profiles.isEmpty || !read.transferProfiles.isEmpty else { return }
        let key = Self.encoderReferenceKey(snapshot)
        self.admittedEncoderReferenceKey = key
        guard self.encoderReferenceCache?.key != key else { return }
        let admission = Admission(leaseID: leaseID, generation: self.lifecycleGeneration, fingerprint: fingerprint)
        self.referenceWarmup = (key, Task(priority: .utility) { [weak self] in
            // The final transcription repeats a preparation that failed and reports its error.
            try? await self?.prepareEncoderReferences(snapshot, key: key, admission: admission)
        })
    }

    private func cancelReferenceWarmup() -> Task<GigaAMEncoderDictionaryStorage.Preparation?, Never>? {
        defer { self.referenceWarmup = nil }
        self.referenceWarmup?.task.cancel()
        return self.referenceWarmup?.task
    }

    private func validate(_ admission: Admission, _ snapshot: GigaAMDictionaryAcoustics.Snapshot? = nil) throws {
        guard self.admittedSource?.leaseID == admission.leaseID, self.lifecycleGeneration == admission.generation,
              self.loadedModelFingerprint == admission.fingerprint, self.isReady,
              snapshot?.pronunciation?.isOpen != false, snapshot?.negatives?.isOpen != false else {
            throw CancellationError()
        }
        if let profile = snapshot?.pronunciation?.profile {
            guard PrivateProfileStorage.isReadable(profile) else { throw CancellationError() }
        }
        if let profile = snapshot?.negatives?.profile {
            guard PrivateProfileStorage.isReadable(profile) else { throw CancellationError() }
        }
    }

    private static func encoderReferenceKey(_ snapshot: GigaAMDictionaryAcoustics.Snapshot) -> String {
        GigaAMDictionaryAcoustics.referenceCacheKey(snapshot, stableNegativeEvidence: true) +
            GigaAMEncoderDictionaryStorage.admittedReferenceKey(snapshot.pronunciation)
    }

    private func prepareEncoderReferences(_ snapshot: GigaAMDictionaryAcoustics.Snapshot, key: String,
                                          admission: Admission) async throws -> GigaAMEncoderDictionaryStorage.Preparation {
        #if DEBUG
        if let beforeReferencePreparationForTesting { await beforeReferencePreparationForTesting() }
        #endif
        guard let runtime = self.runtime else { throw CancellationError() }
        let preparation = try await GigaAMEncoderDictionaryStorage.preparedWords(snapshot) { @MainActor samples in
            try self.validate(admission, snapshot)
            guard self.runtime === runtime else { throw CancellationError() }
            let transcript = try await runtime.transcribe(samples, captureEncoderFeatures: true, reusingWindowsFor: nil)
            try self.validate(admission, snapshot)
            return Self.learningFrames(transcript.encoderWindows)
        }
        try Task.checkCancellation()
        try self.validate(admission, snapshot)
        self.encoderReferenceCache = GigaAMEncoderDictionaryStorage.canCache(preparation)
            ? (key, preparation) : nil
        return preparation
    }

    nonisolated private static func learningFrames(_ windows: [GigaAMEncoderWindow]) -> [DictionaryLearningFeatureFrames] {
        windows.map { window in
            DictionaryLearningFeatureFrames(extractorVersion: GigaAMEncoderFeatures.extractorVersion,
                frames: .init(offset: window.offset, frameDuration: GigaAMEncoderFeatures.frameDuration,
                              hiddenSize: GigaAMEncoderFeatures.dimension, values: window.features.values))
        }
    }

    nonisolated private static func encoderEvidence(
        _ accepted: [GigaAMEncoderDictionary.AcceptedSpan], windows: [GigaAMEncoderWindow],
        modelKey: String, feedbackProfileKeys: [UUID: String]
    ) -> [DictionaryAcousticEvidence] {
        accepted.compactMap { span in
            guard let window = windows.first(where: { Int(($0.offset / 0.04).rounded()) == span.frameOffset }),
                  let feedbackKey = feedbackProfileKeys[span.entryID], span.frameRange.lowerBound >= 0, span.frameRange.upperBound <= window.features.frameCount else { return nil }
            let lower = span.frameRange.lowerBound * 768, upper = span.frameRange.upperBound * 768
            let frames = DictionaryMatchFrames(hiddenSize: 768, values: Array(window.features.values[lower..<upper]))
            guard frames.isValid else { return nil }
            return DictionaryAcousticEvidence(
                id: UUID(),
                entryID: span.entryID,
                label: span.label,
                profileKey: feedbackKey,
                modelKey: modelKey,
                sourceWordRange: span.wordRange.lowerBound..<(span.wordRange.upperBound + 1),
                frames: frames,
                matchFrameRange: span.absoluteFrameRange
            )
        }
    }

    func transcribeDictionaryTraining(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        try await self.transcribeDictionaryTraining(samples, capturePronunciation: true)
    }

    func transcribeDictionaryTraining(_ samples: [Float], capturePronunciation: Bool) async throws -> ASRTranscriptionResult {
        let generation = self.lifecycleGeneration
        let fingerprint = self.loadedModelFingerprint
        let usesEncoder = fingerprint.map { self.modelStore.encoderDictionarySupported(fingerprint: $0) } ?? false
        let result = try await self.transcribeDetailed(samples,
            captureEncoderFeatures: capturePronunciation && usesEncoder && DictionaryMatcherExperiment.sharedFeaturesEnabled)
        guard self.lifecycleGeneration == generation, self.loadedModelFingerprint == fingerprint, self.isReady else { throw CancellationError() }
        let words = Self.wordTimings(result.words)
        var capture: PronunciationEnrollmentCapture?
        if capturePronunciation, DictionaryMatcherExperiment.sharedFeaturesEnabled,
           let fingerprint = self.loadedModelFingerprint {
            if usesEncoder {
                capture = try await GigaAMEncoderDictionaryStorage.enrollment(samples: samples,
                    modelKey: GigaAMEncoderDictionaryStorage.modelKey(fingerprint: fingerprint),
                    featureFrames: Self.learningFrames(result.encoderWindows), words: words)
            } else {
                capture = try await GigaAMDictionaryAcoustics.enrollment(samples: samples,
                    modelKey: GigaAMDictionaryAcoustics.modelKey(fingerprint: fingerprint), words: words)
            }
            capture?.observedText = result.text
        }
        DebugLogger.shared.info(
            "GigaAM voice enrollment requested=\(capturePronunciation) encoder=\(usesEncoder) " +
                "windows=\(result.encoderWindows.count) samples=\(samples.count) captured=\(capture != nil)",
            source: "PronunciationMatching"
        )
        try Task.checkCancellation()
        guard self.lifecycleGeneration == generation, self.isReady else { throw CancellationError() }
        return ASRTranscriptionResult(text: result.text, confidence: result.confidence,
            endOfUtteranceProbability: result.endOfUtteranceProbability, pronunciationEnrollment: capture)
    }

    func originalAudioEnrollment(_ evidence: DictionaryLearningAudioEvidence) async throws -> PronunciationEnrollmentCapture? {
        // This representation needs no model load. Still bind it to the exact artifact
        // that supplied the original word spans, never a later settings selection.
        let fingerprint = self.loadedModelFingerprint ?? self.expectedModelFingerprint
            ?? (try? self.modelStore.selectedArtifact().descriptor.fingerprint)
        guard let fingerprint else { return nil }
        let generation = self.lifecycleGeneration
        var capture: PronunciationEnrollmentCapture?
        if evidence.modelKey == GigaAMEncoderDictionaryStorage.modelKey(fingerprint: fingerprint) {
            capture = try await GigaAMEncoderDictionaryStorage.enrollment(samples: evidence.samples,
                modelKey: evidence.modelKey, featureFrames: evidence.featureFrames, words: [], focalRange: evidence.focalSampleRange)
            guard capture != nil else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
        } else if evidence.modelKey == GigaAMDictionaryAcoustics.modelKey(fingerprint: fingerprint) {
            capture = try await GigaAMDictionaryAcoustics.enrollment(samples: evidence.samples,
                modelKey: evidence.modelKey, words: [], focalRange: evidence.focalSampleRange)
        } else { return nil }
        try Task.checkCancellation()
        guard self.lifecycleGeneration == generation else { throw CancellationError() }
        capture?.observedText = evidence.observedText
        capture?.sourceRecordingID = evidence.recordingID
        capture?.sourceFocalRange = evidence.sourceFocalRange
        return capture
    }

    func validateDictionaryPronunciations(_ captures: [PronunciationEnrollmentCapture]) async throws -> Bool {
        let generation = self.lifecycleGeneration
        let fingerprint = self.loadedModelFingerprint ?? self.expectedModelFingerprint
            ?? (try? self.modelStore.selectedArtifact().descriptor.fingerprint)
        guard let fingerprint, captures.count >= 3 else { return false }
        if self.modelStore.encoderDictionarySupported(fingerprint: fingerprint) {
            let valid = try await GigaAMEncoderDictionaryStorage.validate(captures: captures,
                modelKey: GigaAMEncoderDictionaryStorage.modelKey(fingerprint: fingerprint), store: self.pronunciationStore)
            try Task.checkCancellation()
            guard self.lifecycleGeneration == generation else { throw CancellationError() }
            return valid
        }
        let key = GigaAMDictionaryAcoustics.modelKey(fingerprint: fingerprint)
        var references: [GigaAMAcousticFeatures] = []
        for capture in GigaAMDictionaryAcoustics.activeCaptures(captures) {
            try Task.checkCancellation()
            guard capture.modelKey == key, capture.extractorVersion == GigaAMAcousticFeatures.extractorVersion else { return false }
            let inspection: DictionaryAudioInspection
            if let pending = capture.pendingInspection { inspection = pending }
            else if let id = capture.inspectionID { inspection = try await self.pronunciationStore.inspection(for: id) }
            else { return false }
            guard inspection.isValid, inspection.frames.count == 1,
                  let frames = inspection.frames.first,
                  frames.frameDuration == GigaAMAcousticFeatures.frameDuration,
                  frames.hiddenSize == GigaAMAcousticFeatures.dimension else { return false }
            do { references.append(try GigaAMAcousticFeatures(values: frames.values)) }
            catch { return false }
        }
        let valid = try await Self.calibratesDictionaryReferences(references)
        try Task.checkCancellation()
        guard self.lifecycleGeneration == generation else { throw CancellationError() }
        return valid
    }

    @concurrent private static func calibratesDictionaryReferences(_ references: [GigaAMAcousticFeatures]) async throws -> Bool {
        try GigaAMAcousticMatcher.calibrate(references: references) != nil
    }

    func transcribeWithWordTimings(_ samples: [Float]) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) {
        let result = try await self.transcribeDetailed(samples)
        return (
            ASRTranscriptionResult(text: result.text, confidence: result.confidence, endOfUtteranceProbability: result.endOfUtteranceProbability),
            Self.wordTimings(result.words)
        )
    }

    /// The native decoder reports lexical CTC emission envelopes, not forced alignment.
    /// Keep their exact values while making the distinction available to every consumer.
    nonisolated static func wordTimings(_ words: [GigaAMWordTiming]) -> [ASRWordTiming] {
        words.map { word in
            let provenance: ASRWordTimingProvenance?
            if let source = word.sourceContext {
                provenance = source.isValid ? .init(basis: .tokenEmission,
                    sourceWindowID: "ctc:\(source.sampleRange.lowerBound):\(source.sampleRange.upperBound)",
                    sourceWordIndex: source.wordIndex) : nil
            } else {
                provenance = .init(basis: .tokenEmission)
            }
            return ASRWordTiming(text: word.text, start: word.start, end: word.end, timingProvenance: provenance)
        }
    }

    func modelsExistOnDisk() -> Bool {
        self.modelStore.modelsExistOnDisk(selection: self.admittedSource?.selection)
    }

    func unloadModel() async {
        // Invalidate ownership before suspending. An old prepare completion cannot
        // publish readiness or clear a newer session after this point.
        self.lifecycleGeneration += 1
        self.previewReuseSession?.invalidate()
        self.previewReuseSession = nil
        self.executionStatus = nil
        self.dictionaryReferenceCache = nil
        self.encoderReferenceCache = nil
        self.admittedEncoderReferenceKey = nil
        let adaptive = self.adaptivePreview
        self.neuralDecoder = nil
        self.adaptivePreview = nil
        self.previewSampleCount = 0
        self.usesFixedPreviewCadence = false
        let preparationTask = self.preparationTask
        let previewPreparation = self.cancelPreviewPreparation()
        let warmup = self.cancelReferenceWarmup()
        let runtime = self.runtime
        self.preparationTask = nil
        self.runtime = nil
        self.isReady = false
        self.loadedModelFingerprint = nil
        preparationTask?.cancel()
        if let task = preparationTask { _ = try? await task.value }
        await adaptive?.close()
        _ = await warmup?.value
        await previewPreparation?.value
        await runtime?.unload()
    }

    func releaseResidency() async { await self.unloadModel() }

    func importModel(from directory: URL) async throws {
        try await self.modelStore.importModel(from: directory)
    }

    func restoreDefaultModelSource() async throws {
        try await self.modelStore.restoreDefaultModelSource()
    }

    func clearCache() async throws {
        // Recovery belongs to the admitted artifact even if preparation or unload
        // suspends while the source profile is concealed or its lease is released.
        let admittedSelection = self.admittedSource?.selection
        await self.unloadModel()
        // Compiled graphs are derived from the weights, so deleting or repairing the model
        // also resets them. A graph another provider has loaded survives the unlink, and
        // its next load compiles it again.
        try? FileManager.default.removeItem(at: self.compiledModelCacheDirectory)
        try self.modelStore.removeOwnedModels(selection: admittedSelection)
    }
}

#if os(macOS) && arch(arm64)
extension PichiGigaAMProvider: IncrementalStreamingPreviewProvider, CancellableDictationPreview {
    func cancelPendingPreview(leaseID: UUID) {
        guard self.admittedSource?.leaseID == leaseID else { return }
        self.previewReuseSession?.invalidate()
    }
}
#endif
