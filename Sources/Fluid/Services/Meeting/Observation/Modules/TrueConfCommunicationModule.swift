#if os(macOS)
import PichiCallObservation

nonisolated enum TrueConfCommunicationModule {
    // The signed Mac client was identified at its welcome screen only. Its device
    // controls are available before answering. Server origins are deployment-specific.
    static let registration = makeRegistration(validation: .researchOnly)

    static func makeRegistration(validation: CommunicationModuleValidation,
                                 call: CommunicationCallRules = .init(),
                                 microphone: CommunicationMicrophoneRules = .init()) -> MeetingCommunicationModuleRegistration? {
        guard validation == .researchOnly || (!call.ringing.isEmpty && !call.held.isEmpty) else { return nil }
        return ScopedConferenceModule.registration(.init(
            id: "trueconf",
            displayName: "TrueConf",
            nativeBundleIdentifiers: ["org.trueconf.client"],
            validation: validation,
            callRules: call,
            microphoneRules: microphone
        ))
    }
}
#endif
