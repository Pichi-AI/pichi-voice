@testable import FluidVoice_Debug
import XCTest

/// Pichi: after a joined private profile switch the speech service drops everything the previous
/// profile left behind, and it refuses to switch while an exclusive activity owns the service.
@MainActor
final class PichiASRPrivateProfileReconcileTests: XCTestCase {
    func testReconcileClearsTheTranscriptStateOfThePreviousProfile() async throws {
        let asr = ASRService()
        asr.finalText = "private words of the previous profile"
        asr.partialTranscription = "private partial"
        asr.errorMessage = "private failure"
        asr.showError = true

        try await asr.reconcilePrivateProfileSelection()

        XCTAssertEqual(asr.finalText, "")
        XCTAssertEqual(asr.partialTranscription, "")
        XCTAssertEqual(asr.errorMessage, "")
        XCTAssertFalse(asr.showError)
        XCTAssertNil(asr.lastDictionaryTrainingResult, "A training result belongs to the profile that produced it")
        XCTAssertTrue(asr.canBeginPrivateProfileTransition, "The reconcile releases its reset marker")
    }

    func testReconcileRefusesWhileAnExclusiveActivityOwnsTheService() async throws {
        let asr = ASRService()
        let lease = try asr.beginSettingsBackupRestore()
        defer { asr.releaseExclusiveActivity(lease) }
        asr.finalText = "kept while the activity runs"

        do {
            try await asr.reconcilePrivateProfileSelection()
            XCTFail("A profile switch must not run over an exclusive activity")
        } catch {
            guard case .settingsRestoreUnavailable? = error as? ASRActivityError else {
                return XCTFail("Expected settingsRestoreUnavailable, got \(error)")
            }
        }
        XCTAssertEqual(asr.finalText, "kept while the activity runs", "A refused switch leaves the state alone")
    }
}
