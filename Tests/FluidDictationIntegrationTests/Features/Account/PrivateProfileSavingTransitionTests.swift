@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: edits typed just before an account switch or logout belong to the profile that owns them. The
/// boundary asks every saving participant to write while the outgoing profile still admits writes, and a
/// cleanup retry after a busy logout finds admission closed and saves nothing into the hidden profile.
/// The same contract runs as a standalone probe in `PrivateProfileLifecycleTests.swift`; this runs it in
/// the XCTest host, with the real service and storage and a synthetic participant.
@MainActor
final class PrivateProfileSavingTransitionTests: XCTestCase {
    private final class State {
        var busy = false
        var events: [String] = []
    }

    /// Stands in for the meeting notes editor: records which profile its save reached and whether that
    /// profile still admitted writes.
    private final class SavingParticipant: PrivateProfileTransitionSaving {
        private let state: State
        init(state: State) { self.state = state }
        func saveBeforePrivateProfileTransition() async {
            let admission = PrivateProfileStorage.acceptsNewWork ? "admitted" : "closed"
            self.state.events.append("saved:\(PrivateProfileStorage.current.id):\(admission)")
        }

        func prepareForPrivateProfileTransition() async throws { self.state.events.append("editor-joined") }
    }

    /// A participant that only joins, like a window with a transient private reader.
    private final class JoiningParticipant: PrivateProfileTransitionParticipant {
        private let state: State
        init(state: State) { self.state = state }
        func prepareForPrivateProfileTransition() async throws { self.state.events.append("reader-joined") }
    }

    func testSwitchAndLogoutSaveEditsInTheOutgoingProfileBeforeAdmissionCloses() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrivateProfileSavingTransitionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let previous = PrivateProfileStorage.current
        let previousAdmitted = PrivateProfileStorage.acceptsNewWork
        defer {
            PrivateProfileStorage.select(previous)
            if !previousAdmitted { PrivateProfileStorage.closeAdmission() }
            try? FileManager.default.removeItem(at: root)
        }
        let guest = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        PrivateProfileStorage.select(guest)
        let identity = AccountIdentity(issuer: "https://synthetic.invalid", subject: UUID().uuidString, internalUserID: "synthetic")
        let context = AccountContext(identity: identity, organizationID: nil, workspaceID: nil, generation: UUID())

        let state = State()
        let service = PrivateProfileService()
        try service.configure(isBusy: { state.busy }, prepare: {}, activate: { _ in })
        let editor = SavingParticipant(state: state)
        let reader = JoiningParticipant(state: state)
        service.register(editor)
        service.register(reader)

        // A switch saves the pending edit in the guest profile, then joins every participant.
        try await service.transition(from: nil, to: context, generation: context.generation)
        XCTAssertEqual(state.events, ["saved:\(guest.id):admitted", "editor-joined", "reader-joined"])
        XCTAssertEqual(PrivateProfileStorage.current.context, context)
        XCTAssertTrue(service.isPrivateDataVisible, "Saving first still completes the switch")

        // A logout during capture saves the account's pending edit, then reports the active recorder.
        let account = PrivateProfileStorage.current
        state.events.removeAll()
        state.busy = true
        do {
            try await service.transition(from: context, to: nil, generation: UUID())
            XCTFail("A logout during capture must keep the recorder")
        } catch {
            XCTAssertEqual(error as? AccountError, .busy)
        }
        XCTAssertEqual(state.events, ["saved:\(account.id):admitted", "editor-joined", "reader-joined"])
        XCTAssertFalse(service.isPrivateDataVisible, "The account stays concealed until cleanup completes")
        XCTAssertFalse(PrivateProfileStorage.acceptsNewWork)

        // The cleanup retry finds admission closed, so nothing is saved into the hidden profile.
        state.events.removeAll()
        state.busy = false
        try await service.transition(from: nil, to: nil, generation: UUID())
        XCTAssertEqual(state.events, ["editor-joined", "reader-joined"])
        XCTAssertTrue(PrivateProfileStorage.current.isGuest)
        XCTAssertTrue(service.isPrivateDataVisible)
    }

    /// A model still loading after launch must not turn a rejected account into a stuck lock screen.
    func testOptionalWorkEndsBeforeTheBusyCheck() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrivateProfileOptionalWorkTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let previous = PrivateProfileStorage.current
        let previousAdmitted = PrivateProfileStorage.acceptsNewWork
        defer {
            PrivateProfileStorage.select(previous)
            if !previousAdmitted { PrivateProfileStorage.closeAdmission() }
            try? FileManager.default.removeItem(at: root)
        }
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root))
        let identity = AccountIdentity(issuer: "https://synthetic.invalid", subject: UUID().uuidString, internalUserID: "synthetic")
        let context = AccountContext(identity: identity, organizationID: nil, workspaceID: nil, generation: UUID())

        let state = State()
        state.busy = true
        let service = PrivateProfileService()
        try service.configure(isBusy: { state.busy }, prepare: {}, activate: { _ in }, yieldOptionalWork: {
            XCTAssertTrue(service.isTransitioning, "No second transition may start meanwhile")
            await Task.yield()
            state.busy = false
        })
        try await service.transition(from: nil, to: context, generation: context.generation)
        XCTAssertEqual(PrivateProfileStorage.current.context, context)
        XCTAssertTrue(service.isPrivateDataVisible)
        XCTAssertFalse(service.isTransitioning)
    }
}
