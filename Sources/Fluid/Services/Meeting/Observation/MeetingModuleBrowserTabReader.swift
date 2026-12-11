#if os(macOS)
import Foundation
import PichiCallObservation

/// Uses the existing focused-document reader and the same module probe as microphone
/// admission. A new service's landing/pre-join page is never enough to confirm a call.
@MainActor
final class MeetingModuleBrowserTabReader: BrowserTabReading {
    private let legacy: any BrowserTabReading
    init(legacy: (any BrowserTabReading)? = nil) { self.legacy = legacy ?? AXBrowserTabReader() }
    func frontmostTabURL(bundleIdentifier: String, processID: Int32) async -> BrowserTabURL? {
        guard var url = await self.legacy.frontmostTabURL(bundleIdentifier: bundleIdentifier, processID: processID) else { return nil }
        let modules = MeetingCommunicationModuleHost.snapshot
        let document = "https://" + url.host + url.path
        guard modules.registry.candidates(bundleIdentifier: bundleIdentifier).contains(where: { $0.matches(bundleIdentifier: bundleIdentifier, documentURL: document) }) else {
            DebugLogger.shared.log("DIAG-meetmodule reader path=no-candidate host=\(url.host)", source: "MeetingAutoDetector")
            return url
        }
        let application = MeetingApplicationIdentity(bundleIdentifier: bundleIdentifier, processID: processID, displayName: bundleIdentifier)
        let observations: [MeetingCommunicationObservation] = await withCheckedContinuation { continuation in
            MeetingCommunicationAXProbe.shared.request(application: application, boundDocument: document, modules: modules) {
                continuation.resume(returning: $0 ?? [])
            }
        }
        guard !Task.isCancelled else {
            DebugLogger.shared.log("DIAG-meetmodule reader path=cancelled", source: "MeetingAutoDetector")
            return nil
        }
        let matching = observations.filter { $0.snapshot.documentURL == document && $0.evidence.callState != .indeterminate }
        let diagStates = observations.map { "\($0.evidence.moduleID):\($0.evidence.callState)" }
        let diagSameDocument = observations.filter { $0.snapshot.documentURL == document }.count
        DebugLogger.shared.log("DIAG-meetmodule reader observations=\(observations.count) sameDocument=\(diagSameDocument) states=\(diagStates) matching=\(matching.count)", source: "MeetingAutoDetector")
        if matching.count == 1, let evidence = matching.first?.evidence {
            url.communicationCallState = evidence.callState; url.communicationModuleID = evidence.moduleID
            switch evidence.callState {
            case .inCall: url.callState = .inCall
            case .ended: url.callState = .ended
            case .prejoin, .ringing, .onHold, .indeterminate: url.callState = .unknown
            }
            DebugLogger.shared.log("DIAG-meetmodule reader path=ax module=\(evidence.moduleID) state=\(evidence.callState)", source: "MeetingAutoDetector")
            return url
        }
        // Preserve the previously supported paths while new modules require explicit controls.
        guard let legacy = modules.registrations.first(where: {
            $0.allowsLegacyURLDetection && $0.module.matches(bundleIdentifier: bundleIdentifier, documentURL: document)
        }) else {
            DebugLogger.shared.log("DIAG-meetmodule reader path=no-legacy", source: "MeetingAutoDetector")
            return nil
        }
        if MeetingInCallURLMatcher.isInCallURL(host: url.host, path: url.path) {
            url.communicationModuleID = legacy.module.descriptor.id
        }
        DebugLogger.shared.log("DIAG-meetmodule reader path=legacy module=\(url.communicationModuleID ?? "nil")", source: "MeetingAutoDetector")
        return url
    }
}
#endif
