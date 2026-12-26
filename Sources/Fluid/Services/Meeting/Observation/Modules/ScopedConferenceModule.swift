#if os(macOS)
import Foundation
import PichiCallObservation

/// SaluteJazz and TrueConf both allow local mic changes before connection and
/// participant moderation during a call. A single self toolbar must own both signals.
nonisolated struct ScopedConferenceModule: CommunicationObservationModule {
    private let semantic: SemanticCommunicationModule
    var descriptor: CommunicationModuleDescriptor { self.semantic.descriptor }

    static func registration(_ profile: CommunicationModuleDescriptor) -> MeetingCommunicationModuleRegistration? {
        if profile.validation == .researchOnly {
            // Some host lookups (e.g. native module attribution) use registrations
            // directly, bypassing the registry's research-only candidate filter.
            return MeetingCommunicationProfiles.registration(.init(
                id: profile.id,
                displayName: profile.displayName,
                validation: .researchOnly
            ))
        }
        let call = profile.callRules, mic = profile.microphoneRules
        guard !call.prejoin.isEmpty, !call.ended.isEmpty, !mic.muted.isEmpty, !mic.unmuted.isEmpty,
              let toolbar = call.connected.first?.ancestorIdentifier,
              (call.connected + mic.muted + mic.unmuted).allSatisfy({ $0.ancestorIdentifier == toolbar }),
              let semantic = try? SemanticCommunicationModule(descriptor: profile) else { return nil }
        return .init(module: Self(semantic: semantic), requiresExplicitBrowserPhase: !profile.urlRules.isEmpty)
    }

    func matches(bundleIdentifier: String, documentURL: String?) -> Bool {
        guard self.semantic.matches(bundleIdentifier: bundleIdentifier, documentURL: documentURL) else { return false }
        if self.descriptor.nativeBundleIdentifiers.contains(bundleIdentifier) { return documentURL == nil }
        guard let documentURL, let url = URLComponents(string: documentURL) else { return false }
        return url.port == nil || url.port == 443
    }

    func evaluate(_ snapshot: CommunicationObservationSnapshot) -> CommunicationModuleEvidence {
        let empty = CommunicationModuleEvidence(moduleID: self.descriptor.id)
        guard self.matches(bundleIdentifier: snapshot.bundleIdentifier, documentURL: snapshot.documentURL) else { return empty }
        let evidence = self.semantic.evaluate(snapshot)
        guard evidence.callState != .indeterminate else { return empty }

        // The SDK resolves presence. Also reject repeated controls, mixed phases
        // (including ringing plus connected) and a single button claiming both roles.
        let call = self.descriptor.callRules
        let phases = call.connected + call.prejoin + call.ended + call.ringing + call.held
        let controls = snapshot.controls
        let phase = controls.indices.filter { i in phases.contains { $0.matches(controls[i]) } }
        guard phase.count == 1, let index = phase.first,
              phases.filter({ $0.matches(controls[index]) }).count == 1 else { return empty }
        guard evidence.microphoneState != .indeterminate else { return evidence }
        let mic = self.descriptor.microphoneRules
        let actions = mic.muted + mic.unmuted
        let local = controls.indices.filter { i in actions.contains { $0.matches(controls[i]) } }
        guard local.count == 1, local.first != index else {
            return .init(moduleID: evidence.moduleID, callState: evidence.callState)
        }
        return evidence
    }
}
#endif
