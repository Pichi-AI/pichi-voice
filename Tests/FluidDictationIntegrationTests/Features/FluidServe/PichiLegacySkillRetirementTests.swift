import Darwin
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Earlier builds wrote the meeting skill under the name `fluidmeet`. Until that copy is retired an agent
/// finds two skills that answer to meetings, so a copy of ours that cannot be retired must stay visible:
/// the press is reported as failed, the row keeps offering the update, and a later press finishes it.
@MainActor
final class PichiLegacySkillRetirementTests: XCTestCase {
    private let agent = FluidServeSkillInstaller.Agent.claudeCode
    private let tool = "/x/fv-serve"
    private var home: URL!
    private var legacy: URL!
    private var legacyFolder: String { self.legacy.deletingLastPathComponent().path }

    override func setUpWithError() throws {
        let physical = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(physical) }
        self.home = URL(fileURLWithPath: String(cString: physical))
            .appendingPathComponent("PichiLegacySkillRetirementTests-\(UUID().uuidString)", isDirectory: true)
        self.legacy = FluidServeSkillInstaller.skillFile(for: self.agent, home: self.home, name: FluidServeSkill.legacyName)
        try FileManager.default.createDirectory(at: self.legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("---\nname: fluidmeet\n---\n\(FluidServeSkillInstaller.marker)\n\nOld text.\n".utf8).write(to: self.legacy)
    }

    override func tearDownWithError() throws {
        _ = chmod(self.legacyFolder, 0o755)
        try FileManager.default.removeItem(at: self.home)
    }

    /// Readable, so the copy is recognised as ours, but nothing in the folder can be renamed.
    private func lockLegacyFolder() {
        XCTAssertEqual(chmod(self.legacyFolder, 0o555), 0)
    }

    private func unlockLegacyFolder() {
        XCTAssertEqual(chmod(self.legacyFolder, 0o755), 0)
    }

    private var status: FluidServeSkillInstaller.Status {
        FluidServeSkillInstaller.status(for: self.agent, toolPath: self.tool, home: self.home)
    }

    private var currentSkillExists: Bool {
        FileManager.default.fileExists(atPath: FluidServeSkillInstaller.skillFile(for: self.agent, home: self.home).path)
    }

    func testAnUpdateThatCannotRetireTheOldCopyIsReportedAndStaysOnOffer() throws {
        self.lockLegacyFolder()
        XCTAssertThrowsError(try FluidServeSkillInstaller.install(for: self.agent, toolPath: self.tool, home: self.home)) {
            XCTAssertEqual($0 as? FluidServeSkillInstaller.InstallError, .legacySkillRemains(self.legacy.path))
            XCTAssertTrue($0.localizedDescription.contains(self.legacy.path), "The message names the copy that is still there")
        }
        XCTAssertTrue(self.currentSkillExists, "The new skill is in place")
        XCTAssertTrue(FileManager.default.fileExists(atPath: self.legacy.path), "The old copy is untouched")
        XCTAssertEqual(self.status, .needsUpdate, "Two copies answer to meetings, so the row is not done")

        self.unlockLegacyFolder()
        try FluidServeSkillInstaller.install(for: self.agent, toolPath: self.tool, home: self.home)
        XCTAssertEqual(self.status, .installed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: self.legacy.path))
    }

    func testARemovalThatCannotRetireTheOldCopyIsReported() throws {
        self.lockLegacyFolder()
        XCTAssertThrowsError(try FluidServeSkillInstaller.remove(for: self.agent, home: self.home)) {
            XCTAssertEqual($0 as? FluidServeSkillInstaller.InstallError, .legacySkillRemains(self.legacy.path))
        }
        XCTAssertEqual(self.status, .needsUpdate, "An agent still finds the old copy")

        self.unlockLegacyFolder()
        try FluidServeSkillInstaller.remove(for: self.agent, home: self.home)
        XCTAssertEqual(self.status, .notInstalled)
    }

    /// The settings row and the installer together: what the user reads after each press.
    func testTheSettingsRowShowsTheFailureAndConfirmsTheNextPress() async throws {
        final class Sharing { var value = true }
        let sharing = Sharing()
        let tool = URL(fileURLWithPath: self.tool)
        let home = try XCTUnwrap(self.home)
        let model = FluidServeSettingsModel(
            home: home, toolURL: { tool }, selfCheck: { _ in .working(meetings: 0) }, copyToClipboard: { _ in true },
            isSharing: { sharing.value }, setSharing: { sharing.value = $0 },
            isOtherAgentsShared: { false }, setOtherAgentsShared: { _ in }
        )
        await model.refresh()
        XCTAssertEqual(model.statuses[self.agent], .needsUpdate)

        self.lockLegacyFolder()
        await model.install(self.agent)
        XCTAssertEqual(model.statuses[self.agent], .needsUpdate)
        XCTAssertNil(model.notices[self.agent], "An unfinished update is not confirmed")
        XCTAssertEqual(model.issue, FluidServeSkillInstaller.InstallError.legacySkillRemains(self.legacy.path).localizedDescription)
        XCTAssertTrue(sharing.value, "A failed update does not change who may read meetings")

        self.unlockLegacyFolder()
        await model.install(self.agent)
        XCTAssertEqual(model.statuses[self.agent], .installed)
        XCTAssertEqual(model.notices[self.agent], .updated)
        XCTAssertNil(model.issue)
    }
}
