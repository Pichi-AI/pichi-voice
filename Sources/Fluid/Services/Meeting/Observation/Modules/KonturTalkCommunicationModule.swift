#if os(macOS)
import PichiCallObservation

nonisolated enum KonturTalkCommunicationModule {
    static var registration: MeetingCommunicationModuleRegistration? {
        let profile = MeetingCommunicationProfiles.descriptor(
            id: "kontur-talk",
            name: "Контур.Толк",
            hosts: ["ktalk.ru"],
            connected: ["Leave call", "Leave conference", "Leave meeting", "Leave room", "Выйти из конференции", "Завершить звонок", "Покинуть конференцию", "Покинуть комнату"],
            muted: ["Turn on microphone", "Включить микрофон"],
            unmuted: ["Turn off microphone", "Выключить микрофон", "Отключить микрофон"],
            prejoin: ["Присоединиться", "Присоединиться к встрече", "Подключиться", "Join now", "Join meeting"],
            allowsSubdomains: true
        )
        var registration = ScopedConferenceModule.webPair(profile)
        registration?.allowsCallPageVideo = true
        registration?.callPageVideoBrowsers = [.chrome]
        // Camera and microphone share the device wrapper. Only the action label establishes mute.
        registration?.toolbar = .init(root: "toolbar-buttons", localMicrophone: "_with-toggler", leave: "_negative", requiredSectionClass: "_center")
        return registration
    }
}
#endif
