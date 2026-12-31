#!/usr/bin/env python3
"""Exercise the production meeting backup handlers without hardware or app defaults."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from swift_source import declaration

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "Sources/Fluid/UI/MeetingTranscriptionView.swift"
PROJECTION = ROOT / "Sources/Fluid/UI/MeetingViewPrivateProjection.swift"


def array_literal(source: str, marker: str) -> str:
    start = source.index("[", source.index(marker) + len(marker))
    depth = 1
    end = start + 1
    while depth:
        depth += (source[end] == "[") - (source[end] == "]")
        end += 1
    return source[start:end]


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline-ref", help="Optional pre-fix git ref for reproduction checks")
    args = parser.parse_args()
    developer_dir = os.environ.get("DEVELOPER_DIR") or subprocess.check_output(
        ["xcode-select", "-p"], text=True, timeout=10
    ).strip()
    if not ("Xcode" in developer_dir and developer_dir.endswith(".app/Contents/Developer")):
        raise SystemExit("Set DEVELOPER_DIR to a full installed Xcode before running tests.")
    env = {**os.environ, "DEVELOPER_DIR": developer_dir}
    source = SOURCE.read_text()
    baseline = None
    if args.baseline_ref:
        baseline = subprocess.check_output(
            ["git", "show", f"{args.baseline_ref}:Sources/Fluid/UI/MeetingTranscriptionView.swift"],
            cwd=ROOT, text=True, timeout=10,
        )
        assert "settingsBackupDidRestore" not in baseline
    assert "AppPageHost(\n" in (ROOT / "Sources/Fluid/ContentView.swift").read_text()
    assert ".onReceive(NotificationCenter.default.publisher(for: .settingsBackupDidRestore))" in source
    assert ".onReceive(NotificationCenter.default.publisher(for: .meetingRecordingSourceChoiceDidChange))" in source
    assert ".onChange(of: self.canRefreshSetupAfterBackupRestore)" in source
    mode_observer = declaration(source, ".onChange(of: self.privateState.setupDraft.mode)")
    assert "self.privateState.run { _ in await self.refreshSources(requestPermissions: false) }" in mode_observer
    cancel = declaration(source, "private func cancelMeetingSettings()")
    cancel_guard = cancel.split("{", 1)[1].strip().splitlines()[0]
    assert cancel_guard == "if self.finishRestoredMeetingSettingsIfPending() { return }"
    save = declaration(source, "private func saveMeetingSettings()")
    save_guard = save.split("{", 1)[1].strip().splitlines()[0]
    assert save_guard == "guard SettingsStore.shared.fluidMeetEnabled, !self.finishRestoredMeetingSettingsIfPending() else { return false }"
    settings_editor = declaration(source, "private func settingsEditor(")
    editor_observer = declaration(settings_editor, ".onReceive(NotificationCenter.default.publisher(for: .settingsBackupDidRestore))")
    editor_restore = editor_observer.split("{ _ in", 1)[1].rsplit("}", 1)[0]

    draft = declaration(source, "struct MeetingTranscriptionSetupDraft:")
    if baseline is not None:
        assert draft == declaration(baseline, "struct MeetingTranscriptionSetupDraft:")
    members = "\n".join(declaration(source, marker) for marker in (
        "private var canRefreshSetupAfterBackupRestore:",
        "private func applyPendingBackupSetupRefresh()",
        "private func loadSavedSetup()",
        "private func finishRestoredMeetingSettingsIfPending()",
    ))
    # Use the compiled provider's actual metadata/default policy, without importing
    # inference adapters or making model installation queries in this UI probe.
    factory_source = (ROOT / "Sources/Fluid/Services/Meeting/PichiMeetingProviderFactory.swift").read_text()
    factory = factory_source[factory_source.index("enum PichiMeetingProviderFactory {"):
                             factory_source.index("    static func validateRecordingConfiguration(")] + "}\n"
    for field in ("providerFactory", "installedArtifact", "modelsExistOnDisk",
                  "admissionArtifactFingerprint", "installedArtifactFingerprint"):
        factory = "\n".join(line for line in factory.splitlines()
                            if not line.strip().startswith((f"let {field}:", f"var {field}:")))
        while f"{field}: {{" in factory:
            clause = declaration(factory, f"{field}: {{")
            factory = factory.replace(clause + ",", "").replace(clause, "")
    factory = factory.replace(declaration(factory, "    static func registeredModelsExistOnDisk("), "")
    factory = factory.replace(declaration(factory, "    private nonisolated static var whisperArtifactDirectory:"), "")
    # Retranscription model choices (not read by setup restoration) pull in the Parakeet
    # provider options and the full model catalogue; omit that one list.
    factory = factory.replace(declaration(factory, "    nonisolated static var retranscriptionModels:"), "")
    # Runtime profile wiring is not read by setup/default-language restoration.
    # Keep descriptor capabilities below, without importing inference model locators.
    factory = "\n".join(line for line in factory.splitlines()
                        if not line.strip().startswith(("let speakerProcessingProfiles:", "speakerProcessingProfiles:")))
    factory += "\n" + declaration(factory_source, "extension MeetingBackendID {") + "\n"
    backend_source = (ROOT / "Sources/Fluid/Services/Meeting/Backend/MeetingTranscriptionBackend.swift").read_text()
    metadata = "\n".join(declaration(backend_source, marker) for marker in (
        "nonisolated struct MeetingBackendID:",
        "nonisolated enum MeetingBackendExecutionLocality:",
        "nonisolated enum MeetingBackendResultContract:",
        "nonisolated enum MeetingDiarizationDependency:",
        "nonisolated enum MeetingBackendInputKind:",
        "nonisolated struct MeetingPCMObservationPolicy:",
        "nonisolated struct MeetingBackendDescriptor:",
    ))
    # PCM admission is exercised by the native backend tests, not these UI handlers.
    # Keep UI metadata fields/initializer; omit strict-PCM validators below.
    for marker in ("    func validatePCMInput(configuration:", "    func validatePCMInput(_ request:",
                   "    func validateSpeakerProcessingMode(configuration:"):
        while marker in metadata:
            metadata = metadata.replace(declaration(metadata, marker), "")
    language_source = (ROOT / "Sources/Fluid/Persistence/VoiceEngineLanguageCatalog.swift").read_text()
    whisper_marker = "    nonisolated static let whisperSupportedLanguageCodes: Set<String> = "
    whisper_languages = array_literal(language_source, whisper_marker)
    parakeet_source = (ROOT / "Sources/Fluid/Services/ParakeetSpeechModelCatalog.swift").read_text()
    parakeet_v3 = parakeet_source[parakeet_source.index("    static let v3 = Descriptor("):]
    parakeet_languages = array_literal(parakeet_v3, "supportedLanguageCodes:")
    # Substitute only the immutable catalog array so the real language policy compiles
    # without unrelated Parakeet artifact-verification/filesystem dependencies.
    parakeet_policy = next(line for line in language_source.splitlines()
                           if "static let parakeetV3LanguageIDs =" in line)
    parakeet_policy = parakeet_policy.replace("ParakeetSpeechModelCatalog.v3.supportedLanguageCodes",
                                             parakeet_languages)
    metadata += "\nenum VoiceEngineLanguageCatalog {\n" + whisper_marker + whisper_languages + "\n"
    metadata += parakeet_policy + "\n}\n"
    metadata += "\n" + declaration((ROOT / "Sources/Fluid/Services/Meeting/MeetingModels.swift").read_text(),
                                   "nonisolated enum MeetingAudioTrackKind:")
    metadata += "\n" + declaration((ROOT / "Sources/Fluid/Services/Meeting/Backend/MeetingCanonicalEvidenceTypes.swift").read_text(),
                                   "nonisolated enum MeetingTextUnitPrecision:") + "\n"
    models = (ROOT / "Sources/Fluid/Services/Meeting/MeetingModels.swift").read_text()
    model_declarations = "\n".join(declaration(models, marker) for marker in (
        "nonisolated enum MeetingCaptureMode:",
        "nonisolated enum MeetingSpeakerProcessingMode:",
        "nonisolated enum MeetingApplicationAudioScope:",
        "nonisolated enum MeetingMicrophoneRole:",
        "nonisolated struct MeetingRecordingDefaults:",
        "nonisolated struct MeetingApplicationIdentity:",
        "nonisolated struct MeetingMicrophoneIdentity:",
    ))
    application_option = declaration(source, "nonisolated struct MeetingApplicationOption:")
    source_contract = (ROOT / "Sources/Fluid/Services/Meeting/MeetingRecordingSource.swift").read_text()
    source_declarations = "\n".join(declaration(source_contract, marker) for marker in (
        "nonisolated enum MeetingRecordingSource:",
        "nonisolated enum MeetingRecordingSourceResolver",
        "nonisolated extension MeetingRecordingDefaults",
    ))
    source_refresh = declaration(source, "private func applyPendingSourceChoiceRefresh()")
    source_selection = declaration(source, "private func selectPreferredApplication(from")
    capture = (ROOT / "Sources/Fluid/Services/Meeting/PichiMeetingCaptureExtensions.swift").read_text()
    application_resolver = declaration(capture, "static func resolveRecordingApplication(")
    recording_start = declaration(source, "private func startRecording()")
    prompt = (ROOT / "Sources/Fluid/UI/MeetingRecordingSourcePrompt.swift").read_text()
    private_projection = "@MainActor\n" + declaration(PROJECTION.read_text(), "final class MeetingViewPrivateProjection:")
    detection_save = "\n".join(declaration(source, marker) for marker in (
        "if self.privateState.setupDraft.autoDetectEnabled != self.privateState.setupDraftBeforeEditing.autoDetectEnabled",
        "if self.privateState.setupDraft.browserDetectionEnabled != self.privateState.setupDraftBeforeEditing.browserDetectionEnabled",
    ))
    detection_save += "\n" + next(line for line in source.splitlines() if "self.privateState.setupDraft.saveCallObservationChanges(" in line)
    swift = r'''
import AppKit
import Combine
import Foundation
nonisolated final class UserDefaults: @unchecked Sendable {
    static let standard = UserDefaults()
    func string(forKey key: String) -> String? { nil }
    func set(_ value: Any?, forKey key: String) { fatalError("Unexpected preference write") }
}

final class SettingsStore {
    static let shared = SettingsStore()
    struct SpeechModel { let rawValue: String
        // Raw values of the production enum cases the factory descriptors name (138).
        static let parakeetTDTv2 = SpeechModel(rawValue: "parakeet-tdt-v2")
        static let fluidParakeetPro = SpeechModel(rawValue: "fluid-parakeet-pro")
    }
    var selectedSpeechModel = SpeechModel(rawValue: PichiMeetingProviderFactory.gigaamModelID)
    var meetingRecordingDefaults = MeetingRecordingDefaults.unconfigured
    var meetingRecentApplication: MeetingApplicationIdentity?
    var meetingAutoDetectEnabled = true
    var meetingAutoDetectBrowserEnabled = true
    var meetingFollowCallMicrophone = true
    var meetingUseCallSpeakerNames = false
    var meetingCallOwnNames = ""
    var meetingAudioRetentionPolicy = 7
    var fluidMeetEnabled = true
}
struct Identity { let id: String; var bundleIdentifier: String { id }; var displayName: String { id } }
struct Option { let identity: Identity }
final class Coordinator { var isQuiescent = true; var activeLanguage = "en" }
@MainActor protocol PrivateProfileTransitionParticipant: AnyObject {
    func prepareForPrivateProfileTransition() async throws
}
@MainActor final class PrivateProfileService {
    static let shared = PrivateProfileService()
    var projectionRevision = UUID()
    var isPrivateDataVisible = true
    var isTransitioning = false
    func register(_ participant: any PrivateProfileTransitionParticipant) {}
}
// No movie is being saved in this probe, so the page start is never held back by one.
@MainActor final class MeetingScreenRecorder {
    static let shared = MeetingScreenRecorder()
    struct Phase { let busy = false }
    let phase = Phase()
}
// Keep the floating panel inert, but run the real check before a direct page start.
@MainActor final class MeetingRecordingSourcePromptController {
    static let shared = MeetingRecordingSourcePromptController()
    var pageMicrophone: PageMicrophone?
    func handleShortcut(microphoneID: String?, pageMicrophone: PageMicrophone?, windowVideo: UInt32?) {}
    func rememberPageMicrophone(_ microphone: MeetingMicrophoneIdentity) { pageMicrophone = PageMicrophone(microphone: microphone) }
''' + declaration(prompt, "nonisolated struct PageMicrophone:") + '\n' + declaration(prompt, "func startFromPage(") + r'''
}
typealias MeetingSessionID = UUID
struct MeetingSession { let id: MeetingSessionID }
struct MeetingApplicationIcon: Equatable, Sendable {}
''' + metadata + factory + model_declarations + '\n' + application_option + r'''
enum MeetingAutoDetector {
    struct ResolvedTarget { let bundleIdentifier: String; let pid: Int32; let windowID: UInt32? }
}
enum MeetingCaptureError: Error { case applicationNotSelected, applicationUnavailable(String), applicationAmbiguous(String), microphoneUnavailable }
enum MeetingCaptureSourceCatalog {
    struct Snapshot { let identities: [MeetingMicrophoneIdentity] }
    static func microphoneSnapshot() async -> Snapshot { fatalError("An automatic start should not recheck a manual device") }
''' + application_resolver + r'''
}
''' + source_declarations + '\n' + draft + '\n' + private_projection + r'''
final class SourceChoiceHarness {
    let privateState = MeetingViewPrivateProjection()
    var canRefreshSetupAfterBackupRestore = true
    var applications: [MeetingApplicationOption] = []
    var appServices = SourceChoiceServices()
    func regenerateDefaultTitleIfNeeded() {
        if !privateState.setupDraft.titleWasEdited {
            privateState.setupDraft.title = MeetingTranscriptionSetupDraft.defaultTitle(
                mode: privateState.setupDraft.mode, applicationDisplayName: nil)
        }
    }
    func changed() {
        privateState.pendingSourceChoiceRefresh = true
        applyPendingSourceChoiceRefresh()
    }
    func safe() {
        canRefreshSetupAfterBackupRestore = true
        applyPendingSourceChoiceRefresh()
    }
''' + source_refresh + '\n' + source_selection + r'''
}
struct SourceChoiceServices { var meetingAutomaticTarget: MeetingAutoDetector.ResolvedTarget? }
final class Harness {
    let coordinator = Coordinator()
    let privateState = MeetingViewPrivateProjection()
    // Preserve the probe's assertions through aliases to the real view owner.
    var setupDraft: MeetingTranscriptionSetupDraft {
        get { privateState.setupDraft }
        set { privateState.setupDraft = newValue }
    }
    var setupDraftBeforeEditing: MeetingTranscriptionSetupDraft {
        get { privateState.setupDraftBeforeEditing }
        set { privateState.setupDraftBeforeEditing = newValue }
    }
    var pendingBackupSetupRefresh: Bool {
        get { privateState.pendingBackupSetupRefresh }
        set { privateState.pendingBackupSetupRefresh = newValue }
    }
    var draftMeetingAudioRetentionPolicy: Int {
        get { privateState.draftMeetingAudioRetentionPolicy }
        set { privateState.draftMeetingAudioRetentionPolicy = newValue }
    }
    var cachedSystemDefaultMicrophoneUID: String? = "cached-mic"
    var isStarting = false, isStopping = false, isRetrying = false
    var isRefreshingSources = false
    var actionErrorMessage: String?
    var microphones = [Option(identity: Identity(id: "cached-mic"))]
    var applications = [Option(identity: Identity(id: "cached-app"))]
    var selectedIdentities = 0
    var persistedWrites = 0
    var hardwareQueries = 0
    func selectPreferredMicrophone(from identities: [Identity], systemDefaultUID: String?) {
        selectedIdentities += 1
        setupDraft.selectedMicrophoneID = identities.first(where: { $0.id == systemDefaultUID })?.id
    }
    func selectPreferredApplication(from identities: [Identity]) {
        selectedIdentities += 1
        setupDraft.selectedApplicationID = identities.first?.id
    }
    func regenerateDefaultTitleIfNeeded() {
        if !setupDraft.titleWasEdited {
            setupDraft.title = MeetingTranscriptionSetupDraft.defaultTitle(mode: setupDraft.mode, applicationDisplayName: nil)
        }
    }
''' + members + r'''
    func saveDetection() {
        let settings = SettingsStore.shared
''' + detection_save + r'''
    }
    func notifyRestore() { pendingBackupSetupRefresh = true; applyPendingBackupSetupRefresh() }
    func reachSafePoint() { if canRefreshSetupAfterBackupRestore { applyPendingBackupSetupRefresh() } }
    func notifyRestoreWhileEditing() {
''' + editor_restore + r'''
    }
    func saveSettings() -> Bool {
''' + save_guard + r'''
        persistedWrites += 1
        return true
    }
    func cancelSettings() {
''' + cancel_guard + r'''
        hardwareQueries += 1
    }
    func expect(_ ok: Bool, _ message: String) { check(ok, message) }
}
var assertions = 0
func check(_ ok: Bool, _ message: String) {
    assertions += 1
    if !ok { fatalError(message) }
}
func restored(_ language: String = "fr", _ mode: MeetingCaptureMode = .inRoom) {
    var defaults = MeetingRecordingDefaults.unconfigured
    defaults.languageCode = language; defaults.mode = mode
    SettingsStore.shared.meetingRecordingDefaults = defaults
}
func fresh() -> Harness {
    restored("en", .onlineCall)
    SettingsStore.shared.meetingAutoDetectEnabled = true
    SettingsStore.shared.meetingAutoDetectBrowserEnabled = true
    SettingsStore.shared.meetingFollowCallMicrophone = true
    SettingsStore.shared.meetingAudioRetentionPolicy = 7
    SettingsStore.shared.meetingRecentApplication = nil
    SettingsStore.shared.selectedSpeechModel = .init(rawValue: PichiMeetingProviderFactory.gigaamModelID)
    SettingsStore.shared.fluidMeetEnabled = true
    return Harness()
}
@MainActor final class StartCoordinator {
    var calls = 0
    var continuation: CheckedContinuation<Void, Never>?
    func startRecording(configuration: StartConfiguration) async throws {
        calls += 1
        await withCheckedContinuation { continuation = $0 }
    }
    func finish() { continuation?.resume(); continuation = nil }
}
struct StartConfiguration { let microphone: MeetingMicrophoneIdentity }
struct StartReadiness {
    let activityReady = true, storageReady = true, microphoneReady = true, meetingAudioReady = true
    let blockingMessage: String? = nil
}
@MainActor final class StartHarness {
    var windowVideo: UInt32?
    let settings = SettingsStore.shared
    let coordinator = StartCoordinator()
    let readiness = StartReadiness()
    let captureConfiguration: StartConfiguration? = StartConfiguration(microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic", displayName: "Mic"))
    let applications = [MeetingApplicationOption(identity: MeetingApplicationIdentity(bundleIdentifier: "manual.app", processID: 42, displayName: "Manual App"))]
    let privateState = MeetingViewPrivateProjection()
    var setupDraft: MeetingTranscriptionSetupDraft {
        get { privateState.setupDraft }
        set { privateState.setupDraft = newValue }
    }
    var pendingBackupSetupRefresh: Bool {
        get { privateState.pendingBackupSetupRefresh }
        set { privateState.pendingBackupSetupRefresh = newValue }
    }
    var isStarting = false
    init() { setupDraft.mode = .onlineCall; setupDraft.chooseApplication(applications[0].identity) }
    func waitForStart() async { while coordinator.continuation == nil { await Task.yield() } }
    func finish() async { coordinator.finish(); while isStarting { await Task.yield() } }
    // The extracted start saves the open meeting's notes first (#1432); nothing is typed here.
    final class NotesFlush { func flushAndWait() async {} }
    let notes = NotesFlush()
''' + recording_start + r'''
    func start() { startRecording() }
}
@main enum Tests {
 @MainActor static func main() async {
    let stale = fresh()
    SettingsStore.shared.meetingAutoDetectEnabled = false
    SettingsStore.shared.meetingAutoDetectBrowserEnabled = false
    SettingsStore.shared.meetingFollowCallMicrophone = false
    SettingsStore.shared.meetingUseCallSpeakerNames = true
    stale.saveDetection()
    check(SettingsStore.shared.meetingUseCallSpeakerNames, "an unchanged sheet keeps a newer choice of call naming")
    check(!SettingsStore.shared.meetingFollowCallMicrophone, "an unchanged sheet preserves a newer call microphone preference")
    check(!SettingsStore.shared.meetingAutoDetectEnabled && !SettingsStore.shared.meetingAutoDetectBrowserEnabled,
          "saving unchanged settings preserves newer detection choices")
    let edited = fresh()
    edited.setupDraft.autoDetectEnabled = false
    edited.setupDraft.browserDetectionEnabled = false
    edited.setupDraft.followCallMicrophone = false
    edited.setupDraft.useCallSpeakerNames.toggle()
    edited.saveDetection()
    check(SettingsStore.shared.meetingUseCallSpeakerNames == edited.setupDraft.useCallSpeakerNames, "explicit call naming preference is saved")
    check(!SettingsStore.shared.meetingFollowCallMicrophone, "saving an explicit call microphone switch edit persists it")
    check(!SettingsStore.shared.meetingAutoDetectEnabled && !SettingsStore.shared.meetingAutoDetectBrowserEnabled,
          "explicit switch edits are saved")
    let mixed = fresh()
    mixed.setupDraft.autoDetectEnabled = false
    SettingsStore.shared.meetingAutoDetectBrowserEnabled = false
    mixed.saveDetection()
    check(!SettingsStore.shared.meetingAutoDetectEnabled && !SettingsStore.shared.meetingAutoDetectBrowserEnabled,
          "editing one switch does not overwrite a newer choice for the other")
    // Reproduce pre-fix: real production draft is a value snapshot, not a settings binding.
    let baseline = fresh()
    restored()
    check(baseline.setupDraft.languageCode == "en" && baseline.setupDraft.mode == .onlineCall,
          "baseline hidden page keeps stale language/mode after defaults import")
    print("PASS: setup draft is a snapshot; restore notification must refresh it")
    baseline.notifyRestore()
    check(baseline.setupDraft.languageCode == "fr" && baseline.setupDraft.mode == .inRoom, "idle restore refreshes language/mode without widening microphone-only capture")
    check(baseline.setupDraftBeforeEditing == baseline.setupDraft, "cancel snapshot follows restored setup")
    check(baseline.hardwareQueries == 0 && baseline.persistedWrites == 0, "restore handler performs neither synchronous source queries nor persistence")
    check(baseline.setupDraft.selectedMicrophoneID == "cached-mic" && baseline.setupDraft.selectedApplicationID == "cached-app", "cached identities populate restored setup")
    check(baseline.coordinator.activeLanguage == "en", "active capture configuration is never rewritten")

    for blocker in 0..<5 {
        let h = fresh()
        switch blocker {
        case 0: h.coordinator.isQuiescent = false
        case 1: h.isStarting = true
        case 2: h.isStopping = true
        case 3: h.isRetrying = true
        default: h.isRefreshingSources = true
        }
        h.setupDraft.title = "User's meeting"; h.setupDraft.titleWasEdited = true
        restored(); h.notifyRestore()
        check(h.pendingBackupSetupRefresh && h.setupDraft.languageCode == "en", "busy workspace restore defers \(blocker)")
        check(h.selectedIdentities == 0 && h.persistedWrites == 0, "deferral has no effects \(blocker)")
        restored("de", .onlineCall); h.notifyRestore()
        check(h.setupDraft.title == "User's meeting", "repeated restore preserves active edited input \(blocker)")
        h.coordinator.isQuiescent = true; h.isStarting = false; h.isStopping = false
        h.isRetrying = false; h.isRefreshingSources = false
        h.reachSafePoint()
        check(!h.pendingBackupSetupRefresh && h.setupDraft.languageCode == "de", "workspace safe point uses latest coalesced restore \(blocker)")
        check(h.setupDraft.title == "User's meeting" && h.setupDraft.titleWasEdited, "custom title survives refresh \(blocker)")
        let identityCount = h.selectedIdentities
        h.reachSafePoint()
        check(h.selectedIdentities == identityCount, "safe-point events do not replay completed restore \(blocker)")
    }
    for save in [false, true] {
        let editor = fresh()
        restored(); editor.notifyRestoreWhileEditing()
        check(editor.pendingBackupSetupRefresh && editor.setupDraft.languageCode == "en", "editing defers replacing the draft")
        if save {
            check(!editor.saveSettings(), "stale Save leaves the restored draft open for review")
        } else {
            editor.cancelSettings()
        }
        check(!editor.pendingBackupSetupRefresh && editor.setupDraft.languageCode == "fr", "Save or Cancel loads restored settings")
        check(editor.persistedWrites == 0 && editor.hardwareQueries == 0, "stale Save or Cancel stops before writing or refreshing sources")
    }
    let workspace = fresh()
    let editor = fresh()
    workspace.coordinator.isQuiescent = false
    restored(); workspace.notifyRestore(); editor.notifyRestoreWhileEditing()
    check(!editor.saveSettings() && editor.setupDraft.languageCode == "fr", "settings can show the restored draft while capture is active")
    check(workspace.pendingBackupSetupRefresh && workspace.setupDraft.languageCode == "en", "the active workspace keeps its setup")
    workspace.coordinator.isQuiescent = true; workspace.reachSafePoint()
    check(workspace.setupDraft.languageCode == "fr" && workspace.persistedWrites == 0, "capture completion applies pending restore without writes")

    let disabledEditor = fresh()
    SettingsStore.shared.fluidMeetEnabled = false
    check(!disabledEditor.saveSettings() && disabledEditor.persistedWrites == 0, "a save from hidden settings cannot write after FluidMeet is turned off")

    let rapid = fresh()
    restored(); rapid.notifyRestore()
    restored("de", .onlineCall); rapid.notifyRestore()
    check(rapid.setupDraft.languageCode == "de" && rapid.setupDraft.mode == .onlineCall, "rapid change-back restore keeps latest values")
    restored("fr", .inRoom); rapid.notifyRestore(); restored("de", .inRoom); rapid.notifyRestore()
    check(rapid.setupDraft.languageCode == "de" && !rapid.pendingBackupSetupRefresh, "same-mode repeated restores consume latest language without stale pending state")
    for (modelID, expectedDefault) in [
        (PichiMeetingProviderFactory.gigaamModelID, "ru"),
        (PichiMeetingProviderFactory.whisperTinyModelID, "auto"),
        (PichiMeetingProviderFactory.parakeetV3ModelID, "auto"),
    ] {
        let legacy = fresh()
        SettingsStore.shared.selectedSpeechModel = .init(rawValue: modelID)
        SettingsStore.shared.meetingRecordingDefaults.languageCode = nil
        legacy.notifyRestore()
        check(PichiMeetingProviderFactory.registeredBackendDescriptor(for: modelID) != nil,
              "restored model retains its real registration")
        check(PichiMeetingProviderFactory.registeredLanguageCodes(for: modelID)?.contains(expectedDefault) == true,
              "default language is supported by actual registered metadata")
        check(legacy.setupDraft.languageCode == expectedDefault && legacy.hardwareQueries == 0,
              "legacy language uses selected provider metadata without source discovery")
        SettingsStore.shared.meetingRecordingDefaults.languageCode = "de"
        legacy.notifyRestore()
        check(legacy.setupDraft.languageCode == "de", "explicit restored language takes precedence over selected provider metadata")
    }
    check(PichiMeetingProviderFactory.defaultLanguageCode(for: "unknown-synthetic-model") == nil
          && PichiMeetingProviderFactory.registeredLanguageCodes(for: "unknown-synthetic-model") == nil,
          "unknown models do not acquire fabricated registration metadata")
    let missing = fresh(); missing.microphones = []; missing.applications = []
    restored(); missing.notifyRestore()
    check(missing.setupDraft.selectedMicrophoneID == nil && missing.setupDraft.selectedApplicationID == nil, "missing cached sources stay unselected")
    check(missing.hardwareQueries == 0 && !missing.pendingBackupSetupRefresh, "missing sources do not create a permanent pending restore")

    for superseded in 0..<3 {
        SettingsStore.shared.meetingRecordingDefaults = .unconfigured
        let start = StartHarness()
        start.start(); await start.waitForStart()
        if superseded > 0 { restored("fr", .inRoom) }
        if superseded == 1 { start.pendingBackupSetupRefresh = true }
        await start.finish()
        let saved = SettingsStore.shared.meetingRecordingDefaults
        if superseded == 0 {
            check(saved.mode == .onlineCall && saved.applicationBundleIdentifier == "manual.app", "successful quick Change/Start persists manual source")
        } else {
            check(saved.mode == .inRoom && saved.languageCode == "fr" && saved.applicationBundleIdentifier == nil, "backup or another window's settings during start supersede older frozen defaults")
        }
    }
    let source = SourceChoiceHarness()
    let chosen = MeetingApplicationIdentity(bundleIdentifier: "synthetic.call", processID: 41, displayName: "Synthetic Call")
    let replacement = MeetingApplicationIdentity(bundleIdentifier: chosen.bundleIdentifier, processID: 42, displayName: chosen.displayName)
    source.applications = [MeetingApplicationOption(identity: chosen), MeetingApplicationOption(identity: replacement)]
    source.privateState.setupDraft.title = "User's private meeting"
    source.privateState.setupDraft.titleWasEdited = true
    source.privateState.setupDraft.languageCode = "ru"
    source.privateState.setupDraft.selectedMicrophoneID = "chosen-mic"
    var sourceDefaults = MeetingRecordingDefaults.unconfigured
    sourceDefaults.isConfigured = true
    sourceDefaults.mode = .onlineCall
    sourceDefaults.applicationAudioScope = .selectedApplication
    sourceDefaults.applicationBundleIdentifier = chosen.bundleIdentifier
    SettingsStore.shared.meetingRecordingDefaults = sourceDefaults
    SettingsStore.shared.meetingRecentApplication = chosen
    source.changed()
    check(source.privateState.setupDraft.selectedApplicationID == MeetingApplicationOption(identity: chosen).id,
          "source notification restores the exact last-picked PID among simultaneous app instances")
    check(source.privateState.setupDraft.languageCode == "ru" && source.privateState.setupDraft.selectedMicrophoneID == "chosen-mic"
          && source.privateState.setupDraft.title == "User's private meeting" && source.privateState.setupDraft.titleWasEdited,
          "source-only refresh preserves language, microphone and user title data")
    source.applications = [MeetingApplicationOption(identity: replacement)]
    source.changed()
    check(!source.applications.contains { $0.id == source.privateState.setupDraft.selectedApplicationID },
          "missing exact PID stays unavailable instead of following a replacement process")
    let appWide = MeetingRecordingSourceResolver.applicationChoices(from: [chosen, replacement])[0]
    let legacyUnbound = MeetingApplicationIdentity(bundleIdentifier: chosen.bundleIdentifier, processID: nil, displayName: chosen.displayName)
    check(MeetingApplicationOption(identity: legacyUnbound).id != MeetingApplicationOption(identity: appWide).id,
          "absent all-instances intent cannot alias an explicitly app-wide picker identity")
    source.applications.append(MeetingApplicationOption(identity: appWide))
    SettingsStore.shared.meetingRecentApplication = appWide
    source.changed()
    check(source.privateState.setupDraft.selectedApplicationID == MeetingApplicationOption(identity: appWide).id
          && appWide.capturesAllInstances == true,
          "only an explicit app-wide choice restores an all-instances selection")
    SettingsStore.shared.meetingRecentApplication = chosen
    source.changed()
    check(source.privateState.setupDraft.selectedApplicationID == MeetingApplicationOption(identity: chosen).id,
          "legacy PID recency never widens to an available all-instances option")
    source.canRefreshSetupAfterBackupRestore = false
    sourceDefaults.applicationAudioScope = .systemAudio
    sourceDefaults.applicationBundleIdentifier = nil
    SettingsStore.shared.meetingRecordingDefaults = sourceDefaults
    SettingsStore.shared.meetingRecentApplication = nil
    source.changed()
    check(source.privateState.pendingSourceChoiceRefresh && source.privateState.setupDraft.applicationAudioScope == .selectedApplication,
          "busy capture or open settings defers source updates")
    sourceDefaults.mode = .inRoom
    SettingsStore.shared.meetingRecordingDefaults = sourceDefaults
    source.changed(); source.safe()
    check(source.privateState.setupDraft.mode == .inRoom && !source.privateState.pendingSourceChoiceRefresh,
          "deferred updates coalesce to the latest microphone-only choice")
    sourceDefaults.mode = .onlineCall
    SettingsStore.shared.meetingRecordingDefaults = sourceDefaults
    source.changed()
    check(source.privateState.setupDraft.mode == .onlineCall && source.privateState.setupDraft.applicationAudioScope == .systemAudio
          && source.privateState.setupDraft.selectedApplicationID == nil,
          "system audio remains distinct from microphone-only and selected-application capture")
    sourceDefaults.applicationAudioScope = .selectedApplication
    SettingsStore.shared.meetingRecordingDefaults = sourceDefaults
    source.applications = [MeetingApplicationOption(identity: chosen), MeetingApplicationOption(identity: replacement)]
    source.appServices.meetingAutomaticTarget = MeetingAutoDetector.ResolvedTarget(
        bundleIdentifier: chosen.bundleIdentifier, pid: chosen.processID!, windowID: nil)
    source.changed()
    check(source.privateState.setupDraft.usesAutomaticApplication
          && source.privateState.setupDraft.selectedApplicationID == MeetingApplicationOption(identity: chosen).id
          && SettingsStore.shared.meetingRecentApplication == nil,
          "automatic detection keeps its exact PID without persisting suggestion recency")
    PrivateProfileService.shared.isPrivateDataVisible = false
    sourceDefaults.mode = .inRoom
    SettingsStore.shared.meetingRecordingDefaults = sourceDefaults
    source.changed()
    check(source.privateState.pendingSourceChoiceRefresh && source.privateState.setupDraft.mode == .onlineCall,
          "concealed profiles cannot apply source callbacks")
    source.privateState.clearPayloads()
    check(!source.privateState.pendingSourceChoiceRefresh && !source.privateState.setupDraft.titleWasEdited,
          "profile concealment clears pending source refresh and private title payloads")
    PrivateProfileService.shared.isPrivateDataVisible = true
    print("PASS: \(assertions) production-handler assertions")
 }
}
'''
    with tempfile.TemporaryDirectory(prefix="fluidvoice-meeting-backup-") as directory:
        directory = Path(directory)
        swift_file = directory / "Tests.swift"
        swift_file.write_text(swift)
        profile_types = directory / "ProfileTypes.swift"
        subprocess.run(["python3", "Tests/Support/write_private_profile_standalone_types.py",
                        str(profile_types), "--synthetic-brand"], cwd=ROOT, env=env, check=True, timeout=15)
        # The factory descriptors name ParakeetSpeechModelCatalog.v3/v2/pro (138). Compile the real catalog; its only
        # outside dependency is the artifact-completeness query, which this probe never reaches.
        downloader = directory / "ModelDownloader.swift"
        downloader.write_text("import Foundation\nnonisolated enum HuggingFaceModelDownloader {\n"
                              "    static func artifactIsComplete(at url: URL, isDirectory: Bool) -> Bool { false }\n}\n")
        executable = directory / "tests"
        subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-swift-version", "5", "-default-isolation", "MainActor",
                        "-module-cache-path", str(directory / "ModuleCache"),
                        str(profile_types), str(ROOT / "Sources/Fluid/Account/PrivateProfileStorage.swift"),
                        str(ROOT / "Sources/Fluid/Localization/AppLocalization.swift"),
                        str(ROOT / "Sources/Fluid/Services/ParakeetSpeechModelCatalog.swift"), str(downloader),
                        str(swift_file), "-o", str(executable)],
                       env=env, check=True, timeout=60)
        subprocess.run([str(executable)], env=env, check=True, timeout=15)


if __name__ == "__main__":
    main()
