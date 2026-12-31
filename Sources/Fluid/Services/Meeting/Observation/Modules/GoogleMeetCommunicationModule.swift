#if os(macOS)
import PichiCallObservation

nonisolated struct GoogleMeetCommunicationModule: CommunicationObservationModule {
    static let leave = MeetingCommunicationProfiles.button(["Leave call", "Выйти из звонка", "Покинуть звонок"])
    static let turnOn = MeetingCommunicationProfiles.button(["Turn on microphone", "Включить микрофон"])
    static let turnOff = MeetingCommunicationProfiles.button(["Turn off microphone", "Выключить микрофон", "Отключить микрофон"])

    private let semantic: SemanticCommunicationModule
    var descriptor: CommunicationModuleDescriptor { self.semantic.descriptor }

    static var registration: MeetingCommunicationModuleRegistration? {
        let descriptor = MeetingCommunicationProfiles.descriptor(id: "google-meet", name: "Google Meet", hosts: ["meet.google.com"],
            connected: self.leave.labels, muted: self.turnOn.labels, unmuted: self.turnOff.labels,
            prejoin: ["Join now", "Ask to join", "Присоединиться", "Запросить доступ"],
            chords: [.init()], validation: .nativeValidated)
        guard let semantic = try? SemanticCommunicationModule(descriptor: descriptor) else { return nil }
        // Continue to use the pinned accessibility controls after discovery. The local
        // microphone button exposes both transitions even when no icon can be captured.
        return .init(module: Self(semantic: semantic), allowsCallPageVideo: true, callPageVideoBrowsers: [.chrome], allowsLegacyURLDetection: true,
            speakerPage: self.speakerPage)
    }

    static let speakerPage = MeetingCallSpeakerPageProfile(
        nameClass: "XEazBc",
        markerClass: "oZRSLe",
        speakingClasses: ["kssMZb", "v5h6Xc"],
        marksSpeakerInsideTile: true,
        otherTileClass: "dkjMxf"
    )

    func matches(bundleIdentifier: String, documentURL: String?) -> Bool {
        self.semantic.matches(bundleIdentifier: bundleIdentifier, documentURL: documentURL)
    }

    func evaluate(_ snapshot: CommunicationObservationSnapshot) -> CommunicationModuleEvidence {
        let evidence = self.semantic.evaluate(snapshot)
        guard evidence.microphoneState != .indeterminate else { return evidence }
        guard let document = snapshot.documentURL, MeetingMuteControlLocator.isMeetCallURL(document),
              snapshot.controls.filter(Self.leave.matches).count == 1,
              snapshot.controls.filter({ Self.turnOn.matches($0) || Self.turnOff.matches($0) }).count == 1 else {
            return .init(moduleID: evidence.moduleID, callState: evidence.callState)
        }
        return evidence
    }
}
#endif
