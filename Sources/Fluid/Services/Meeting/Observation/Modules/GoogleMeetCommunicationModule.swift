#if os(macOS)
import PichiCallObservation

nonisolated enum GoogleMeetCommunicationModule {
    static let leave = MeetingCommunicationProfiles.button(["Leave call", "Выйти из звонка", "Покинуть звонок"])
    static let turnOn = MeetingCommunicationProfiles.button(["Turn on microphone", "Включить микрофон"])
    static let turnOff = MeetingCommunicationProfiles.button(["Turn off microphone", "Выключить микрофон", "Отключить микрофон"])

    static var registration: MeetingCommunicationModuleRegistration? {
        let descriptor = MeetingCommunicationProfiles.descriptor(id: "google-meet", name: "Google Meet", hosts: ["meet.google.com"],
            connected: self.leave.labels, muted: self.turnOn.labels, unmuted: self.turnOff.labels, chords: [.init()], validation: .nativeValidated)
        return MeetingCommunicationProfiles.registration(descriptor, renderedFactory: { application, firstObservation, handler in
            MeetingMicrophoneMuteMonitor(application: application, controlPlatform: .googleMeet, firstObservation: firstObservation, handler: handler)
        }, renderedBundleIdentifiers: ["com.google.Chrome"], allowsLegacyURLDetection: true)
    }
}
#endif
