import AppKit
@testable import FluidVoice_Debug
import Foundation
import SwiftUI
import XCTest

/// The desktop recording panel's Retry decision, from the presentation's status read through
/// the real publication service and outbox store, and the press of that Retry back through
/// the same service. Account, identity and HTTP are synthetic; nothing leaves the process.
@MainActor
final class PichiCloudRetryFlowXCTests: XCTestCase {
    func testDesktopOffersRetryOnlyWhenTheServiceAdmitsIt() async throws {
        let flow = try await CloudRetryFlow.start(name: "DesktopCloudRetryFlow")
        let presentation = DesktopCloudPublicationPresentation(publication: flow.service, account: flow.account,
                                                               profiles: flow.profiles)
        addTeardownBlock { @MainActor in
            presentation.deactivate()
            await flow.stop()
            flow.remove()
        }

        // A server deadline two hours away: the store refuses an explicit retry for one more hour.
        let far = try await flow.failedDelivery(retryAfter: "7200")
        await presentation.activateAndStart(.status(far))
        try await flow.wait { !presentation.isWorking }
        let farStatus = try XCTUnwrap(presentation.loadedStatus)
        XCTAssertEqual(flow.service.snapshot.items[far], farStatus)
        guard case let .paused(.retryAfterBeyondBudget, gate) = farStatus, let opensAt = gate.opensAt else {
            return XCTFail("Unexpected status \(farStatus)")
        }
        XCTAssertGreaterThan(opensAt, Date().addingTimeInterval(3_000))
        XCTAssertTrue(DesktopCloudPublicationPolicy.canUseNetwork(flow.service.snapshot, accountState: flow.account.state))
        XCTAssertNil(DesktopCloudPublicationPolicy.action(for: farStatus), "The panel shows no Retry the store refuses")
        presentation.start(.retry(far))
        try await flow.wait { !presentation.isWorking }
        XCTAssertEqual(presentation.failure, .operation, "The service refuses the retry the panel did not offer")

        // A deadline one second beyond the window: Retry appears once the window opens and is admitted.
        let near = try await flow.failedDelivery(retryAfter: "3601")
        presentation.start(.status(near))
        try await flow.wait { !presentation.isWorking }
        let nearStatus = try XCTUnwrap(presentation.loadedStatus)
        guard case let .paused(.retryAfterBeyondBudget, nearGate) = nearStatus, let nearOpensAt = nearGate.opensAt else {
            return XCTFail("Unexpected status \(nearStatus)")
        }
        XCTAssertNil(DesktopCloudPublicationPolicy.action(for: nearStatus, now: nearOpensAt.addingTimeInterval(-0.5)))
        try await flow.wait { Date() >= nearOpensAt }
        XCTAssertEqual(DesktopCloudPublicationPolicy.action(for: nearStatus), .retry)
        presentation.start(.retry(near))
        try await flow.wait { !presentation.isWorking }
        XCTAssertNil(presentation.failure)
        let retried = try await flow.service.status(for: near)
        guard case let .retryScheduled(date, _) = retried else { return XCTFail("Unexpected status \(retried)") }
        XCTAssertEqual(date.timeIntervalSince(nearOpensAt), PichiPublicationRetryPolicy.maximumAutomaticDelay, accuracy: 0.01,
                       "The admitted retry still waits for the server deadline")
        let posts = await flow.http.posts
        XCTAssertEqual(posts, 2, "Neither press sent the protected source again before its deadline")
    }

    /// The real panel on screen: a recording whose gate opens two seconds after the panel last
    /// evaluated its actions is shown, nothing else changes it, and the panel's own timed wake
    /// offers the Retry, which the store then admits.
    func testShownPanelOffersRetryWhenItsGateOpens() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let flow = try await CloudRetryFlow.start(name: "DesktopCloudRetryPanel")
        addTeardownBlock { @MainActor in
            await flow.stop()
            flow.remove()
        }
        let id = try await flow.failedDelivery(retryAfter: "3602")
        let status = try await flow.service.status(for: id)
        guard case let .paused(.retryAfterBeyondBudget, gate) = status, let opensAt = gate.opensAt else {
            return XCTFail("Unexpected status \(status)")
        }
        // The panel first shows the recording on a wall clock two hours back, so no Retry can
        // appear however long hosting takes on a loaded machine.
        let clock = CloudRetryWallClock(offset: -7_200)
        let panels = CloudRetryPanelWindow(flow: flow, id: id, now: { clock.now() })
        defer { panels.close() }
        try await flow.wait { panels.panelHeight > 0 && panels.panelHeight == panels.referenceHeight }

        // Then its clock stands two seconds before the gate. The offset is never positive, since
        // the gate opened at most two seconds after the server answered, so the store admits the
        // press. The panel evaluates once for the clock change; only its timed wake adds the Retry.
        let opensOnPanel = Date().addingTimeInterval(2)
        clock.offset = opensAt.timeIntervalSince(opensOnPanel)
        XCTAssertLessThanOrEqual(clock.offset, 0)
        NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
        try await flow.wait { panels.showsAction && panels.panelHeight > panels.referenceHeight }
        XCTAssertGreaterThanOrEqual(Date(), opensOnPanel, "The action appears only once the gate opens on the panel's clock")
        XCTAssertGreaterThanOrEqual(Date(), opensAt, "The action appears only once the gate opens")
        XCTAssertEqual(flow.service.snapshot.items[id], status, "Nothing but the wake changed the panel")
        try await panels.pressAction()
        try await flow.wait {
            if case .retryScheduled = try await flow.service.status(for: id) { return true }
            return false
        }
        let posts = await flow.http.posts
        XCTAssertEqual(posts, 1, "The admitted retry waits for the server deadline")
    }

    /// The panel evaluates its actions at its wall clock, the instant the store checks, even after
    /// it last evaluated them at a later instant. A system clock change makes it evaluate again.
    func testShownPanelEvaluatesActionsAtItsWallClock() async throws {
        let flow = try await CloudRetryFlow.start(name: "DesktopCloudRetryClock")
        addTeardownBlock { @MainActor in
            await flow.stop()
            flow.remove()
        }
        let id = try await flow.failedDelivery(retryAfter: "3601")
        let status = try await flow.service.status(for: id)
        guard case let .paused(.retryAfterBeyondBudget, gate) = status, let opensAt = gate.opensAt else {
            return XCTFail("Unexpected status \(status)")
        }
        // The wall clock stands two hours back: on it the gate opens two hours later.
        let clock = CloudRetryWallClock(offset: -7_200)
        let panels = CloudRetryPanelWindow(flow: flow, id: id, now: { clock.now() })
        defer { panels.close() }
        try await flow.wait { panels.panelHeight > 0 && panels.panelHeight == panels.referenceHeight }

        // The clock change arrives after the gate opened on the store's clock, so the panel's own
        // action clock is later than its wall clock, past the gate.
        try await flow.wait { Date() > opensAt }
        NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
        for _ in 0 ..< 10 {
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(panels.panelHeight, panels.referenceHeight, "No Retry is offered before the gate opens on the wall clock")
        }

        clock.offset = 0
        NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
        try await flow.wait { panels.panelHeight > panels.referenceHeight }
        try await panels.pressAction()
        try await flow.wait {
            if case .retryScheduled = try await flow.service.status(for: id) { return true }
            return false
        }
    }
}

/// A wall clock the test sets back and forward, standing in for a system clock change.
@MainActor
final class CloudRetryWallClock {
    var offset: TimeInterval
    init(offset: TimeInterval) { self.offset = offset }
    func now() -> Date { Date().addingTimeInterval(self.offset) }
}

/// The real recording panel with its actions in an offscreen window, above the same panel
/// without actions: the two differ in height exactly when the panel shows its action. The
/// SwiftUI accessibility tree of the test host is empty, while synthetic clicks reach its
/// buttons; the action is the panel's last row, so a click just above its bottom edge presses it.
@MainActor
private final class CloudRetryPanelWindow {
    private final class Heights { var panel: CGFloat = 0, reference: CGFloat = 0 }
    private let window: NSWindow
    private let host: NSView
    private let heights = Heights()
    private static let size = NSSize(width: 360, height: 300)

    init(flow: CloudRetryFlow, id: MeetingSessionID, now: @escaping () -> Date = Date.init) {
        let heights = self.heights
        let view = VStack(alignment: .leading, spacing: 0) {
            DesktopCloudRecordingStatusView(sessionID: id, publication: flow.service, account: flow.account,
                                            profiles: flow.profiles, now: now)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights.panel = $0 }
            DesktopCloudRecordingStatusView(sessionID: id, publication: flow.service, account: flow.account,
                                            profiles: flow.profiles, showsActions: false, now: now)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights.reference = $0 }
        }
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .appTheme(.light)
        let host = FirstMouseHostingView(rootView: view)
        self.host = host
        self.window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: Self.size),
                               styleMask: [.titled], backing: .buffered, defer: false)
        self.window.isReleasedWhenClosed = false
        self.window.contentView = host
        self.window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
    }

    var panelHeight: CGFloat { self.heights.panel }
    var referenceHeight: CGFloat { self.heights.reference }
    /// The action itself: a status that is still loading shows progress and makes its panel taller too.
    var showsAction: Bool { AccessibilityTree.element("cloud.recording.action", under: self.host) != nil }

    func pressAction() async throws {
        // Window coordinates grow upwards from the bottom edge; the panel hangs from the top.
        let point = NSPoint(x: 24, y: Self.size.height - self.heights.panel + 11)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: self.window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            self.window.sendEvent(event)
            await Task.yield()
        }
    }

    func close() { self.window.close() }
}

/// The test host is often not the active app, so its window is not key. A click on a window
/// that is not key reaches a view only when the view accepts the first mouse event.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// A signed-in synthetic account, the real publication service and outbox store over a
/// private temporary root, and an HTTP double that answers every upload with 503 and the
/// Retry-After the test chooses.
@MainActor
struct CloudRetryFlow {
    let root: URL
    let previous: PrivateProfileSnapshot
    let profiles: PrivateProfileService
    let account: AccountSessionService
    let meetings: PrivateProfileMeetingStore
    let http: CloudRetryFlowHTTP
    let service: PichiCloudPublicationService

    static func start(name: String) async throws -> CloudRetryFlow {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(name + "-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let previous = PrivateProfileStorage.current
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root))
        let configuration = AccountConfiguration(issuer: URL(string: "https://identity.example/realms/pichi")!,
            apiBaseURL: URL(string: "https://api.example")!, clientID: "synthetic-native",
            apiAudience: "synthetic-api", bundleIdentifier: "ai.synthetic.voice")
        let profiles = PrivateProfileService()
        try profiles.configure(isBusy: { false }, prepare: {}, activate: { _ in })
        let account = AccountSessionService(configuration: configuration, browser: CloudRetryFlowBrowser(),
            transport: CloudRetryFlowIdentity(configuration: configuration), credentials: CloudRetryFlowCredentials(),
            lifecycle: profiles)
        let meetings = PrivateProfileMeetingStore()
        let http = CloudRetryFlowHTTP()
        let service = PichiCloudPublicationService(account: account, meetings: meetings, profiles: profiles, http: http)
        let flow = CloudRetryFlow(root: root, previous: previous, profiles: profiles, account: account,
                                  meetings: meetings, http: http, service: service)
        try await service.install()
        await account.signIn()
        try await account.selectWorkspace(organizationID: "17", workspaceID: "9")
        try await service.refresh()
        try await service.setCloudSyncEnabled(true)
        try await service.resume()
        return flow
    }

    /// The same service over an account of the test's own, which nobody has signed in to yet. It is made here because the
    /// compiler refuses the HTTP double when another file is the first to make one.
    static func idle(root: URL, previous: PrivateProfileSnapshot, profiles: PrivateProfileService,
                     account: AccountSessionService) async throws -> CloudRetryFlow {
        let meetings = PrivateProfileMeetingStore()
        let http = CloudRetryFlowHTTP()
        let service = PichiCloudPublicationService(account: account, meetings: meetings, profiles: profiles, http: http)
        try await service.install()
        return CloudRetryFlow(root: root, previous: previous, profiles: profiles, account: account, meetings: meetings, http: http, service: service)
    }

    /// A completed capture admitted for cloud sync, whose upload the server answers with 503.
    func failedDelivery(retryAfter: String) async throws -> MeetingSessionID {
        await self.http.answerNext(retryAfter: retryAfter)
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1,
            machTimebaseDenominator: 1, firstPresentationTime: nil)
        let configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic cloud retry",
            languageCode: "en", microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"),
            audioStorageMode: .memoryOnly, piiRedactionEnabled: true)
        var session = MeetingSession(configuration: configuration, startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                                     timebase: timebase)
        session.state = .recording
        session.profileOwnership = try await self.meetings.captureOwnership(for: session.id, configuration: configuration)
        let track = UUID()
        session.audioTracks = [.init(id: track, kind: .microphone, sourceIdentifier: "synthetic",
            sourceDisplayName: "Synthetic", format: nil, timebase: timebase, health: .waiting, chunks: [])]
        try await self.meetings.create(session)
        session.state = .completed; session.endedAt = session.startedAt.addingTimeInterval(5)
        session.transcriptIsComplete = true
        session.transcriptSegments = [.init(id: UUID(), start: .init(value: 0, timescale: 1),
            end: .init(value: 5, timescale: 1), sourceTrackID: track, speakerID: nil, text: "Synthetic protected text.",
            revision: 0, status: .final, overlap: .none, completeness: .complete, attributionState: .unassigned)]
        try await self.meetings.save(session)
        let id = session.id
        try await self.wait {
            if case .paused = try await self.service.status(for: id) { return true }
            return false
        }
        return id
    }

    /// Waits up to ten seconds; a timeout fails the test.
    func wait(_ condition: @MainActor () async throws -> Bool,
              file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(try await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func stop() async {
        await self.service.shutdown()
        await self.account.shutdown()
    }

    func remove() {
        PrivateProfileStorage.select(self.previous)
        try? FileManager.default.removeItem(at: self.root)
    }
}

actor CloudRetryFlowHTTP: PichiPublicationHTTPPerforming {
    private var answers: [String] = []
    private(set) var posts = 0

    func answerNext(retryAfter: String) { self.answers.append(retryAfter) }

    func perform(_ request: URLRequest) async throws -> PichiPublicationHTTPResponse {
        if request.httpMethod == "POST" { self.posts += 1 }
        let retryAfter = self.answers.isEmpty ? "7200" : self.answers.removeFirst()
        let body = try JSONSerialization.data(withJSONObject: ["error": ["code": "INTERNAL_ERROR", "status": 503]])
        return .init(status: 503, body: body, retryAfter: retryAfter)
    }

    func shutdown() async {}
}

@MainActor private final class CloudRetryFlowBrowser: AccountBrowserAuthenticating {
    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        let state = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "state" }!.value!
        var callback = URLComponents(string: callbackScheme + ":/oauth/callback")!
        callback.queryItems = [.init(name: "state", value: state), .init(name: "code", value: "synthetic")]
        return callback.url!
    }
    func cancel() {}
}

private actor CloudRetryFlowCredentials: AccountCredentialStoring {
    private var grant: AccountGrant?
    func load() async throws -> AccountGrant? { self.grant }
    func save(_ value: AccountGrant) async throws { self.grant = value }
    func clear() async throws { self.grant = nil }
}

private actor CloudRetryFlowIdentity: AccountTransporting {
    let configuration: AccountConfiguration
    init(configuration: AccountConfiguration) { self.configuration = configuration }
    func authorizationURL(state: String, nonce: String, challenge: String) async throws -> URL {
        var url = URLComponents(string: "https://identity.example/authorize")!
        url.queryItems = [.init(name: "state", value: state)]
        return url.url!
    }
    func exchange(code: String, verifier: String, nonce: String) async throws -> AccountTokenResponse {
        .init(accessToken: "synthetic-access", refreshToken: "synthetic-refresh",
              expiresAt: Date().addingTimeInterval(3_600), subject: "synthetic-subject")
    }
    func refresh(_ grant: AccountGrant) async throws -> AccountTokenResponse { try await self.exchange(code: "", verifier: "", nonce: "") }
    func account(accessToken: String) async throws -> AccountSnapshot {
        .init(schemaVersion: 1, account: .init(id: "synthetic-user", displayName: "Synthetic", email: nil),
              identity: .init(issuer: self.configuration.issuer.absoluteString, subject: "synthetic-subject"),
              organizations: [.init(id: "17", name: "Synthetic", workspaces: [.init(id: "9", name: "Synthetic", capabilities: [])])])
    }
    func revoke(refreshToken: String) async throws {}
}
