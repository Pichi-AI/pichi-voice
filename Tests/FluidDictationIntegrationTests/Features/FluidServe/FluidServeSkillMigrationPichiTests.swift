@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi renamed the meeting skill, and the parent renamed the command the skill calls.
/// A skill written before both renames has to follow both, at launch, without the user.
final class FluidServeSkillMigrationPichiTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // The installer opens the home without following links, and the temporary directory is behind one.
        let physical = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(physical) }
        self.home = URL(fileURLWithPath: String(cString: physical))
            .appendingPathComponent("skill-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: self.home)
        try super.tearDownWithError()
    }

    func testASkillUnderTheOldSkillNameThatCallsTheOldCommandIsMigrated() throws {
        let tool = "/Applications/Pichi Voice.app/Contents/Helpers/pichivoice"
        let legacy = try self.writeLegacySkill(calling: "/Applications/Pichi Voice.app/Contents/Helpers/fv-serve")

        XCTAssertEqual(FluidServeSkillInstaller.migrateLegacySkills(toolPath: tool, home: self.home), [.claudeCode])
        XCTAssertEqual(FluidServeSkillInstaller.status(for: .claudeCode, toolPath: tool, home: self.home), .installed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path), "Only one skill answers to meetings")
    }

    func testASkillUnderTheOldSkillNameForAnotherCopyOfTheAppIsLeftToThatCopy() throws {
        let legacy = try self.writeLegacySkill(calling: "/Applications/Pichi Voice Dev.app/Contents/Helpers/fv-serve")
        let before = try Data(contentsOf: legacy)

        XCTAssertEqual(
            FluidServeSkillInstaller.migrateLegacySkills(
                toolPath: "/Applications/Pichi Voice.app/Contents/Helpers/pichivoice", home: self.home
            ),
            []
        )
        XCTAssertEqual(try Data(contentsOf: legacy), before)
    }

    /// The skill as a build from before both renames wrote it for Claude Code.
    private func writeLegacySkill(calling tool: String) throws -> URL {
        let file = FluidServeSkillInstaller.skillFile(for: .claudeCode, home: self.home, name: FluidServeSkill.legacyName)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let document = FluidServeSkillInstaller.skillDocument(toolPath: tool)
            .replacingOccurrences(of: "name: \(FluidServeSkill.name)", with: "name: \(FluidServeSkill.legacyName)")
        try Data(document.utf8).write(to: file)
        return file
    }
}
