import Darwin
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Earlier builds wrote the meeting skill under the name `fluidmeet`. Until that copy is retired an agent
/// finds two skills that answer to meetings, so a copy of ours that cannot be retired must stay visible:
/// the removal is reported as failed, the copy stays, and a later removal finishes it.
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

    private var currentSkillExists: Bool {
        FileManager.default.fileExists(atPath: FluidServeSkillInstaller.skillFile(for: self.agent, home: self.home).path)
    }

    func testARemovalThatCannotRetireTheOldCopyIsReported() throws {
        try FluidServeSkillInstaller.install(for: self.agent, toolPath: self.tool, home: self.home)
        self.lockLegacyFolder()
        XCTAssertThrowsError(try FluidServeSkillInstaller.remove(for: self.agent, home: self.home)) {
            XCTAssertEqual($0 as? FluidServeSkillInstaller.InstallError, .legacySkillRemains(self.legacy.path))
            XCTAssertTrue($0.localizedDescription.contains(self.legacy.path), "The message names the copy that is still there")
        }
        XCTAssertFalse(self.currentSkillExists, "The current skill was taken away first")
        XCTAssertTrue(FileManager.default.fileExists(atPath: self.legacy.path), "The old copy is untouched")

        self.unlockLegacyFolder()
        try FluidServeSkillInstaller.remove(for: self.agent, home: self.home)
        XCTAssertFalse(FileManager.default.fileExists(atPath: self.legacy.path))
    }

    /// A copy under the old name that is not exactly as an earlier build wrote it was changed by a person, so it stays.
    func testRetiringLeavesACopyThatIsNotAsTheAppWroteIt() throws {
        XCTAssertEqual(AgentPluginLegacySkill.retire(for: self.agent, home: self.home), self.legacy.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: self.legacy.path))
    }

    /// One exactly as the app wrote it goes, under either name.
    func testRetiringTakesACopyExactlyAsTheAppWroteIt() throws {
        try FileManager.default.removeItem(at: self.legacy)
        try FluidServeSkillInstaller.install(for: self.agent, toolPath: self.tool, home: self.home)
        XCTAssertNil(AgentPluginLegacySkill.retire(for: self.agent, home: self.home))
        XCTAssertFalse(self.currentSkillExists)
    }
}
