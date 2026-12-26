#!/usr/bin/env python3
"""Run actual capture presentation callbacks and stream buffer with UI-free doubles."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def declaration(source, marker):
    start = source.index(marker)
    brace = source.index("{", start)
    depth, end = 1, brace + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline-ref", help="Run the regression against an older ContentView")
    parser.add_argument("--unguarded-callback", choices=["status", "preview", "final", "immediate"],
                        help="Negative control that removes one source-owner fence from the projected body")
    parser.add_argument("--unguarded-menu", choices=["preview", "meeting", "conceal", "start-error", "queued-start"],
                        help="Negative control that removes one menu source-owner or conceal fence")
    parser.add_argument("--unguarded-discovery", action="store_true", help="Negative control for the actual held discovery/start path")
    parser.add_argument("--unjoined-discovery", action="store_true", help="Negative control for discovery transition registration")
    parser.add_argument("--unguarded-verifier", choices=["post", "presentation"], help="Negative control for retained paste feedback")
    parser.add_argument("--unjoined-verifier", action="store_true", help="Negative control for actual reader transition registration")
    parser.add_argument("--uncancelled-verifier", action="store_true", help="Negative control for detached reader cancellation forwarding")
    parser.add_argument("--unchecked-readback", action="store_true", help="Negative control for real verifier cancellation checks")
    args = parser.parse_args()
    source_path = "Sources/Fluid/ContentView.swift"
    content = (subprocess.check_output(["git", "show", f"{args.baseline_ref}:{source_path}"], cwd=ROOT, text=True)
               if args.baseline_ref else (ROOT / source_path).read_text())
    asr = (ROOT / "Sources/Fluid/Services/ASRService.swift").read_text()
    # Bodies are compiled unchanged. Expose only access control for deterministic observation
    # of whether the real buffer's MainActor publication is still queued before scope changes.
    preview_source = (ROOT / "Sources/Fluid/Services/DictationAIStreamPreviewBuffer.swift").read_text()
    buffer = declaration(preview_source, "final nonisolated class DictationAIStreamPreviewBuffer:").replace("    private ", "    ")
    schedule_start = asr.index("func scheduleDeferredMainActorOperation(")
    schedule = asr[schedule_start:asr.index("/// Identifies the recording", schedule_start)].strip()
    callbacks = "\n".join(declaration(content, marker).replace("private func", "func", 1) for marker in [
        "    private func makeAIProcessingFeedback(", "    private func prepareOverlayForASRStop("])
    if args.unguarded_callback == "immediate":
        callbacks = callbacks.replace("guard privateOperations.isCurrent else { return (true, nil) }", "", 1)
    elif args.unguarded_callback:
        fence = "guard privateOperations.isCurrent,"
        index = ["status", "preview", "final"].index(args.unguarded_callback)
        parts = callbacks.split(fence)
        assert len(parts) == 4, "Exactly three queued callback fences are projected"
        callbacks = fence.join(parts[:index + 1]) + "guard " + fence.join(parts[index + 1:])
    menu = (ROOT / "Sources/Fluid/Services/MenuBarManager.swift").read_text()
    service = (ROOT / "Sources/Fluid/Services/AppServices+MeetingMenuBar.swift").read_text()
    service_start = declaration(service, "    func startMeetingRecordingFromMenuBar()")
    if args.unguarded_discovery:
        service_start = service_start.replace("guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork else { throw CancellationError() }", "")
        service_start = service_start.replace("PrivateProfileOperationOwner(registerForTransitions: true)", "UnownedDiscoveryDouble()")
    if args.unjoined_discovery:
        service_start = service_start.replace("PrivateProfileOperationOwner(registerForTransitions: true)", "PrivateProfileOperationOwner(registerForTransitions: false)")
    coordinator = (ROOT / "Sources/Fluid/Services/Meeting/MeetingSessionCoordinator.swift").read_text()
    meeting_models = (ROOT / "Sources/Fluid/Services/Meeting/MeetingModels.swift").read_text()
    recent_application = declaration((ROOT / "Sources/Fluid/Services/Meeting/MeetingRecordingSource.swift").read_text(),
                                     "    func preferringLastPickedApplication(")
    partial_start = menu.index("        asrService.$partialTranscription")
    partial_end = menu.index("            .store(in: &self.cancellables)", partial_start) + len("            .store(in: &self.cancellables)")
    partial = menu[partial_start:partial_end]
    assert partial.index(".map {") < partial.index(".receive(on:"), "Profile ownership is captured before preview queue dispatch"
    meeting = declaration(menu, "    func configure(meetingCoordinator:")
    assert meeting.index(".map {") < meeting.index(".receive(on:"), "Profile ownership is captured before meeting queue dispatch"
    observer_start = menu.index("        NotificationCenter.default.publisher(for: PrivateProfileService.willConceal)")
    observer_end = menu.index("        NotificationCenter.default.publisher(for: AppBrand.appearanceChanged)", observer_start)
    observer = menu[observer_start:observer_end]
    assert "MainActor.assumeIsolated" in observer and "Task {" not in observer and ".receive(on:" not in observer
    spoken_send = declaration((ROOT / source_path).read_text(), "    private func handleSpokenSendPartialTranscription(")
    assert spoken_send.index("self.privateOutputOperations.isCurrent") < spoken_send.index("self.spokenSendArming.update")
    typing = (ROOT / "Sources/Fluid/Services/TypingService.swift").read_text()
    verifier = declaration(typing, "    private func verifyPasteLanded(").replace("private func", "func", 1)
    paste_observer_start = menu.index("        NotificationCenter.default.publisher(for: .fluidPasteRecoveryAvailable)")
    paste_observer_end = menu.index("        // Subscribe to recording state changes", paste_observer_start)
    paste_observer = menu[paste_observer_start:paste_observer_end]
    paste_presentation = "\n".join(declaration(menu, marker).replace("private func", "func", 1) for marker in (
        "    func showPasteNotLandedFailure(", "    private func queuePasteRecovery(", "    private func presentPendingPasteRecovery()"))
    delivery_start = typing.index("    func typeOutputPlanInstantly(")
    delivery = typing[delivery_start:typing.index("    func typeOutputPlanInstantly(", delivery_start + 1)]
    assert delivery.index("let profile = PrivateProfileStorage.current") < delivery.index("await ")
    assert "callerIsOutputValid() && PrivateProfileStorage.isReadable(profile) && PrivateProfileStorage.acceptsNewWork" in delivery
    # SwiftFormat puts each argument on its own line, so compare the call with whitespace collapsed.
    compact_delivery = " ".join(delivery.split())
    assert "self.verifyPasteLanded( text, before: verificationBefore, profile: profile," in compact_delivery
    assert "verificationID: verificationID, postedAt: completedAt, isOutputValid: isOutputValid, evidence: evidence )" in compact_delivery
    evidence_closure = declaration(delivery, "        let evidence = PasteRecoveryEvidence { recovery in")
    if args.unguarded_verifier == "post":
        fence = "guard !Task.isCancelled, owner.isCurrent, isOutputValid(), PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork else { return }"
        assert verifier.count(fence) == 1
        verifier = verifier.replace(fence, "", 1)
    elif args.unguarded_verifier == "presentation":
        fence = "guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork else { return }"
        assert paste_presentation.count(fence) == 1
        paste_presentation = paste_presentation.replace(fence, "", 1)
        pending_fence = declaration(paste_presentation, "        guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork else {")
        assert "self.pasteRecoveryInbox.expire(now: .infinity)" in pending_fence
        paste_presentation = paste_presentation.replace(pending_fence, "", 1)
    if args.unjoined_verifier:
        assert verifier.count("PrivateProfileOperationOwner(registerForTransitions: true)") == 1
        verifier = verifier.replace("PrivateProfileOperationOwner(registerForTransitions: true)", "PrivateProfileOperationOwner(registerForTransitions: false)")
    if args.uncancelled_verifier:
        assert verifier.count("worker.cancel()") == 1
        verifier = verifier.replace("worker.cancel()", "// Negative control: reader cancellation omitted")
    real_verifier = (ROOT / "Sources/Fluid/Services/PasteVerifier.swift").read_text()
    real_verify_start = real_verifier.index("    nonisolated static func verify(")
    real_verify_body = real_verifier[real_verify_start:real_verifier.index("\n    }\n", real_verify_start) + len("\n    }")]
    recovery_policy = "\n".join("@MainActor\n" + declaration(real_verifier, marker) for marker in (
        "final class PasteRecoveryEvidence {", "final class PasteRecoveryInbox {", "final class PasteRecoverySequence {"))
    # The probe drives cancellation through verify's own `wait` seam; fail if the real signature or guard drifts.
    assert real_verify_body.count("wait: (TimeInterval) async -> Bool") == 1, \
        "PasteVerifier.verify no longer takes the wait seam; update PasteWaitGate in Tests/PrivateCaptureFeedbackTests.swift"
    assert real_verify_body.count('guard await wait(delay), !Task.isCancelled else { return .unknown(reason: "cancelled") }') == 1, \
        "PasteVerifier.verify changed its cancellation guard after a pause; re-check the cancellation cases of the probe"
    real_timing = "\n".join(line for line in real_verifier.splitlines() if line.startswith((
        "    nonisolated static let firstCheckDelay:", "    nonisolated static let secondCheckDelay:", "    nonisolated static let finalCheckDelay:"
    )))
    assert len(real_timing.splitlines()) == 3
    if args.unchecked_readback:
        real_verify_body = real_verify_body.replace('return !Task.isCancelled', 'return true')
        real_verify_body = real_verify_body.replace('return false', 'return true')
        real_verify_body = real_verify_body.replace('        guard !Task.isCancelled else { return .unknown(reason: "cancelled") }', '')
        real_verify_body = real_verify_body.replace(
            'guard await wait(delay), !Task.isCancelled else { return .unknown(reason: "cancelled") }',
            '_ = await wait(delay)')
    real_readback = "\n".join(declaration(real_verifier, marker) for marker in [
        "    nonisolated struct Snapshot:", "    enum Verdict: Equatable {", "    private nonisolated static func unchangedVerdict(",
        "    private nonisolated static func confirmation(", "    private nonisolated static func normalize(",
        "    private nonisolated static func occurrences(", "    nonisolated static func isTextRole("])
    real_readback = real_readback.replace("let element: AXUIElement", "let element: NSObject")
    capture = declaration(real_verifier, "    nonisolated static func capture()")
    assert capture.index("!Task.isCancelled") < capture.index("AXIsProcessTrusted()")
    for marker in ["    private nonisolated static func string(",
                   "    private nonisolated static func number(", "    private nonisolated static func range("]:
        body = declaration(real_verifier, marker)
        assert body.index("!Task.isCancelled") < body.index("AXUIElementCopyAttributeValue(")
    menu_types = "\n".join(declaration(menu, marker).replace("private ", "", 1) for marker in [
        "    private enum MeetingMenuActivity:", "    private struct MeetingMenuPresentation"])
    menu_methods = "\n".join(declaration(menu, marker).replace("@objc private func", "func", 1).replace("private func", "func", 1).replace("private var", "var", 1) for marker in [
        "    private func applyMeetingPresentation(", "    private func concealPrivatePresentation()",
        "    private var canStartMeetingRecording:", "    func startMeetingRecordingInBackground(",
        "    @objc private func startMeetingRecording()", "    @objc private func stopMeetingRecording()"])
    if args.unguarded_menu == "preview":
        partial = partial.replace("PrivateProfileStorage.isReadable(update.profile), PrivateProfileStorage.acceptsNewWork", "true", 1)
    elif args.unguarded_menu == "meeting":
        meeting = meeting.replace("PrivateProfileStorage.isReadable(update.profile), PrivateProfileStorage.acceptsNewWork", "true", 1)
    elif args.unguarded_menu == "conceal":
        observer = ""
    elif args.unguarded_menu == "start-error":
        menu_methods = menu_methods.replace("} catch {\n            guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork else { return }", "} catch {", 1)
    elif args.unguarded_menu == "queued-start":
        menu_methods = menu_methods.replace("Task { @MainActor in\n            guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork else { return }", "Task { @MainActor in", 1)
    generated = "import Foundation\nimport CoreFoundation\nimport Combine\n" + buffer + "\n@MainActor\n" + schedule + "\n" + r'''
@MainActor protocol AccountSessionLifecycle: AnyObject {
    var isAccountIsolationReady: Bool { get }
    func transition(from: AccountContext?, to: AccountContext?, generation: UUID) async throws
}
@MainActor final class PrivateProfileMeetingStore {
    static let shared = PrivateProfileMeetingStore()
    func finishProfileTransition() async {}
}
@MainActor final class MenuBarDouble {
    var flushes = 0, processing = 0, reservations = 0
    func flushDeferredStoppedRecordingState() { flushes += 1 }
    func setProcessing(_ value: Bool) { if value { processing += 1 } }
    func reserveProcessingOverlay() { reservations += 1 }
}
@MainActor final class ASRDouble {
    var isFinalTranscriptionReady = true
    var isRunning = true
}
@MainActor final class NotchOverlayManager {
    struct Event { let profile: PrivateProfileSnapshot; let text: String }
    static let shared = NotchOverlayManager()
    var events: [Event] = []
    var hides = 0
    var shouldShowOrTrackLivePreviewText = true
    func hideImmediately() { hides += 1 }
    func updateTranscriptionText(_ text: String) {
        // Same current-scope-only admission as the production Notch entry point.
        guard PrivateProfileStorage.current.isReadable else { return }
        events.append(.init(profile: PrivateProfileStorage.current, text: text))
    }
}
@MainActor final class DebugLogger {
    static let shared = DebugLogger()
    @TaskLocal static var pipelineID: String?
    var information: [String] = []
    func debug(_ text: String, source: String) {}
    func error(_ text: String, source: String) {}
    func info(_ text: String, source: String) { information.append(text) }
}
@MainActor final class ContentFeedbackProbe {
    static let aiProcessingStatusDelayNanoseconds: UInt64 = 1_000_000
    let privateOutputOperations = PrivateProfileOperationOwner()
    let menuBarManager = MenuBarDouble()
    let asr = ASRDouble()
    var overlayLifecycleID: UInt64 = 7
    var cancelledOutputLifecycleID: UInt64?
    var hides = 0
    func hideOverlayAsync(reason: String) { hides += 1 }
    func appBench(_ text: String) {}
''' + callbacks + "\n}\n" + r'''
typealias MeetingSessionID = UUID
enum MeetingProcessingStage: Equatable { case synthetic }
struct MeetingSessionFailure: Equatable { let message: String }
''' + declaration(coordinator, "enum MeetingCoordinatorState:") + "\n" + declaration(meeting_models, "nonisolated struct MeetingProfileOwnership:") + r'''
struct MeetingSession {
    struct Application { let displayName: String }
    var capturedApplication: Application?
    var captureSourceName: String { capturedApplication?.displayName ?? "Synthetic source" }
    var startedAt: Date?
    var requiresEncryptedPersistence: Bool? = nil
    var profileOwnership: MeetingProfileOwnership? = nil
''' + declaration(meeting_models, "    var isLocalContentConcealed:") + r'''
}
@MainActor final class MeetingSessionCoordinator {
    @Published var state: MeetingCoordinatorState = .idle
    @Published var activeSession: MeetingSession?
    @Published var latestCompletedSession: MeetingSession?
    var stops = 0
    var starts = 0
    var configurationOwners: [String] = []
    var configurationLanguages: [String?] = []
    var captureGate: MenuStartGate?
    var captureWasCancelled = false
    var canStartNewRecording = true
    @Published var waitingProcessing: Set<UUID> = []
    @Published var isPauseRequested = false
    var isPaused: Bool { self.isPauseRequested }
    func stopAndTranscribe() async throws { stops += 1 }
    func startRecording(configuration: MeetingCaptureConfiguration) async throws {
        starts += 1; configurationOwners.append(configuration.owner); configurationLanguages.append(configuration.languageCode)
        await captureGate?.hold()
        captureWasCancelled = Task.isCancelled
    }
}
@MainActor final class MeetingRecordingSourcePromptController {
    static let shared = MeetingRecordingSourcePromptController()
    var shortcutRequests = 0
    func handleShortcut() { shortcutRequests += 1 }
}
@MainActor final class ASRService {
    @Published var partialTranscription = ""
    var isRunning = false
}
@MainActor final class AppServices {
    static let shared = AppServices()
    let meetingSessionCoordinator = MeetingSessionCoordinator()
    var meetingAutomaticTarget: MeetingAutoDetector.ResolvedTarget?
    var starts: Int { meetingSessionCoordinator.starts }
    static func menuBarMeetingConfiguration(defaults: MeetingRecordingDefaults, target: MeetingAutoDetector.ResolvedTarget?,
        microphones: MeetingMicrophoneCatalogSnapshot, applications: [MeetingApplicationIdentity], preferredInputUID: String?) throws -> MeetingCaptureConfiguration {
        MeetingCaptureConfiguration(owner: defaults.owner, languageCode: defaults.languageCode)
    }
''' + service_start + r'''
}
enum MeetingCaptureMode { case onlineCall, inRoom }
enum MeetingApplicationAudioScope { case selectedApplication, systemAudio }
struct MeetingRecordingDefaults {
    var mode: MeetingCaptureMode = .onlineCall
    var effectiveApplicationAudioScope: MeetingApplicationAudioScope = .selectedApplication
    var usesAutomaticApplication = false
    var owner = "synthetic"
    var languageCode: String?
    var isConfigured = false
    var applicationBundleIdentifier: String?
    var applicationDisplayName: String?
    var applicationCapturesAllInstances: Bool?
''' + recent_application + r'''
}
struct MeetingCaptureConfiguration: Sendable { let owner: String; var languageCode: String? }
// The meeting window's language policy (saved language, else the selected model's default).
@MainActor struct MeetingTranscriptionSetupDraft {
    let languageCode: String
    init(settings: SettingsStore) { self.languageCode = settings.meetingRecordingDefaults.languageCode ?? settings.selectedModelDefaultLanguage }
}
@MainActor final class UnownedDiscoveryDouble {
    func perform<Value: Sendable>(_ operation: @escaping @MainActor () async throws -> Value) async throws -> Value { try await operation() }
}
struct MeetingMicrophoneCatalogSnapshot {}
struct MeetingApplicationIdentity { var bundleIdentifier: String; var displayName: String; var capturesAllInstances: Bool? }
enum MeetingAutoDetector { struct ResolvedTarget: Equatable { let bundleIdentifier: String } }
enum MeetingCaptureError: Error { case applicationNotSelected, applicationUnavailable(String) }
enum MeetingCoordinatorError: Error { case featureDisabled }
@MainActor final class SettingsStore {
    static let shared = SettingsStore()
    var fluidMeetEnabled = true
    var showPasteCheckAlerts = true
    var meetingRecordingDefaults = MeetingRecordingDefaults()
    var selectedModelDefaultLanguage = "ru"
    var meetingRecentApplication: MeetingApplicationIdentity?
    var preferredInputDeviceUID: String?
    // The production method (112) freezes storage and speaker policy into the configuration; this feedback
    // probe only needs the menu-start path to hand the resolved configuration through unchanged.
    func applyingMeetingRecordingPreferences(to configuration: MeetingCaptureConfiguration) -> MeetingCaptureConfiguration {
        configuration
    }
}
@MainActor enum MeetingCaptureSourceCatalog {
    static var microphoneGate: MenuStartGate?
    static var applicationGate: MenuStartGate?
    static var microphoneReads = 0, applicationReads = 0
    static func microphoneSnapshot() async -> MeetingMicrophoneCatalogSnapshot {
        microphoneReads += 1
        await microphoneGate?.hold()
        return .init()
    }
    static func availableApplications() async throws -> [MeetingApplicationIdentity] {
        applicationReads += 1
        await applicationGate?.hold()
        return []
    }
}
@MainActor enum NotchContentState {
    static let shared = State()
    final class State {
        var text = ""
        func updateTranscription(_ text: String) { self.text = text }
    }
}
nonisolated enum AppLocalization {
    static func format(_ source: String, _ arguments: CVarArg...) -> String { String(format: source, arguments: arguments) }
}
@MainActor enum AccessibilityNotification {
    struct Announcement {
        let text: String
        init(_ text: String) { self.text = text }
        @MainActor func post() { AccessibilityNotification.announcements.append(text) }
    }
    static var announcements: [String] = []
}
@MainActor final class MenuBarFeedbackProbe {
''' + menu_types + r'''
    final class MenuItemDouble { var title = "SECRET cached item title"; var toolTip: String? = "SECRET cached tooltip" }
    var meetingStatusMenuItem: MenuItemDouble? = MenuItemDouble()
    weak var asrService: ASRService?
    weak var meetingCoordinator: MeetingSessionCoordinator?
    var cancellables = Set<AnyCancellable>()
    var meetingCancellables = Set<AnyCancellable>()
    var meetingMenuPresentation = MeetingMenuPresentation()
    var meetingStartRequested = false, meetingStopRequested = false
    var meetingStartError: String?
    var stopMeetingRecordingHandler: (() -> Void)?
    var isProcessingActive = false, overlayVisible = false
    let pasteRecoveryInbox = PasteRecoveryInbox()
    var pasteRecoveryProfile: PrivateProfileSnapshot?
    var pasteRecoveryExpiryTask: Task<Void, Never>?
    var hasDeferredStopMenuRefresh = false, hasDeferredStoppedRecordingState = false
    // Only ownership clearing is observed here; dictionary request validity has its own probe.
    var pendingDictionaryWordTrainingRequest: UUID?
    var dictionaryWordTrainingRequestID: UUID?
    var dictionaryWordTrainingExpiry: Task<Void, Never>?
    var menuUpdates = 0, iconUpdates = 0, pendingCancellations = 0
    var presentations: [MeetingMenuPresentation] = []
    init() {
''' + observer + "\n" + paste_observer + r'''
    }
    func configure(asrService: ASRService) {
        self.asrService = asrService
''' + partial + r'''
    }
''' + meeting + "\n" + menu_methods + "\n" + paste_presentation + r'''
    func cancelPendingProcessingCompletionOperations() { pendingCancellations += 1 }
    func updateMenuBarIcon() { iconUpdates += 1 }
    func updateMenu() { menuUpdates += 1; presentations.append(meetingMenuPresentation) }
    func updateMeetingMenuItemsText() { menuUpdates += 1; presentations.append(meetingMenuPresentation) }
    func announceMeetingActivity(_ presentation: MeetingMenuPresentation) {}
    static func interruptionStatus(for session: MeetingSession?) -> String { "interrupted" }
    static func failureStatus(for session: MeetingSession?, failure: MeetingSessionFailure) -> String { failure.message }
}
@MainActor final class DeliveryFailureOverlayController {
    enum Kind { case pasteNotLanded, pasteUnverified }
    struct Card { let profile: PrivateProfileSnapshot; let text: String }
    static let shared = DeliveryFailureOverlayController()
    var cards: [Card] = []
    func show(kind: Kind, transcript: String) { cards.append(.init(profile: PrivateProfileStorage.current, text: transcript)) }
}
nonisolated final class NSRunningApplication: @unchecked Sendable {
    let bundleIdentifier: String? = "synthetic.verifier.app"
    init?(processIdentifier: Int32) {}
}
nonisolated enum PasteVerifier {
    struct Snapshot: Sendable { let pid: Int32; let summary: String }
    enum Verdict: Sendable { case confirmed, notLanded, unknown(reason: String); var logDescription: String { "synthetic verdict" } }
    static let totalDecisionDelay: TimeInterval = 0
    nonisolated(unsafe) static var gate: PasteVerificationGate?
    static func verify(before: Snapshot, pastedText: String) async -> Verdict {
        guard !Task.isCancelled else { return .unknown(reason: "cancelled") }
        await gate?.hold()
        guard !Task.isCancelled else { return .unknown(reason: "cancelled") }
        await gate?.recordFocusRead(profile: PrivateProfileStorage.current)
        return .notLanded
    }
    static func userActedAfterPaste(secondsSinceLastInput: Double, secondsSincePaste: Double) -> Bool { false }
    static func secondsSinceLastUserInput() -> Double { 10 }
}
extension Notification.Name { static let fluidPasteRecoveryAvailable = Notification.Name("SyntheticPasteRecovery") }
''' + recovery_policy + r'''
@MainActor final class TypingService {
''' + verifier + r'''
    func verifyPasteForTest(_ text: String, before: PasteVerifier.Snapshot, profile: PrivateProfileSnapshot,
        verificationID: UInt64, postedAt: TimeInterval, isOutputValid: @escaping @MainActor () -> Bool) -> Task<Void, Never>? {
        let verifiesLanding = true
''' + evidence_closure + r'''
        return self.verifyPasteLanded(text, before: before, profile: profile, verificationID: verificationID,
                                      postedAt: postedAt, isOutputValid: isOutputValid, evidence: evidence)
    }
}
''' + "\nnonisolated enum ActualPasteVerifierProbe {\n" + real_readback + "\n" + real_verify_body + r'''
''' + real_timing + r'''
    static func capture() -> Snapshot? { PasteReadbackDouble.shared.capture() }
}
nonisolated final class PasteReadbackDouble: @unchecked Sendable {
    static let shared = PasteReadbackDouble()
    private let lock = NSLock()
    private var snapshots: [ActualPasteVerifierProbe.Snapshot] = []
    private var reads = 0
    func reset(_ snapshots: [ActualPasteVerifierProbe.Snapshot]) {
        lock.lock(); defer { lock.unlock() }; self.snapshots = snapshots; reads = 0
    }
    var readCount: Int { lock.lock(); defer { lock.unlock() }; return reads }
    func capture() -> ActualPasteVerifierProbe.Snapshot? {
        lock.lock(); defer { lock.unlock() }
        reads += 1
        return snapshots.isEmpty ? nil : snapshots.removeFirst()
    }
}
''' + (ROOT / "Tests/PrivateCaptureFeedbackTests.swift").read_text()
    with tempfile.TemporaryDirectory(prefix="pichi-private-capture-feedback-") as directory:
        temporary = Path(directory)
        subprocess.run(["python3", "-S", "Tests/Support/write_private_profile_standalone_types.py",
                        str(temporary / "ProfileTypes.swift"), "--synthetic-brand"], cwd=ROOT, check=True)
        (temporary / "FeedbackTests.swift").write_text(generated)
        for label, flags in [("default", []), ("main-actor", ["-default-isolation", "MainActor"])]:
            executable = temporary / label
            subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-swift-version", "5", *flags,
                            "-module-cache-path", str(temporary / "ModuleCache"),
                            str(temporary / "ProfileTypes.swift"), "Sources/Fluid/Account/PrivateProfileStorage.swift",
                            "Sources/Fluid/Account/PrivateProfileOperationOwner.swift", "Sources/Fluid/Account/PrivateProfileService.swift",
                            str(temporary / "FeedbackTests.swift"),
                            "-o", str(executable)], cwd=ROOT, check=True)
            subprocess.run([str(executable)], cwd=ROOT, check=True, timeout=20,
                           env={**os.environ, "PICHI_FEEDBACK_PROFILE_ROOT": str(temporary / ("profiles-" + label))})
    if not args.baseline_ref:
        subprocess.run(["xcrun", "swiftc", "-frontend", "-parse", source_path,
                        "Sources/Fluid/Services/MenuBarManager.swift",
                        "Sources/Fluid/Services/TypingService.swift", "Sources/Fluid/Services/PasteVerifier.swift",
                        "Sources/Fluid/Services/AppServices+MeetingMenuBar.swift"], cwd=ROOT, check=True)
    print("Private capture feedback and menu: 7 source-guard checks passed; actual-buffer, callback and selector regression passed in both isolation modes")


if __name__ == "__main__":
    main()
