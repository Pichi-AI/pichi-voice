#!/usr/bin/env python3
"""Exercise the production meeting picker with in-memory settings and no capture."""
import os
from pathlib import Path
import subprocess
import tempfile
from Standalone.ProbeContractDependencies import declaration, meeting_metadata, parakeet_metadata, speech_model_cases, communication_metadata

from swift_source import declaration

ROOT = Path(__file__).resolve().parents[1]


def main():
    developer = os.environ.get('DEVELOPER_DIR') or subprocess.check_output(['xcode-select', '-p'], text=True).strip()
    if not (Path(developer) / 'Platforms/MacOSX.platform').is_dir():
        raise SystemExit('A full Xcode is required.')
    ui = (ROOT / 'Sources/Fluid/UI/MeetingRecordingSourcePrompt.swift').read_text()
    snapshot = declaration(ui, 'nonisolated struct MeetingRecordingSourceSnapshot:')
    snapshot = snapshot.replace(declaration(snapshot, 'func configuration('), '')
    controller = declaration(ui, 'final class MeetingRecordingSourcePromptController:')
    for marker, replacement in [
        ('private static func loadSnapshot(', 'private static func loadSnapshot(foreground: MeetingApplicationIdentity?) async throws -> MeetingRecordingSourceSnapshot { fatalError("Inject a loader") }'),
        ('private func showPanel()', 'private func showPanel() -> Bool { false }'),
    ]:
        controller = controller.replace(declaration(controller, marker), replacement)
    start = controller.index('static func startSnapshot(')
    body = controller.index(') async throws {', start)
    starter = controller[start:body] + declaration(controller[body:], ') async throws {')
    controller = controller.replace(starter, 'static func startSnapshot(_ snapshot: MeetingRecordingSourceSnapshot, log: (String) -> Void = { _ in }) async throws { fatalError("Inject a starter") }')
    models = (ROOT / 'Sources/Fluid/Services/Meeting/MeetingModels.swift').read_text()
    source = (ROOT / 'Sources/Fluid/Services/Meeting/MeetingRecordingSource.swift').read_text()
    swift = '''import AppKit
import Combine
import SwiftUI
struct MicOption { var id: String { identity.captureDeviceID }; let identity: MeetingMicrophoneIdentity }
enum MeetingCaptureError: Error { case applicationNotSelected, applicationUnavailable(String), applicationAmbiguous(String), microphoneUnavailable }
extension Notification.Name { static let settingsBackupDidRestore = Notification.Name("ProbeBackupDidRestore") }
enum MeetingAutoDetector { struct ResolvedTarget { var bundleIdentifier: String; var pid: Int32; var windowID: UInt32? } }
@MainActor final class SettingsStore {
    static let shared = SettingsStore()
    let suite = SyntheticPreferences.suiteName("pickerShared")
    lazy var defaults = UserDefaults(suiteName: suite)!
    enum Keys { static let meetingRecentApplication = "MeetingRecentApplication"; static let meetingRecordingDefaults = "MeetingRecordingDefaults" }
    // PRODUCTION_PREFERENCES
    var meetingAudioRetentionPolicy = 7
    var selectedSpeechModel = SpeechModel.gigaam
    SPEECH_MODEL_CASES
    var fluidMeetEnabled = true
    var meetingAutoDetectEnabled = true
    var meetingAutoDetectBrowserEnabled = true
    var meetingFollowCallMicrophone = true
    var preferredInputDeviceUID: String?
    var meetingUseCallSpeakerNames = false
    var meetingCallOwnNames = ""
}
class MeetingFloatingCaptionsPanel: NSPanel {}
'''
    preferences = (ROOT / 'Sources/Fluid/Persistence/SettingsStore.swift').read_text()
    preference_declarations = '\n'.join(declaration(preferences, marker) for marker in [
        'var meetingRecentApplication:', 'var meetingRecordingDefaults:', 'func saveMeetingRecordingSource('
    ])
    swift = swift.replace('// PRODUCTION_PREFERENCES', preference_declarations).replace('SPEECH_MODEL_CASES', speech_model_cases())
    swift += declaration((ROOT / 'Sources/Fluid/Persistence/SettingsStore+MeetingRecordingPreferences.swift').read_text(), 'extension Notification.Name {') + '\n'
    swift += declaration((ROOT / 'Sources/Fluid/Services/Meeting/MeetingCaptureControlling.swift').read_text(), 'nonisolated struct MeetingMicrophoneCatalogSnapshot:') + '\n'
    swift += declaration((ROOT / 'Sources/Fluid/Services/Meeting/MeetingInstalledCallApplications.swift').read_text(), 'nonisolated struct MeetingInstalledCallApplication:') + '\n'
    swift += declaration((ROOT / 'Sources/Fluid/Services/Meeting/MeetingInstalledCallApplications.swift').read_text(), 'nonisolated struct MeetingApplicationIcon:') + '\n'
    for marker in ['nonisolated enum MeetingCaptureMode:', 'nonisolated enum MeetingMicrophoneRole:', 'nonisolated enum MeetingMicrophonePreselection',
                   'nonisolated enum MeetingApplicationAudioScope:', 'nonisolated enum MeetingAudioStorageMode:',
                   'nonisolated enum MeetingSpeakerProcessingMode:', 'nonisolated struct MeetingApplicationIdentity:',
                   'nonisolated struct MeetingVideoWindow:', 'nonisolated struct MeetingMicrophoneIdentity:', 'nonisolated struct MeetingRecordingDefaults:']:
        swift += declaration(models, marker) + '\n'
    swift += declaration((ROOT / "Sources/Fluid/Services/Meeting/MeetingAutoDetectSignals.swift").read_text(), "nonisolated struct WindowSnapshot:") + "\n"
    swift += parakeet_metadata() + meeting_metadata() + communication_metadata()
    swift += (ROOT / 'Sources/Fluid/Localization/AppLocalization.swift').read_text()

    swift += (ROOT / 'Sources/Fluid/Services/Meeting/MeetingAppRegistry.swift').read_text() + '\n'
    swift += source + '\n' + snapshot + '\n@MainActor\n' + controller
    page = (ROOT / 'Sources/Fluid/UI/MeetingTranscriptionView.swift').read_text()
    swift += '\n@MainActor\n' + declaration(page, 'struct MeetingTranscriptionSetupDraft:')
    projection = (ROOT / 'Sources/Fluid/UI/MeetingViewPrivateProjection.swift').read_text()
    swift += '\n@MainActor\n' + declaration(projection, 'final class MeetingViewPrivateProjection:')
    swift += '\nenum MeetingCaptureSourceCatalog {\n' + declaration((ROOT / 'Sources/Fluid/Services/Meeting/PichiMeetingCaptureExtensions.swift').read_text(), 'static func resolveRecordingApplication(') + '\n}\n'

    swift += '\n' + declaration(page, 'nonisolated struct MeetingApplicationOption:')
    swift += '\n@MainActor final class PageHarness {\n'
    swift += '''
    let privateState = MeetingViewPrivateProjection()
    var pendingSourceChoiceRefresh: Bool { get { privateState.pendingSourceChoiceRefresh } set { privateState.pendingSourceChoiceRefresh = newValue } }
    var canRefreshSetupAfterBackupRestore = true
    var setupDraft: MeetingTranscriptionSetupDraft { get { privateState.setupDraft } set { privateState.setupDraft = newValue } }
    var applications: [MeetingApplicationOption] = []
    var titles = 0
    var microphones = [MicOption(identity: .init(captureDeviceID: "custom-mic", displayName: "Custom Mic"))]
    var actionErrorMessage: String? { get { privateState.actionErrorMessage } set { privateState.actionErrorMessage = newValue } }
    func finishRestoredMeetingSettingsIfPending() -> Bool { false }
    let appServices = TargetServices()
    func regenerateDefaultTitleIfNeeded() { titles += 1 }
    func changed() { pendingSourceChoiceRefresh = true; applyPendingSourceChoiceRefresh() }
    func safe() { canRefreshSetupAfterBackupRestore = true; applyPendingSourceChoiceRefresh() }
    func discover(_ devices: [MeetingMicrophoneIdentity], system: String) {
        selectPreferredMicrophone(from: devices, systemDefaultUID: system)
    }
'''
    swift += declaration(page, 'private func selectPreferredMicrophone(') + '\n'
    swift += declaration(page, 'private func selectPreferredApplication(') + '\n'
    swift += declaration(page, 'private func applyPendingSourceChoiceRefresh()') + '\n'
    # Exercise the complete source/microphone persistence path; retention and editor state
    # are covered elsewhere and are unrelated to the source-write ordering regression.
    save = declaration(page, 'private func saveMeetingSettings()').split('        let previousRetentionPolicy')[0]
    swift += save.replace('private func', 'func', 1) + 'return true\n}\n}\n'
    preferences = (ROOT / 'Sources/Fluid/Persistence/SettingsStore.swift').read_text()
    swift += '\n@MainActor final class ChoicePreferences {\nlet defaults: UserDefaults\ninit(_ defaults: UserDefaults) { self.defaults = defaults }\nenum Keys { static let meetingRecentApplication = "MeetingRecentApplication"; static let meetingRecordingDefaults = "MeetingRecordingDefaults" }\n'
    swift += declaration(preferences, 'var meetingRecentApplication:') + '\n' + declaration(preferences, 'var meetingRecordingDefaults:') + '\n}\n'
    swift += '\n@MainActor final class MenuHarness {\n'
    swift += """
    let page: PageHarness
    init(_ page: PageHarness) { self.page = page }
    var draft: MeetingTranscriptionSetupDraft { get { page.setupDraft } set { page.setupDraft = newValue } }
    var resolvedApplication: MeetingApplicationOption? { page.applications.first { $0.id == draft.selectedApplicationID } }
    func choose(_ option: MeetingApplicationOption?) {
        draft.mode = .onlineCall
        if let option { draft.chooseApplication(option.identity) } else { draft.chooseSystemAudio() }
        persistSourceChoice()
    }
"""
    swift += declaration(page, 'private func persistSourceChoice()') + '\n}\n'
    swift += '\nfinal class EventCounter: @unchecked Sendable { var value = 0 }\n'
    swift += r'''
final class TargetServices { var meetingAutomaticTarget: MeetingAutoDetector.ResolvedTarget? }
@main struct Tests {
    @MainActor static func main() async throws {
        var checks = 0
        func check(_ value: Bool, _ message: String) { checks += 1; precondition(value, message) }
        let zoom = MeetingApplicationIdentity(bundleIdentifier: "zoom", processID: 1, displayName: "Zoom")
        let browser = MeetingApplicationIdentity(bundleIdentifier: "browser", processID: 2, displayName: "Browser")
        var available = [zoom, browser]
        var starts = 0
        var loadFails = false
        var delay = false
        func snapshot() -> MeetingRecordingSourceSnapshot {
            var defaults = MeetingRecordingDefaults.unconfigured
            defaults.mode = .onlineCall; defaults.applicationAudioScope = .selectedApplication
            return MeetingRecordingSourceSnapshot(defaults: defaults, applications: available,
                microphones: .init(identities: [.init(captureDeviceID: "mic", displayName: "Mic")], defaultCoreAudioUID: nil), selectedApplication: zoom, selectedMicrophoneID: "mic")
        }
        func picker() -> MeetingRecordingSourcePromptController {
            MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in
                if delay { try? await Task.sleep(nanoseconds: 30_000_000) }
                if loadFails { throw MeetingCaptureError.applicationNotSelected }
                return snapshot()
            }, start: { _ in starts += 1 })
        }
        func settle(_ controller: MeetingRecordingSourcePromptController) async throws {
            for _ in 0..<200 where controller.isLoading { try await Task.sleep(nanoseconds: 1_000_000) }
            check(!controller.isLoading, "bounded load completion")
        }
        let suite = SyntheticPreferences.suiteName("picker")
        let isolatedDefaults = UserDefaults(suiteName: suite)!
        defer { isolatedDefaults.removePersistentDomain(forName: suite) }
        let preferences = ChoicePreferences(isolatedDefaults)
        let events = EventCounter()
        let observer = NotificationCenter.default.addObserver(forName: .meetingRecordingSourceChoiceDidChange, object: nil, queue: nil) { _ in events.value += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        var choice = browser; choice.windowID = 7; choice.displayID = 9
        preferences.meetingRecentApplication = choice
        check(events.value == 1, "explicit preference change posts the narrow source event")
        check(preferences.meetingRecentApplication?.windowID == nil && preferences.meetingRecentApplication?.displayID == nil, "remembered app excludes stale window and display targets")
        preferences.meetingRecentApplication = choice
        check(events.value == 1, "identical pick does not broadcast or write again")
        check(isolatedDefaults.dictionaryRepresentation()["MeetingRecordingDefaults"] == nil, "last pick persistence cannot rewrite unrelated saved setup")
        preferences.meetingRecentApplication = nil
        check(events.value == 2 && preferences.meetingRecentApplication == nil, "Automatic clears remembered app and publishes source change")
        preferences.meetingRecentApplication = nil
        check(events.value == 2, "repeated clear is a no-op")
        var sourceDefaults = preferences.meetingRecordingDefaults
        sourceDefaults.mode = .onlineCall; sourceDefaults.applicationAudioScope = .systemAudio
        preferences.meetingRecordingDefaults = sourceDefaults
        check(events.value == 3, "Choosing Automatic notifies even when no recent app was stored")
        sourceDefaults.languageCode = "de"
        sourceDefaults.microphoneCaptureDeviceID = "other-mic"
        preferences.meetingRecordingDefaults = sourceDefaults
        check(events.value == 3, "Microphone and language changes do not broadcast a source choice")
        preferences.meetingRecordingDefaults = sourceDefaults
        check(events.value == 3, "Repeated source defaults do not broadcast")
        let settings = SettingsStore.shared
        defer { settings.defaults.removePersistentDomain(forName: settings.suite) }
        var oldDefaults = MeetingRecordingDefaults.unconfigured
        oldDefaults.mode = .onlineCall; oldDefaults.applicationAudioScope = .selectedApplication
        oldDefaults.isConfigured = true
        oldDefaults.applicationBundleIdentifier = "com.openai.codex"
        oldDefaults.applicationDisplayName = "ChatGPT"
        oldDefaults.languageCode = "fr"
        settings.meetingRecordingDefaults = oldDefaults
        let safari = MeetingApplicationIdentity(bundleIdentifier: "com.apple.Safari", processID: 30, displayName: "Safari")
        settings.meetingRecentApplication = safari
        let initialDraft = MeetingTranscriptionSetupDraft(settings: settings)
        check(initialDraft.selectedApplicationBundleIdentifier == safari.bundleIdentifier && !initialDraft.usesAutomaticApplication, "page restores Safari last pick instead of stale ChatGPT default")
        check(initialDraft.languageCode == "fr" && settings.meetingRecordingDefaults == oldDefaults, "resolving last pick preserves language and does not write defaults")
        let page = PageHarness()
        page.applications = [.init(identity: safari), .init(identity: zoom)]
        page.setupDraft.selectedMicrophoneID = "custom-mic"
        page.setupDraft.title = "My custom title"; page.setupDraft.titleWasEdited = true
        page.changed()
        check(page.setupDraft.selectedApplicationID == MeetingApplicationOption(identity: safari).id, "choice event updates cached page app")
        check(page.setupDraft.selectedMicrophoneID == "custom-mic" && page.setupDraft.title == "My custom title", "choice event preserves microphone and edited title")
        page.canRefreshSetupAfterBackupRestore = false
        settings.meetingRecentApplication = zoom; page.changed()
        check(page.pendingSourceChoiceRefresh && page.setupDraft.selectedApplicationID == MeetingApplicationOption(identity: safari).id, "active capture defers app change")
        settings.meetingRecentApplication = browser; page.changed()
        page.safe()
        check(!page.pendingSourceChoiceRefresh && !page.applications.contains(where: { $0.id == page.setupDraft.selectedApplicationID }), "safe point uses latest pick and cannot substitute missing app")
        check(page.setupDraft.selectedApplicationBundleIdentifier == browser.bundleIdentifier, "missing app retains its identity")
        let duplicate = MeetingApplicationIdentity(bundleIdentifier: browser.bundleIdentifier, processID: 22, displayName: "Browser")
        page.applications = [.init(identity: browser), .init(identity: duplicate)]
        settings.meetingRecentApplication = duplicate; page.changed()
        check(page.setupDraft.selectedApplicationID == MeetingApplicationOption(identity: duplicate).id, "same-app processes restore the exact explicit process choice")
        let titles = page.titles; page.safe()
        check(page.titles == titles, "completed source refresh cannot replay")
        // Wire the real synchronous preference publisher back to the bound page, then use
        // the production menu save. Separate setter and refresh tests miss reentrant writes.
        page.applications = [.init(identity: zoom), .init(identity: browser)]
        page.changed()
        let sourceEvents = EventCounter()
        let subscription = NotificationCenter.default.publisher(for: .meetingRecordingSourceChoiceDidChange).sink { _ in
            sourceEvents.value += 1
            let saved = settings.meetingRecordingDefaults
            check(saved.applicationBundleIdentifier == settings.meetingRecentApplication?.bundleIdentifier, "observer always sees a complete source choice")
            page.changed()
        }
        let menu = MenuHarness(page)
        for option in [page.applications[0], page.applications[1], page.applications[0], page.applications[1]] {
            let before = sourceEvents.value
            menu.choose(option)
            check(sourceEvents.value == before + 1, "one source event per app change")
            check(page.setupDraft.selectedApplicationID == option.id, "synchronous refresh keeps the newly picked app")
            check(settings.meetingRecentApplication?.bundleIdentifier == option.identity.bundleIdentifier, "last picked app matches the user's choice")
            check(settings.meetingRecordingDefaults.applicationBundleIdentifier == option.identity.bundleIdentifier, "default matches last pick")
        }
        let sameCount = sourceEvents.value
        menu.choose(page.applications[1])
        check(sourceEvents.value == sameCount, "reselecting the same source does not notify")
        menu.choose(nil)
        check(page.setupDraft.applicationAudioScope == .systemAudio && settings.meetingRecentApplication == nil, "Automatic clears both app preferences before refreshing")
        check(page.setupDraft.selectedMicrophoneID == "custom-mic" && page.setupDraft.languageCode == "fr" && page.setupDraft.title == "My custom title", "source switching preserves microphone language and custom title")
        page.canRefreshSetupAfterBackupRestore = false
        menu.choose(page.applications[0]); menu.choose(page.applications[1])
        check(page.pendingSourceChoiceRefresh, "busy page defers source refresh")
        page.safe()
        check(page.setupDraft.selectedApplicationID == page.applications[1].id, "deferred refresh keeps latest complete choice")
        // Keep the settings editor on Browser while another control selects Automatic. Saving its
        // microphone/language must not restore the stale Browser source.
        page.canRefreshSetupAfterBackupRestore = false
        page.setupDraft.applicationSelectionWasEdited = false
        var automaticDefaults = settings.meetingRecordingDefaults
        automaticDefaults.mode = .onlineCall; automaticDefaults.applicationAudioScope = .systemAudio
        automaticDefaults.applicationBundleIdentifier = nil; automaticDefaults.applicationDisplayName = nil
        settings.saveMeetingRecordingSource(automaticDefaults, recentApplication: nil)
        let beforeSettingsSave = sourceEvents.value
        check(page.saveMeetingSettings(), "settings save accepts the microphone and language")
        check(settings.meetingRecordingDefaults.effectiveApplicationAudioScope == .systemAudio && settings.meetingRecentApplication == nil, "unmodified source cannot overwrite a newer Automatic choice")
        check(sourceEvents.value == beforeSettingsSave, "microphone and language save emits no source event")
        check(settings.meetingRecordingDefaults.microphoneCaptureDeviceID == "custom-mic" && settings.meetingRecordingDefaults.languageCode == "fr", "settings save applies the requested microphone and language")
        let pagePrompt = MeetingRecordingSourcePromptController.shared
        let system = MeetingMicrophoneIdentity(captureDeviceID: "system", coreAudioUID: "system", displayName: "Built-in")
        let picked = page.microphones[0].identity
        check(pagePrompt.pageMicrophone == nil, "a preselected device is not an explicit choice")
        page.setupDraft.chooseMicrophone(picked)
        check(page.saveMeetingSettings(), "an edited input can be saved")
        let recordingPage = PageHarness()
        recordingPage.discover([system, picked], system: "system")
        check(recordingPage.setupDraft.selectedMicrophoneID == picked.captureDeviceID, "separate page honors the explicit save")
        recordingPage.discover([system], system: "system")
        check(recordingPage.setupDraft.selectedMicrophoneID == nil, "an unavailable explicit input blocks automatic fallback")
        recordingPage.discover([system, picked], system: "system")
        var admitted = false
        try await pagePrompt.startFromPage(pagePrompt.pageMicrophone, microphone: picked, available: { [system, picked] }) { admitted = true }
        check(admitted && pagePrompt.pageMicrophone == nil, "a successful start consumes the explicit pick")
        let nextPage = PageHarness()
        nextPage.discover([system, picked], system: "system")
        check(nextPage.setupDraft.selectedMicrophoneID == system.captureDeviceID, "the next setup uses the current system default")
        page.setupDraft.applicationSelectionWasEdited = true
        check(page.saveMeetingSettings(), "settings save accepts the explicit source")
        check(settings.meetingRecordingDefaults.applicationBundleIdentifier == browser.bundleIdentifier && settings.meetingRecentApplication?.bundleIdentifier == browser.bundleIdentifier, "explicit source edit wins as one complete choice")
        page.safe()
        subscription.cancel()
        settings.meetingRecordingDefaults = .unconfigured; settings.meetingRecentApplication = nil
        page.changed()
        check(page.setupDraft.applicationAudioScope == .systemAudio && page.setupDraft.selectedApplicationBundleIdentifier == nil, "explicit Automatic choice clears old app")
        var narrowDefaults = MeetingRecordingDefaults.unconfigured
        narrowDefaults.mode = .onlineCall; narrowDefaults.applicationAudioScope = .selectedApplication
        let arbitrary = MeetingApplicationIdentity(bundleIdentifier: "com.openai.codex", processID: 44, displayName: "ChatGPT")
        check(MeetingRecordingSourceSnapshot.suggestedApplication(defaults: narrowDefaults, target: nil, foreground: arbitrary, applications: [arbitrary]) == nil, "foreground ChatGPT is never an automatic suggestion")
        check(MeetingRecordingSourceSnapshot.suggestedApplication(defaults: narrowDefaults, target: nil, foreground: safari, applications: [safari]) == safari, "known meeting sources remain eligible as first-use suggestions")
        let manual = oldDefaults.preferringLastPickedApplication(arbitrary)
        check(MeetingRecordingSourceSnapshot.suggestedApplication(defaults: manual, target: nil, foreground: safari, applications: [arbitrary, safari])?.bundleIdentifier == arbitrary.bundleIdentifier, "explicit other-app choices still work")
        settings.meetingRecentApplication = nil
        let first = picker(); first.handleShortcut(foreground: browser); try await settle(first)
        check(first.snapshot?.selectedApplication == zoom, "first opening retains normal suggestion")
        check(settings.meetingRecentApplication == nil && starts == 0, "opening never writes recency or captures")
        first.selectApplication(browser); first.cancel()
        check(settings.meetingRecentApplication == browser, "explicit choice survives cancel")
        let second = picker(); second.handleShortcut(foreground: zoom); try await settle(second)
        check(second.snapshot?.selectedApplication == browser, "last pick wins over detected and foreground app")
        check(second.snapshot?.applicationLabel(browser) == "Browser (Last picked)", "clear last-picked label")
        second.refresh(); try await settle(second)
        check(second.snapshot?.selectedApplication == browser, "refresh retains explicit pick")
        second.selectSystemAudio(); second.refresh(); try await settle(second)
        check(second.snapshot?.defaults.effectiveApplicationAudioScope == .systemAudio && second.snapshot?.selectedApplication == nil, "refresh preserves all-computer choice")
        check(settings.meetingRecentApplication == nil, "Automatic clears remembered app")
        var appWideBrowser = browser; appWideBrowser.capturesAllInstances = true; appWideBrowser.processID = nil
        settings.meetingRecentApplication = appWideBrowser
        second.cancel()
        var restarted = browser; restarted.processID = 20
        available = [zoom, restarted]
        let relaunched = picker(); relaunched.handleShortcut(); try await settle(relaunched)
        check(relaunched.snapshot?.selectedApplication?.bundleIdentifier == restarted.bundleIdentifier, "relaunch resolves current PID")
        relaunched.confirm()
        for _ in 0..<200 where relaunched.isPresented { try await Task.sleep(nanoseconds: 1_000_000) }
        check(starts == 1 && settings.meetingRecentApplication == appWideBrowser, "recording does not rewrite explicit preference")
        available = [zoom]
        let missing = picker(); missing.handleShortcut(foreground: zoom); try await settle(missing)
        check(missing.snapshot?.selectedApplication == nil && !missing.canConfirm, "missing app cannot switch silently")
        check(missing.errorMessage?.contains("Browser") == true, "unavailable choice is named")
        missing.refresh(); try await settle(missing)
        check(missing.snapshot?.selectedApplication == nil, "refresh does not replace missing selection")
        missing.confirm(); check(starts == 1, "unavailable app cannot start capture"); missing.cancel()
        available = [zoom, restarted, .init(bundleIdentifier: "browser", processID: 21, displayName: "Browser")]
        let ambiguous = picker(); ambiguous.handleShortcut(); try await settle(ambiguous)
        check(ambiguous.canConfirm && ambiguous.snapshot?.selectedApplication?.capturesAllInstances == true, "duplicate copies resolve to an explicit all-instances app choice")
        ambiguous.cancel()
        loadFails = true
        let failed = picker(); failed.handleShortcut(); try await settle(failed)
        check(failed.snapshot == nil && failed.errorMessage != nil, "discovery failure has retryable visible state")
        failed.cancel(); loadFails = false
        delay = true
        let stale = picker(); stale.handleShortcut(); stale.cancel()
        try await Task.sleep(nanoseconds: 50_000_000)
        check(!stale.isPresented && stale.snapshot == nil && !stale.isLoading, "late loader cannot reopen cancelled picker")
        check(settings.meetingRecentApplication == appWideBrowser && starts == 1, "failures and stale loads never write preferences or capture")
        FileHandle.standardOutput.write(Data("PASS: \(checks) production meeting picker checks before native icon lookup\n".utf8))
        let finderRegistered = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder")
        FileHandle.standardOutput.write(Data("NATIVE SDK: Finder registry URL = \(finderRegistered?.path ?? "nil"); system Finder exists = \(FileManager.default.fileExists(atPath: "/System/Library/CoreServices/Finder.app"))\n".utf8))
        let icons = await MeetingApplicationIcon.snapshot(bundleIdentifiers: ["com.apple.finder", "com.apple.finder", "invalid.fluidvoice.missing-app"])
        let deduplicated = icons.count == 1 && icons["com.apple.finder"] != nil
        let nativeSize = icons["com.apple.finder"]?.image.size == NSSize(width: 16, height: 16)
        let emptyCatalog = await MeetingApplicationIcon.snapshot(bundleIdentifiers: []).isEmpty
        FileHandle.standardOutput.write(Data("NATIVE SDK controls: deduplication=\(deduplicated), size16=\(nativeSize), emptyCatalog=\(emptyCatalog)\n".utf8))
        check(deduplicated, "icons are deduplicated and missing apps use fallback")
        check(nativeSize, "icons use native menu size")
        check(emptyCatalog, "empty catalog has no icon work")
        print("PASS: \(checks) production meeting picker checks")
    }
}
'''
    with tempfile.TemporaryDirectory(prefix='fluidvoice-picker-') as directory:
        directory = Path(directory)
        file = directory / 'Tests.swift'
        profile = directory / 'ProfileTypes.swift'
        subprocess.run(['python3', 'Tests/Support/write_private_profile_standalone_types.py', str(profile), '--synthetic-brand'], cwd=ROOT, check=True)
        service = (ROOT / 'Sources/Fluid/Account/PrivateProfileService.swift').read_text()
        swift += '\n' + declaration(service, '@MainActor protocol PrivateProfileTransitionParticipant:') + '''
@MainActor final class PrivateProfileService {
    static let shared = PrivateProfileService()
    static let willConceal = Notification.Name("ProbeProfileWillConceal")
    var projectionRevision = UUID()
    var isPrivateDataVisible = true
    var isTransitioning = false
    func register(_ participant: any PrivateProfileTransitionParticipant) {}
}
typealias MeetingSessionID = UUID
struct MeetingSession { let id: UUID }
final class DebugLogger { static let shared = DebugLogger(); func warning(_ message: String, source: String) {} }
'''
        file.write_text(swift)
        binary = directory / 'tests'
        env = dict(os.environ, DEVELOPER_DIR=developer)
        observation = directory / 'PichiCallObservation.o'
        subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-emit-module', '-emit-object', '-module-name', 'PichiCallObservation',
                        '-emit-module-path', str(directory / 'PichiCallObservation.swiftmodule'),
                        str(ROOT / 'Vendor/PichiCallObservation/Sources/PichiCallObservation/CommunicationObservation.swift'),
                        '-o', str(observation)], check=True, env=env, timeout=60)
        subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-I', str(directory), str(observation), str(profile),
                        str(ROOT / 'Sources/Fluid/Account/PrivateProfileStorage.swift'),
                        str(ROOT / 'Tests/Support/SyntheticPreferences.swift'), str(file), '-o', str(binary)], check=True, env=env, timeout=90)
        subprocess.run(['python3', '-S', str(ROOT / 'Tests/Support/synthetic_preferences.py'),
                        '--namespace', 'SyntheticAudioScopePolicy.', '--timeout', '15', '--', str(binary)], check=True, env=env, timeout=60)


if __name__ == '__main__':
    main()
