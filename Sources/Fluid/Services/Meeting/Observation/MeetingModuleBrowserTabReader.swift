#if os(macOS)
import Foundation
import PichiCallObservation

/// Uses the existing focused-document reader and the same module probe as microphone
/// admission. A new service's landing/pre-join page is never enough to confirm a call.
@MainActor
final class MeetingModuleBrowserTabReader: BrowserTabReading {
    let signalSource: (any MeetingBrowserSignalListening)? = MeetingBrowserSignals.shared
    private let legacy: any BrowserTabReading
    private let probe: any MeetingCommunicationObservationReading
    private let budget: Duration
    private var inFlight: [Int32: Request] = [:]

    init(
        legacy: (any BrowserTabReading)? = nil,
        probe: any MeetingCommunicationObservationReading = MeetingCommunicationAXProbe.shared,
        budget: Duration = .milliseconds(320)
    ) {
        self.legacy = legacy ?? AXBrowserTabReader(independentProcesses: true)
        self.probe = probe
        self.budget = budget
    }

    func frontmostTabURL(bundleIdentifier: String, processID: Int32) async -> BrowserTabURL? {
        await boundedRead(bundleIdentifier: bundleIdentifier, processID: processID, otherWindows: false)
    }

    func inputOwnerTab(bundleIdentifier: String, processID: Int32) async -> BrowserTabURL? {
        await boundedRead(bundleIdentifier: bundleIdentifier, processID: processID, otherWindows: true)
    }

    // An AX call already in progress cannot be interrupted. Retire its
    // caller on time, but hold the process slot until the physical read ends.
    @MainActor private final class Request {
        var waiter: CheckedContinuation<BrowserTabURL?, Never>?
        var operation: Task<Void, Never>?
        var timer: Task<Void, Never>?
        var followUp: (() -> Void)?

        func finish(_ result: BrowserTabURL?) {
            guard let waiter = self.waiter else { return }
            self.waiter = nil
            self.timer?.cancel()
            self.operation?.cancel()
            self.timer = nil
            self.operation = nil
            waiter.resume(returning: result)
        }
    }

    private func boundedRead(bundleIdentifier: String, processID: Int32, otherWindows: Bool) async -> BrowserTabURL? {
        // The live AX adapter validates PIDs. Injected readers also support
        // URL-only metadata without a running browser.
        guard !Task.isCancelled else { return nil }
        let previous = self.inFlight[processID]
        // A user can press Record while a normal poll is running. Allow one
        // follow-up inside its own budget. The poll cannot approve that click.
        if let previous {
            guard previous.waiter != nil, previous.followUp == nil else { return nil }
        } else if self.inFlight.count >= 4 { return nil }
        let request = Request()
        let deadline = ContinuousClock.now.advanced(by: self.budget)
        let value = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                request.waiter = continuation
                request.timer = Task {
                    do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                    request.finish(nil)
                }
                let launch = { @MainActor [weak self] in
                    guard let self, request.waiter != nil, ContinuousClock.now < deadline else { return request.finish(nil) }
                    self.inFlight[processID] = request
                    request.operation = Task {
                        defer {
                            self.inFlight[processID] = nil
                            request.followUp?()
                            request.followUp = nil
                        }
                        guard !Task.isCancelled, ContinuousClock.now < deadline else { return request.finish(nil) }
                        let value = await self.read(bundleIdentifier: bundleIdentifier, processID: processID, otherWindows: otherWindows)
                        request.finish(ContinuousClock.now < deadline ? value : nil)
                    }
                }
                if let previous { previous.followUp = launch } else { launch() }
            }
        } onCancel: {
            Task { @MainActor in request.finish(nil) }
        }
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
        return value
    }

    private func read(bundleIdentifier: String, processID: Int32, otherWindows: Bool) async -> BrowserTabURL? {
        let front = await self.legacy.frontmostTabURL(bundleIdentifier: bundleIdentifier, processID: processID)
        guard !Task.isCancelled else { return nil }
        let modules = MeetingCommunicationModuleHost.snapshot
        let application = MeetingApplicationIdentity(bundleIdentifier: bundleIdentifier, processID: processID, displayName: bundleIdentifier)
        let document = front.map { "https://" + $0.host + $0.path }
        guard var url = front, let document, modules.registry.candidates(bundleIdentifier: bundleIdentifier).contains(where: {
            $0.matches(bundleIdentifier: bundleIdentifier, documentURL: document)
        }) else {
            guard otherWindows else { return front }
            if let front {
                guard front.callState == .unknown, !front.hasLiveMeetingEvidence(bundleIdentifier: bundleIdentifier) else { return front }
            } else if !self.legacy.focusUnavailable(bundleIdentifier: bundleIdentifier, processID: processID) {
                return nil
            }
            let rows: [MeetingCommunicationObservation]? = await withCheckedContinuation { continuation in
                self.probe.requestCallWindows(application: application, modules: modules) { continuation.resume(returning: $0) }
            }
            guard !Task.isCancelled else { return nil }
            return Self.uniqueConnectedWindow(rows, application: application, modules: modules) ?? front
        }
        let observations: [MeetingCommunicationObservation]? = await withCheckedContinuation { continuation in
            // Chrome can return an empty AXWindows array for the selected tab.
            // The fallback still has to match this exact document and its owner.
            self.probe.request(application: application, boundWindowID: nil, boundDocument: document, allowFocusedBrowserWindow: true, modules: modules) {
                continuation.resume(returning: $0)
            }
        }
        guard !Task.isCancelled else { return nil }
        // A changed focus or a saturated probe cannot re-authorize an older
        // connected tab. Preserve a URL hint only for non-live legacy metadata.
        if observations == nil, url.callState == .inCall { return nil }
        let bound = (observations ?? []).filter {
            $0.snapshot.documentURL == document && $0.snapshot.processID == processID
                && $0.snapshot.bundleIdentifier == bundleIdentifier
        }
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
            case .inCall:
                url.callState = .inCall
                if evidence.microphoneState != .indeterminate { url.verifiedWindowID = matching[0].snapshot.windowID }
            case .ended: url.callState = .ended
            case .prejoin, .ringing, .onHold, .indeterminate: url.callState = .unknown
            }
            return url
        }
        // Preserve the previously supported paths while new modules require explicit controls.
        guard let legacy = modules.registrations.first(where: {
            $0.allowsLegacyURLDetection && $0.module.matches(bundleIdentifier: bundleIdentifier, documentURL: document)
        }) else { return nil }
        if url.callState == .inCall { url.callState = .unknown }
        if url.hasLiveMeetingEvidence(bundleIdentifier: bundleIdentifier) {
            url.communicationModuleID = legacy.module.descriptor.id
        }
        return url
    }

    /// Only one independently confirmed room may substitute for an unrelated
    /// front window. No inference from a title, the last URL or a mute icon.
    static func uniqueConnectedWindow(
        _ rows: [MeetingCommunicationObservation]?,
        application: MeetingApplicationIdentity,
        modules: MeetingCommunicationModuleSnapshot
    ) -> BrowserTabURL? {
        guard let rows, rows.count == 1, let row = rows.first,
              row.snapshot.processID == application.processID, row.snapshot.bundleIdentifier == application.bundleIdentifier,
              row.snapshot.windowID != 0, row.evidence.callState == .inCall,
              row.evidence.microphoneState != .indeterminate,
              let document = row.snapshot.documentURL, let components = URLComponents(string: document),
              components.scheme == "https", components.port == nil || components.port == 443,
              components.user == nil, components.password == nil, let host = components.host,
              let registration = modules.registration(id: row.evidence.moduleID),
              registration.module.matches(bundleIdentifier: application.bundleIdentifier, documentURL: document)
        else { return nil }
        return BrowserTabURL(
            host: host, path: components.path, callState: .inCall,
            communicationCallState: .inCall, communicationModuleID: row.evidence.moduleID,
            verifiedWindowID: row.snapshot.windowID
        )
    }
}
#endif
