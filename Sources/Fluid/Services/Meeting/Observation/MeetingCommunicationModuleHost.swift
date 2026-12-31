#if os(macOS)
import Foundation
import PichiCallObservation

/// Composition-only registration. Module implementations own platform names and selectors.
nonisolated struct MeetingCommunicationModuleRegistration: Sendable {
    typealias RenderedFactory = @Sendable (MeetingApplicationIdentity?, MeetingRenderedMicrophoneBinding?, MeetingCallSpeakerMonitor?, @escaping MeetingMicrophoneMuteMonitor.StatusHandler, @escaping MeetingMicrophoneMuteMonitor.Handler) -> any MeetingMicrophoneObservationPolling
    var module: any CommunicationObservationModule
    var renderedFactory: RenderedFactory? = nil
    var renderedBundleIdentifiers: [String] = []
    var allowsCallWindowVideo = false
    /// Turned on only after a trial in the real browser.
    var allowsCallPageVideo = false
    var callPageVideoBrowsers: [MeetingCallPageBrowser] = []
    /// The page stays open with the same address after the call and shows chats, so video needs its Leave button in place.
    var callPageEndsWithLeaveButton = false
    /// Stricter rules for video alone. In a browser they read the identifiers of the page itself.
    var callVideoModule: (any CommunicationObservationModule)?
    /// Title of the window that this program draws around a shared window or screen. Nil: video keeps to the call window.
    var sharingFrameTitle: String? = nil
    /// A native adapter can prove a connected local call when its toolbar is hidden.
    /// The host creates an attempt-local reader; it adds no polling loop or image capture.
    var nativeCallStatusFactory: (@Sendable () -> any MeetingRenderedAudioStatusObserving)? = nil
    var allowsLegacyURLDetection = false
    /// The same URL can span preview, waiting room, call and exit. Even when the
    /// tab reader supplies a URL, the detector must require explicit call controls.
    var requiresExplicitBrowserPhase = false
    /// The same for single hosts whose call addresses are not known.
    var explicitPhaseHosts: Set<String> = []
    var browserControlDepth = 16
    var nativeControlDepth = 12
    /// The app draws its windows as web pages, where a button has its page identifier only in AXDOMIdentifier.
    var readsNativeDOMIdentifiers = false
    /// Optional exact correspondence between a room page and its embedded call.
    var ownsEmbeddedCall: (@Sendable (String, String) -> Bool)? = nil
    var readsControlsNearLeaveButton = false
    struct Toolbar: Sendable {
        let root: String
        let localMicrophone: String
        let leave: String
        /// When set, proximity alone cannot identify the local section in a flattened AX tree.
        var requiredSectionClass: String? = nil
    }
    var toolbar: Toolbar?
    var speakerPage: MeetingCallSpeakerPageProfile? = nil
    var legacyWindowMatcher: (@Sendable (String?) -> Bool)? = nil
}

nonisolated struct MeetingCommunicationModuleSnapshot: Sendable {
    let registry: CommunicationModuleRegistry
    let registrations: [MeetingCommunicationModuleRegistration]
    var forCallVideo: Self {
        let registrations = self.registrations.map { registration in
            var registration = registration
            if let module = registration.callVideoModule { registration.module = module }
            return registration
        }
        return .init(registry: (try? .init(modules: registrations.map(\.module))) ?? .init(), registrations: registrations)
    }

    func registration(id: String) -> MeetingCommunicationModuleRegistration? {
        self.registrations.first { $0.module.descriptor.id == id }
    }
    func registration(host: String, path: String) -> MeetingCommunicationModuleRegistration? {
        let matches = self.registrations.filter { registration in
            let descriptor = registration.module.descriptor
            return descriptor.validation != .researchOnly && descriptor.urlRules.contains { $0.matches("https://" + host + path) }
        }
        return matches.count == 1 ? matches.first : nil
    }
    func recognizesCallURL(host: String, path: String) -> Bool {
        guard let registration = self.registration(host: host, path: path) else { return false }
        return !registration.requiresExplicitBrowserPhase && !registration.explicitPhaseHosts.contains(host.lowercased())
    }
    func resolve(_ snapshot: CommunicationObservationSnapshot) -> CommunicationModuleEvidence? {
        guard let evidence = self.registry.resolve(snapshot: snapshot) else { return nil }
        guard evidence.callState == .indeterminate,
              let registration = self.registration(id: evidence.moduleID),
              registration.module.descriptor.nativeBundleIdentifiers.contains(snapshot.bundleIdentifier),
              registration.module.descriptor.nativeWindowIdentifiers.isEmpty
                || registration.module.descriptor.nativeWindowIdentifiers.contains(snapshot.windowIdentifier ?? ""),
              let factory = registration.nativeCallStatusFactory else { return evidence }
        let phases = registration.module.descriptor.callRules
        let explicit = phases.connected + phases.prejoin + phases.ringing + phases.held + phases.ended
        // A supplementary source fills missing evidence, never a deliberate conflict result.
        guard !explicit.contains(where: { selector in snapshot.controls.contains(where: selector.matches) }) else { return evidence }
        let status = factory().sample(processID: snapshot.processID, boundWindowID: snapshot.windowID)
        guard status.callWindowID == snapshot.windowID, let state = status.state,
              state == .muted || state == .unmuted else { return evidence }
        return .init(moduleID: evidence.moduleID, callState: .inCall,
                     microphoneState: state == .muted ? .muted : .unmuted)
    }
}

/// A recording pins one immutable snapshot. Adding an adapter changes the composition here,
/// never the recorder, ASR coordinator, gate or scheduler.
nonisolated enum MeetingCommunicationModuleHost {
    static let snapshot: MeetingCommunicationModuleSnapshot = {
        let registrations = [ZoomCommunicationModule.registration, GoogleMeetCommunicationModule.registration,
            TeamsCommunicationModule.registration, WebexCommunicationModule.registration,
            SlackCommunicationModule.registration, TelegramCommunicationModule.registration,
            TelemostCommunicationModule.registration, KonturTalkCommunicationModule.registration,
            MTSLinkCommunicationModule.registration, VKTeamsCommunicationModule.registration,
            SaluteJazzCommunicationModule.registration, TrueConfCommunicationModule.registration,
            LinphoneCommunicationModule.registration].compactMap { $0 }
        // A malformed built-in profile is a programming error, caught by contract tests.
        // Keep the app available with only valid adapters rather than opening unvalidated rules.
        var registry = CommunicationModuleRegistry()
        var accepted: [MeetingCommunicationModuleRegistration] = []
        for registration in registrations {
            do { try registry.register(registration.module); accepted.append(registration) }
            catch { DebugLogger.shared.warning("Invalid communication module: \(registration.module.descriptor.id)", source: "MeetingCallObservation") }
        }
        return .init(registry: registry, registrations: accepted)
    }()

    static var observedKeyCodes: Set<Int64> {
        Set(self.snapshot.registry.modules.filter { $0.descriptor.validation != .researchOnly }
            .flatMap { $0.descriptor.pushToTalkChords }.prefix(32).map { Int64($0.keyCode) })
    }

    static func makeMicrophoneDriver(application: MeetingApplicationIdentity?, speakers: MeetingCallSpeakerMonitor? = nil,
        onStatus: @escaping MeetingMicrophoneMuteMonitor.StatusHandler,
        handler: @escaping MeetingMicrophoneMuteMonitor.Handler) -> any MeetingMicrophoneObservationPolling {
        let snapshot = self.snapshot
        if let application, application.processID != nil, application.capturesAllInstances != true,
           let direct = snapshot.registrations.first(where: { $0.module.descriptor.nativeBundleIdentifiers.contains(application.bundleIdentifier) }),
           let factory = direct.renderedFactory { return factory(application, nil, speakers, onStatus, handler) }
        return MeetingModuleMicrophoneObserver(application: application, snapshot: snapshot, speakers: speakers, onStatus: onStatus, handler: handler)
    }

    static func nativeModuleID(bundleIdentifier: String) -> String? {
        self.snapshot.registrations.first { $0.module.descriptor.nativeBundleIdentifiers.contains(bundleIdentifier) }?.module.descriptor.id
    }

    static func nativeTier(for bundleIdentifier: String) -> Bool? {
        let modules = self.snapshot.registry.candidates(bundleIdentifier: bundleIdentifier)
        if modules.contains(where: { $0.descriptor.nativeBundleIdentifiers.contains(bundleIdentifier) }) { return true }
        if modules.contains(where: { $0.descriptor.matchesBrowserBundleIdentifier(bundleIdentifier) }) { return false }
        return nil
    }

    static func matchesNativeWindow(_ window: WindowSnapshot, bundleIdentifier: String) -> Bool {
        let candidates = self.snapshot.registrations.filter { $0.module.descriptor.nativeBundleIdentifiers.contains(bundleIdentifier) }
        if let state = window.communicationCallState, state != .indeterminate { return state == .inCall || state == .onHold }
        return candidates.contains { $0.legacyWindowMatcher?(window.title) == true }
    }

    static func recognizesCallURL(host: String, path: String) -> Bool {
        self.snapshot.recognizesCallURL(host: host, path: path)
    }

    /// The display name of the module that recognizes a call address, for the detection prompt.
    static func serviceName(host: String, path: String) -> String? {
        self.snapshot.registration(host: host, path: path)?.module.descriptor.displayName
    }
}

nonisolated enum MeetingCommunicationProfiles {
    /// Every browser the parent registry reads call addresses from, plus browsers only Pichi supports.
    static let browsers = ["com.google.Chrome", "com.apple.Safari", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser", "net.imput.helium", "ru.yandex.desktop.yandex-browser"]
    static func button(_ labels: [String], id: String? = nil) -> CommunicationControlSelector {
        .init(identifier: id, labels: labels, allowsShortcutSuffix: true)
    }
    static func registration(_ descriptor: CommunicationModuleDescriptor,
        renderedFactory: MeetingCommunicationModuleRegistration.RenderedFactory? = nil,
        nativeCallStatusFactory: (@Sendable () -> any MeetingRenderedAudioStatusObserving)? = nil,
        legacyWindowMatcher: (@Sendable (String?) -> Bool)? = nil,
        renderedBundleIdentifiers: [String]? = nil, allowsLegacyURLDetection: Bool = false,
        allowsCallWindowVideo: Bool = false, sharingFrameTitle: String? = nil) -> MeetingCommunicationModuleRegistration? {
        do { return .init(module: try SemanticCommunicationModule(descriptor: descriptor),
                          renderedFactory: renderedFactory, renderedBundleIdentifiers: renderedBundleIdentifiers ?? descriptor.nativeBundleIdentifiers,
                          allowsCallWindowVideo: allowsCallWindowVideo, sharingFrameTitle: sharingFrameTitle,
                          nativeCallStatusFactory: nativeCallStatusFactory, allowsLegacyURLDetection: allowsLegacyURLDetection, legacyWindowMatcher: legacyWindowMatcher) }
        catch {
            DebugLogger.shared.warning("Invalid communication module: \(descriptor.id)", source: "MeetingCallObservation")
            return nil
        }
    }
    static func descriptor(id: String, name: String, native: [String] = [], hosts: [String] = [],
        connected: [String], allowsConnectedPopUp: Bool = false, muted: [String], unmuted: [String], ringing: [String] = [], held: [String] = [], prejoin: [String] = [],
        chords: [CommunicationPushToTalkChord] = [], validation: CommunicationModuleValidation = .contractTested, allowsSubdomains: Bool = false,
        nativeWindowIdentifiers: [String] = []) -> CommunicationModuleDescriptor {
        let callButtons = connected.map { self.button([$0]) }
        let callPopUps = allowsConnectedPopUp ? [
            CommunicationControlSelector(role: "AXPopUpButton", labels: connected, allowsShortcutSuffix: true)
        ] : []
        return .init(id: id, displayName: name, nativeBundleIdentifiers: native,
            browserBundleIdentifiers: hosts.isEmpty ? [] : self.browsers,
            urlRules: hosts.map { .init(host: $0, allowsSubdomains: allowsSubdomains, excludedPathPrefixes: ["/login", "/signin", "/settings"]) },
            validation: validation,
            callRules: .init(connected: callButtons + callPopUps,
                ended: ["Rejoin", "Вернуться в звонок", "Присоединиться снова"].map { self.button([$0]) },
                ringing: ringing.map { self.button([$0]) }, held: held.map { self.button([$0]) }, prejoin: prejoin.map { self.button([$0]) }),
            microphoneRules: .init(muted: muted.map { self.button([$0]) }, unmuted: unmuted.map { self.button([$0]) }),
            pushToTalkChords: chords, nativeWindowIdentifiers: nativeWindowIdentifiers)
    }
}
#endif
