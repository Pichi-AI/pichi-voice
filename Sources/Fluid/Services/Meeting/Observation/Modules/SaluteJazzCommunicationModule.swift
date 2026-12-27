#if os(macOS)
import PichiCallObservation

nonisolated enum SaluteJazzCommunicationModule {
    // The public cloud origin is documented. Neither the redirect from jazz.sber.ru
    // nor a meeting link proves that the browser has left the waiting room.
    static let registration = makeRegistration(validation: .researchOnly)

    static func makeRegistration(validation: CommunicationModuleValidation,
                                 call: CommunicationCallRules = .init(),
                                 microphone: CommunicationMicrophoneRules = .init()) -> MeetingCommunicationModuleRegistration? {
        ScopedConferenceModule.registration(.init(
            id: "salutejazz",
            displayName: "SaluteJazz",
            browserBundleIdentifiers: MeetingCommunicationProfiles.browsers,
            urlRules: [.init(host: "salutejazz.ru", excludedPathPrefixes: ["/login", "/signin", "/settings"])],
            validation: validation,
            callRules: call,
            microphoneRules: microphone
        ))
    }
}
#endif
