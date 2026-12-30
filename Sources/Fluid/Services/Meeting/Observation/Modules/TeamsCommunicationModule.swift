#if os(macOS)
import PichiCallObservation

nonisolated enum TeamsCommunicationModule {
    static var registration: MeetingCommunicationModuleRegistration? {
        let enterprise = MeetingCommunicationProfiles.descriptor(id: "microsoft-teams", name: "Microsoft Teams",
            native: ["com.microsoft.teams2", "com.microsoft.teams"], hosts: ["teams.microsoft.com", "teams.cloud.microsoft"],
            connected: ["Leave", "Leave call", "Hang up", "Покинуть", "Завершить звонок"],
            muted: ["Unmute mic", "Unmute microphone", "Включить микрофон"],
            unmuted: ["Mute mic", "Mute microphone", "Отключить микрофон", "Выключить микрофон"],
            ringing: ["Accept call", "Answer call", "Ответить"], held: ["Resume", "Resume call", "Возобновить"],
            chords: [.init(modifiers: [.option])])
        // Observed in a real teams.live.com solo call, 2026-11-06. Consumer prejoin switches
        // are distinct from the in-call buttons; generated prejoin switch IDs are not stable.
        let consumer = CommunicationModuleDescriptor(id: enterprise.id, displayName: enterprise.displayName,
            browserBundleIdentifiers: MeetingCommunicationProfiles.browsers, urlRules: [.init(host: "teams.live.com")],
            callRules: .init(connected: [.init(identifier: "hangup-button", labels: ["Leave", "Покинуть", "Выйти", "Завершить звонок"])],
                prejoin: [.init(identifier: "prejoin-join-button", labels: ["Join now", "Присоединиться", "Присоединиться сейчас"])]),
            microphoneRules: .init(
                muted: [.init(identifier: "microphone-button", labels: ["Unmute mic", "Включить микрофон"], ancestorIdentifier: "horizontalMiddleEnd")],
                unmuted: [.init(identifier: "microphone-button", labels: ["Mute mic", "Выключить микрофон", "Отключить микрофон"], ancestorIdentifier: "horizontalMiddleEnd")]),
            pushToTalkChords: enterprise.pushToTalkChords)
        // Observed in a real call of the Mac app, 2026-12-28. The button becomes a pop-up while the user shares.
        // Labels alone also name the sign-out and chat buttons of the app.
        let native = CommunicationModuleDescriptor(
            id: enterprise.id,
            displayName: enterprise.displayName,
            nativeBundleIdentifiers: enterprise.nativeBundleIdentifiers,
            callRules: .init(
                connected: ["AXButton", "AXPopUpButton"].map { .init(role: $0, identifier: "hangup-button") },
                ended: enterprise.callRules.ended
            ),
            microphoneRules: enterprise.microphoneRules,
            pushToTalkChords: enterprise.pushToTalkChords
        )
        // Teams keeps its chats at the address of the call, and "Leave" is also the name of a chat action.
        func page(_ surface: CommunicationModuleDescriptor) -> CommunicationModuleDescriptor {
            .init(
                id: surface.id,
                displayName: surface.displayName,
                nativeBundleIdentifiers: surface.nativeBundleIdentifiers,
                browserBundleIdentifiers: surface.browserBundleIdentifiers,
                urlRules: surface.urlRules,
                callRules: .init(connected: native.callRules.connected, prejoin: [.init(identifier: "prejoin-join-button")])
            )
        }
        do {
            return .init(module: try TeamsSurfaces(enterprise: enterprise, consumer: consumer, native: native),
                allowsCallWindowVideo: true, allowsCallPageVideo: true, callPageVideoBrowsers: [.chrome], callPageEndsWithLeaveButton: true,
                callVideoModule: try TeamsSurfaces(enterprise: page(enterprise), consumer: page(consumer), native: native),
                sharingFrameTitle: "Sharing Indicator",
                allowsLegacyURLDetection: true, explicitPhaseHosts: ["teams.cloud.microsoft"], nativeControlDepth: 16, readsNativeDOMIdentifiers: true, legacyWindowMatcher: { _ in true })
        } catch { return nil }
    }
}

/// The public consumer site and enterprise/native clients have different observed control
/// contracts. Keep that selection in the platform module, outside the shared probe/coordinator.
private nonisolated struct TeamsSurfaces: CommunicationObservationModule {
    let descriptor: CommunicationModuleDescriptor
    private let enterprise: SemanticCommunicationModule
    private let consumer: SemanticCommunicationModule
    private let native: SemanticCommunicationModule
    init(enterprise: CommunicationModuleDescriptor, consumer: CommunicationModuleDescriptor, native: CommunicationModuleDescriptor) throws {
        self.enterprise = try .init(descriptor: enterprise)
        self.consumer = try .init(descriptor: consumer)
        self.native = try .init(descriptor: native)
        self.descriptor = .init(id: enterprise.id, displayName: enterprise.displayName,
            nativeBundleIdentifiers: enterprise.nativeBundleIdentifiers,
            browserBundleIdentifiers: enterprise.browserBundleIdentifiers, urlRules: enterprise.urlRules + consumer.urlRules,
            callRules: .init(connected: enterprise.callRules.connected + consumer.callRules.connected + native.callRules.connected,
                ended: native.callRules.ended, ringing: enterprise.callRules.ringing,
                held: enterprise.callRules.held, prejoin: consumer.callRules.prejoin),
            microphoneRules: .init(muted: enterprise.microphoneRules.muted + consumer.microphoneRules.muted,
                unmuted: enterprise.microphoneRules.unmuted + consumer.microphoneRules.unmuted),
            pushToTalkChords: enterprise.pushToTalkChords)
    }
    func matches(bundleIdentifier: String, documentURL: String?) -> Bool {
        self.enterprise.matches(bundleIdentifier: bundleIdentifier, documentURL: documentURL)
            || self.consumer.matches(bundleIdentifier: bundleIdentifier, documentURL: documentURL)
    }
    func evaluate(_ snapshot: CommunicationObservationSnapshot) -> CommunicationModuleEvidence {
        if self.consumer.matches(bundleIdentifier: snapshot.bundleIdentifier, documentURL: snapshot.documentURL) {
            return self.consumer.evaluate(snapshot)
        }
        if self.native.matches(bundleIdentifier: snapshot.bundleIdentifier, documentURL: nil) { return self.native.evaluate(snapshot) }
        return self.enterprise.evaluate(snapshot)
    }
}
#endif
