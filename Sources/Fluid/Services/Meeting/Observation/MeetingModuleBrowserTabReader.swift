#if os(macOS)
import Foundation
import PichiCallObservation

/// Uses the existing focused-document reader and the same module probe as microphone
/// admission. A new service's landing/pre-join page is never enough to confirm a call.
@MainActor
final class MeetingModuleBrowserTabReader: BrowserTabReading {
    private let legacy: any BrowserTabReading
    private let probe: any MeetingCommunicationObservationReading

    init(legacy: (any BrowserTabReading)? = nil, probe: any MeetingCommunicationObservationReading = MeetingCommunicationAXProbe.shared) {
        self.legacy = legacy ?? AXBrowserTabReader()
        self.probe = probe
    }
    func frontmostTabURL(bundleIdentifier: String, processID: Int32) async -> BrowserTabURL? {
        guard var url = await self.legacy.frontmostTabURL(bundleIdentifier: bundleIdentifier, processID: processID) else { return nil }
        let modules = MeetingCommunicationModuleHost.snapshot
        let document = "https://" + url.host + url.path
        guard modules.registry.candidates(bundleIdentifier: bundleIdentifier).contains(where: { $0.matches(bundleIdentifier: bundleIdentifier, documentURL: document) }) else { return url }
        let application = MeetingApplicationIdentity(bundleIdentifier: bundleIdentifier, processID: processID, displayName: bundleIdentifier)
        let observations: [MeetingCommunicationObservation] = await withCheckedContinuation { continuation in
            // Chrome can return an empty AXWindows array for the selected tab.
            // The fallback still has to match this exact document and its owner.
            self.probe.request(application: application, boundWindowID: nil, boundDocument: document, allowFocusedBrowserWindow: true, modules: modules) {
                continuation.resume(returning: $0 ?? [])
            }
        }
        guard !Task.isCancelled else { return nil }
        let bound = observations.filter { $0.snapshot.documentURL == document }
        // During navigation the outgoing preview and incoming toolbar can coexist.
        // Do not let an older URL-only reader turn that conflict into a connected call.
        if bound.contains(where: { observation in
            guard observation.evidence.callState == .indeterminate,
                  let registration = modules.registration(id: observation.evidence.moduleID) else { return false }
            return registration.module.descriptor.callRules.prejoin.contains { selector in
                observation.snapshot.controls.contains(where: selector.matches)
            }
        }) { return nil }
        let matching = bound.filter { $0.evidence.callState != .indeterminate }
        guard matching.count <= 1 else { return nil }
        if matching.count == 1, let evidence = matching.first?.evidence {
            url.communicationCallState = evidence.callState; url.communicationModuleID = evidence.moduleID
            switch evidence.callState {
            case .inCall: url.callState = .inCall
            case .ended: url.callState = .ended
            case .prejoin, .ringing, .onHold, .indeterminate: url.callState = .unknown
            }
            return url
        }
        // Preserve the previously supported paths while new modules require explicit controls.
        guard let legacy = modules.registrations.first(where: {
            $0.allowsLegacyURLDetection && $0.module.matches(bundleIdentifier: bundleIdentifier, documentURL: document)
        }) else { return nil }
        if url.hasLiveMeetingEvidence(bundleIdentifier: bundleIdentifier) {
            url.communicationModuleID = legacy.module.descriptor.id
        }
        return url
    }
}
#endif
