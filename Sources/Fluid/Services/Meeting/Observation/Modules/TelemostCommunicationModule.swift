#if os(macOS)
import PichiCallObservation

nonisolated enum TelemostCommunicationModule {
    static var registration: MeetingCommunicationModuleRegistration? {
        // Telemost also shows "End call" and its microphone controls while still connecting.
        var registration = MeetingCommunicationProfiles.registration(MeetingCommunicationProfiles.descriptor(id: "yandex-telemost", name: "Яндекс Телемост",
            hosts: ["telemost.yandex.ru", "telemost.yandex.com"], connected: ["Leave", "Leave meeting", "Выйти", "Покинуть встречу", "Выйти из встречи"],
            muted: ["Turn on microphone", "Включить микрофон"], unmuted: ["Turn off microphone", "Выключить микрофон", "Отключить микрофон"],
            prejoin: ["Подключиться", "Присоединиться", "Join meeting", "Join now"]))
        registration?.browserControlDepth = 20
        registration?.readsControlsNearLeaveButton = true
        registration?.toolbar = .init(root: "toolbar", localMicrophone: "MicrophoneButton", leave: "endCallButtonWrapper")
        registration?.speakerPage = self.speakerPage
        return registration
    }

    static let speakerPage = MeetingCallSpeakerPageProfile(
        nameClass: "TextName_",
        markerClass: "rootTeleMessenger_",
        speakingClasses: ["rootStroke_"],
        ownTileClass: "selfView_",
        ownTileControls: ["Turn on microphone", "Включить микрофон", "Turn off microphone", "Выключить микрофон"]
    )
}
#endif
