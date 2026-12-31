#if os(macOS)
import PichiCallObservation

nonisolated enum WebexCommunicationModule {
    static var registration: MeetingCommunicationModuleRegistration? {
        var registration = MeetingCommunicationProfiles.registration(MeetingCommunicationProfiles.descriptor(id: "webex", name: "Cisco Webex",
            native: ["com.cisco.webexmeetingsapp", "Cisco-Systems.Spark"], hosts: ["webex.com"],
            connected: ["Leave meeting", "End meeting", "Leave call", "Завершить встречу", "Выйти из встречи", "End session", "Завершить совещание", "Покинуть совещание"],
            allowsConnectedPopUp: true,
            // The same disabled-device label also appears in preview. The meeting
            // phase must independently confirm connection before it affects mute.
            muted: ["Unmute microphone", "Unmute my microphone", "Включить микрофон",
                    "Microphone is currently muted - click to unmute Warning badge"],
            unmuted: ["Mute microphone", "Mute my microphone", "Отключить микрофон", "Выключить микрофон"],
            ringing: ["Answer call", "Ответить"], held: ["Resume call", "Возобновить звонок"], chords: [.init()], allowsSubdomains: true), legacyWindowMatcher: { _ in true }, allowsCallWindowVideo: true)
        registration?.allowsCallPageVideo = true
        registration?.callPageVideoBrowsers = [.chrome]
        registration?.callPageEndsWithLeaveButton = true
        return registration
    }
}
#endif
