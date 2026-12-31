#if os(macOS)
import PichiCallObservation

nonisolated enum MTSLinkCommunicationModule {
    static var registration: MeetingCommunicationModuleRegistration? {
        // The host can end the event from preview too, but only in a call is the microphone in the same toolbar.
        var registration = ScopedConferenceModule.webPair(MeetingCommunicationProfiles.descriptor(id: "mts-link", name: "МТС Линк",
            hosts: ["my.mts-link.ru", "events.mts-link.ru", "events.webinar.ru"], connected: ["Leave meeting", "Покинуть встречу", "Выйти из встречи", "Завершить встречу"],
            muted: ["Turn on microphone", "Включить микрофон"], unmuted: ["Turn off microphone", "Выключить микрофон", "Отключить микрофон"],
            prejoin: ["Присоединиться к встрече", "Присоединиться", "Подключиться", "Join meeting", "Join now",
                      "Check sound", "Check speakers", "Проверить звук", "Проверить динамики"]))
        registration?.allowsCallPageVideo = true
        registration?.callPageVideoBrowsers = [.chrome]
        registration?.toolbar = .init(
            root: "NewStreamToolBar__root",
            localMicrophone: "UiKitSplitButton__root",
            leave: "UiKitIconButton__container",
            requiredSectionClass: "NewStreamToolBar__root"
        )
        return registration
    }
}
#endif
