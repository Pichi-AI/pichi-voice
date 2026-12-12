import Foundation
import XCTest
@testable import PichiVoiceMobile

/// The iOS recording status model's Retry decision, from the status read the row performs
/// through MobileCloudInteraction into the real publication service and outbox store, and the
/// press of that Retry through the same interaction. Account, identity and HTTP are synthetic.
@MainActor
final class MobileCloudRetryFlowTests: XCTestCase {
    func testMobileOffersRetryOnlyWhenTheServiceAdmitsIt() async throws {
        let flow = try await CloudRetryFlow.start(name: "MobileCloudRetryFlow")
        let interaction = MobileCloudInteraction(session: flow.account, profiles: flow.profiles)
        addTeardownBlock { @MainActor in
            interaction.invalidate()
            await interaction.waitUntilFinished()
            await flow.stop()
            flow.remove()
        }
        func read(_ id: MeetingSessionID) async throws -> PichiCloudPublicationStatus {
            var loaded: PichiCloudPublicationStatus?
            let task = interaction.readStatus(presentationID: UUID(), report: { XCTFail("Status read failed: \($0)") }) { admission in
                let status = try await flow.service.status(for: id)
                guard interaction.publications.canPublish(admission) else { return false }
                loaded = status
                return true
            }
            await task?.value
            return try XCTUnwrap(loaded)
        }
        func press(_ id: MeetingSessionID) async throws -> Bool {
            let task = try XCTUnwrap(interaction.run(.retry(id)) { _ in try await flow.service.retry(id) })
            await task.value
            return !interaction.failed
        }

        // A server deadline two hours away: the store refuses an explicit retry for one more hour.
        let far = try await flow.failedDelivery(retryAfter: "7200")
        let farStatus = try await read(far)
        guard case let .paused(.retryAfterBeyondBudget, gate) = farStatus, let opensAt = gate.opensAt else {
            return XCTFail("Unexpected status \(farStatus)")
        }
        XCTAssertGreaterThan(opensAt, Date().addingTimeInterval(3_000))
        XCTAssertTrue(MobileCloudCopy.canUseNetwork(flow.service.snapshot))
        XCTAssertNil(MobileCloudRecordingControl.control(for: farStatus, legacySend: false), "The row shows no Retry the store refuses")
        let farAdmitted = try await press(far)
        XCTAssertFalse(farAdmitted, "The service refuses the retry the row did not offer")

        // A deadline one second beyond the window: Retry appears once the window opens and is admitted.
        let near = try await flow.failedDelivery(retryAfter: "3601")
        let nearStatus = try await read(near)
        guard case let .paused(.retryAfterBeyondBudget, nearGate) = nearStatus, let nearOpensAt = nearGate.opensAt else {
            return XCTFail("Unexpected status \(nearStatus)")
        }
        XCTAssertNil(MobileCloudRecordingControl.control(for: nearStatus, legacySend: false, now: nearOpensAt.addingTimeInterval(-0.5)))
        try await flow.wait { Date() >= nearOpensAt }
        XCTAssertEqual(MobileCloudRecordingControl.control(for: nearStatus, legacySend: false), .retry(waitsUntil: nil))
        let nearAdmitted = try await press(near)
        XCTAssertTrue(nearAdmitted)
        let retried = try await read(near)
        guard case let .retryScheduled(date, _) = retried else { return XCTFail("Unexpected status \(retried)") }
        XCTAssertEqual(date.timeIntervalSince(nearOpensAt), PichiPublicationRetryPolicy.maximumAutomaticDelay, accuracy: 0.01,
                       "The admitted retry still waits for the server deadline")
        XCTAssertEqual(MobileCloudRecordingControl.control(for: retried, legacySend: false), .retry(waitsUntil: date),
                       "The scheduled retry stays visible and disabled until its time")
        let posts = await flow.http.posts
        XCTAssertEqual(posts, 2, "Neither press sent the protected source again before its deadline")
    }
}

/// A signed-in synthetic account, the real publication service and outbox store over a
/// private temporary root, and an HTTP double that answers every upload with 503 and the
/// Retry-After the test chooses.
@MainActor
private struct CloudRetryFlow {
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

private actor CloudRetryFlowHTTP: PichiPublicationHTTPPerforming {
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
