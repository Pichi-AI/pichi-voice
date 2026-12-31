#if os(macOS)
import Foundation
import PichiCallObservation

nonisolated enum TelemostCommunicationModule {
    static var registration: MeetingCommunicationModuleRegistration? {
        // Telemost also shows "End call" and its microphone controls while still connecting.
        var registration = MeetingCommunicationProfiles.registration(MeetingCommunicationProfiles.descriptor(id: "yandex-telemost", name: "Яндекс Телемост",
            hosts: ["telemost.yandex.ru", "telemost.yandex.com"], connected: ["Leave", "Leave meeting", "Выйти", "Покинуть встречу", "Выйти из встречи"],
            muted: ["Turn on microphone", "Включить микрофон"], unmuted: ["Turn off microphone", "Выключить микрофон", "Отключить микрофон"],
            prejoin: ["Подключиться", "Присоединиться", "Join meeting", "Join now"]))
        registration?.allowsCallPageVideo = true
        registration?.callPageVideoBrowsers = [.chrome]
        registration?.browserControlDepth = 20
        registration?.ownsEmbeddedCall = { self.ownsEmbeddedCall(parent: $0, child: $1) }
        registration?.readsControlsNearLeaveButton = true
        registration?.toolbar = .init(root: "toolbar", localMicrophone: "MicrophoneButton", leave: "endCallButtonWrapper")
        registration?.speakerPage = self.speakerPage
        return registration
    }

    /// Observed with Telemost's windowed web client. The messenger has its own
    /// controls outside this frame. Neither the same origin nor the same title
    /// alone identifies the call.
    static func ownsEmbeddedCall(parent: String, child: String) -> Bool {
        guard parent.utf8.count <= 4096, child.utf8.count <= 4096,
              let top = URLComponents(string: parent), let frame = URLComponents(string: child),
              top.scheme?.lowercased() == "https", frame.scheme?.lowercased() == "https",
              let host = top.host?.lowercased(), ["telemost.yandex.ru", "telemost.yandex.com"].contains(host),
              frame.host?.lowercased() == host, top.percentEncodedHost?.lowercased() == host,
              frame.percentEncodedHost?.lowercased() == host,
              top.user == nil, top.password == nil, frame.user == nil, frame.password == nil,
              top.port == nil || top.port == 443, frame.port == nil || frame.port == 443,
              top.percentEncodedPath.hasPrefix("/j/") else { return false }
        let id = top.percentEncodedPath.dropFirst(3)
        guard (8...16).contains(id.utf8.count), id.utf8.allSatisfy({ (48...57).contains($0) }) else { return false }
        return frame.percentEncodedPath == "/private-join/" + id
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
