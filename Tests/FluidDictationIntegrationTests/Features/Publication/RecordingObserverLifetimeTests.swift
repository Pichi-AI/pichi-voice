@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The publication composition owns the recording store's policy observer. The store must
/// not keep a discarded facade alive, and losing an installed observer must never silently
/// admit capture without its protection policy.
@MainActor
final class RecordingObserverLifetimeTests: XCTestCase {
    private func withGuestProfile(_ body: () async throws -> Void) async throws {
        let original = PrivateProfileStorage.current
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecordingObserverLifetime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            PrivateProfileStorage.select(original)
            try? FileManager.default.removeItem(at: root)
        }
        let guest = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        PrivateProfileStorage.select(guest)
        try await body()
    }

    /// Waits up to five seconds; the assertion that follows reports a timeout.
    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testStoreDoesNotRetainItsInstalledObserver() async throws {
        let store = PrivateProfileMeetingStore()
        weak var released: SilentRecordingObserver?
        do {
            let observer = SilentRecordingObserver()
            released = observer
            try await store.installRecordingObserver(observer)
        }
        XCTAssertNil(released, "The composition, not the store, owns the recording observer")
    }

    func testDiscardedPublicationFacadeIsReleasedAndAdmissionFailsClosed() async throws {
        try await self.withGuestProfile {
            for shutsDownFirst in [true, false] {
                let profiles = PrivateProfileService()
                let account = AccountSessionService(configuration: nil, browser: UnusedAccountBrowser(),
                    transport: UnusedAccountTransport(), credentials: UnusedAccountCredentials(), lifecycle: profiles)
                let store = PrivateProfileMeetingStore()
                var facade: PichiCloudPublicationService? = PichiCloudPublicationService(
                    account: account, meetings: store, profiles: profiles)
                weak let released = facade
                try await facade?.install()
                if shutsDownFirst { await facade?.shutdown() }
                facade = nil
                try await self.eventually { released == nil }
                XCTAssertNil(released, "The recording store must not keep a discarded publication facade alive")

                do {
                    _ = try await store.prepareCapturePersistencePolicy()
                    XCTFail("A missing installed observer must not default to unprotected capture")
                } catch {
                    XCTAssertEqual(error as? AccountError, .isolationRequired)
                }
                do {
                    _ = try await store.captureOwnership(for: UUID())
                    XCTFail("An abandoned composition must not admit a capture")
                } catch {
                    XCTAssertEqual(error as? AccountError, .isolationRequired)
                }

                // A live replacement owner restores ordinary admission on the same store.
                let replacement = PichiCloudPublicationService(account: account, meetings: store, profiles: profiles)
                try await replacement.install()
                let policy = try await store.prepareCapturePersistencePolicy()
                XCTAssertFalse(policy.requiresEncryptedPersistence)
                await replacement.shutdown()
                await account.shutdown()
            }
        }
    }

    func testAdmittedPreflightKeepsItsObserverUntilItCompletes() async throws {
        try await self.withGuestProfile {
            let store = PrivateProfileMeetingStore()
            let gate = AdmissionGate()
            var observer: HeldAdmissionObserver? = HeldAdmissionObserver(gate: gate)
            weak let released = observer
            try await store.installRecordingObserver(observer!)
            let id = UUID()
            let admission = Task { try await store.captureOwnership(for: id) }
            try await self.eventually { gate.isHeld }
            XCTAssertTrue(gate.isHeld, "The admitted capture reached its observer preflight")
            observer = nil
            XCTAssertNotNil(released, "A suspended admission keeps its exact policy observer alive")
            gate.open()
            let ownership = try await admission.value
            XCTAssertNotNil(ownership)
            try await self.eventually { released == nil }
            XCTAssertNil(released, "A completed admission releases its temporary observer ownership")
            await store.cancelCaptureAdmission(for: id)
        }
    }
}

private final class SilentRecordingObserver: PrivateProfileRecordingObserver {
    func captureAdmitted(id: MeetingSessionID, admission: MeetingPrivateProfileAdmission) async {}
    func sourceDidPersist(id: MeetingSessionID, admission: MeetingPrivateProfileAdmission) async {}
}

@MainActor private final class AdmissionGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var isHeld = false

    func wait() async {
        self.isHeld = true
        await withCheckedContinuation { self.continuation = $0 }
    }

    func open() {
        self.continuation?.resume()
        self.continuation = nil
    }
}

@MainActor private final class HeldAdmissionObserver: PrivateProfileRecordingObserver {
    let gate: AdmissionGate
    init(gate: AdmissionGate) { self.gate = gate }
    func captureAdmitted(id: MeetingSessionID, admission: MeetingPrivateProfileAdmission) async { await self.gate.wait() }
    func sourceDidPersist(id: MeetingSessionID, admission: MeetingPrivateProfileAdmission) async {}
}

@MainActor private final class UnusedAccountBrowser: AccountBrowserAuthenticating {
    func authenticate(url: URL, callbackScheme: String) async throws -> URL { throw AccountError.cancelled }
    func cancel() {}
}

private actor UnusedAccountCredentials: AccountCredentialStoring {
    func load() async throws -> AccountGrant? { nil }
    func save(_ grant: AccountGrant) async throws {}
    func clear() async throws {}
}

private actor UnusedAccountTransport: AccountTransporting {
    func authorizationURL(state: String, nonce: String, challenge: String) async throws -> URL { throw AccountError.unconfigured }
    func exchange(code: String, verifier: String, nonce: String) async throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func refresh(_ grant: AccountGrant) async throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func account(accessToken: String) async throws -> AccountSnapshot { throw AccountError.unconfigured }
    func revoke(refreshToken: String) async throws {}
}
