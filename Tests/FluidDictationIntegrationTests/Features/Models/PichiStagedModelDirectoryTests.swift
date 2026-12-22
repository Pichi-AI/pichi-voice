@testable import FluidVoice_Debug
import Darwin
import Foundation
import XCTest

final class PichiStagedModelDirectoryTests: XCTestCase {
    func testPublishOverExistingTargetExchangesBothInOneRename() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("model", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data("previous".utf8).write(to: target.appendingPathComponent("weights.bin"))
        let stage = try PichiStagedModelDirectory.create(in: root, prefix: ".install-")
        XCTAssertTrue(stage.lastPathComponent.hasPrefix(".install-\(getpid())-"))
        try Data("verified".utf8).write(to: stage.appendingPathComponent("weights.bin"))

        try PichiStagedModelDirectory.publish(stage, to: target)

        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("weights.bin")), Data("verified".utf8))
        // RENAME_SWAP: the previous version moved to the stage path in the same call, so the
        // target path never went missing and the caller's stage cleanup deletes the old one.
        XCTAssertEqual(try Data(contentsOf: stage.appendingPathComponent("weights.bin")), Data("previous".utf8))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), [target.lastPathComponent, stage.lastPathComponent])
    }

    func testPublishWithoutTargetMovesTheStageExclusively() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("model", isDirectory: true)
        let stage = try PichiStagedModelDirectory.create(in: root, prefix: ".download-")
        try Data("verified".utf8).write(to: stage.appendingPathComponent("weights.bin"))
        try PichiStagedModelDirectory.publish(stage, to: target)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("weights.bin")), Data("verified".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [target.lastPathComponent])
    }

    func testRemoveStaleDeletesOnlyOwnFoldersOfExitedProcesses() throws {
        let root = try Self.temporaryRoot()
        let outside = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let leftovers = try StagedLeftovers(in: root, stagePrefix: ".download-", backupPrefix: ".backup-", outside: outside)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".other-\(UUID().uuidString)"), withIntermediateDirectories: false)

        PichiStagedModelDirectory.removeStale(in: root, prefixes: [".download-"])

        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
        XCTAssertTrue(remaining.isDisjoint(with: leftovers.removable), "Stale own folders remain: \(remaining)")
        XCTAssertTrue(Set(leftovers.kept).isSubset(of: remaining), "Kept entries were deleted: \(remaining)")
        XCTAssertTrue(remaining.contains { $0.hasPrefix(".other-") })
        leftovers.assertOutsideUntouched()
    }

    func testLegacyBackupReturnsOnlyAsTheSingleCompleteCopyOfAMissingTarget() throws {
        let root = try Self.temporaryRoot()
        let outside = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let manager = FileManager.default
        let target = root.appendingPathComponent("model", isDirectory: true)
        let isComplete: (URL) -> Bool = { (try? Data(contentsOf: $0.appendingPathComponent("weights.bin"))) == Data("complete".utf8) }
        func backup(_ contents: String) throws -> URL {
            let folder = root.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data(contents.utf8).write(to: folder.appendingPathComponent("weights.bin"))
            return folder
        }
        // A symbolic link with a backup name is never followed or moved, even to a complete folder.
        try Data("complete".utf8).write(to: outside.appendingPathComponent("weights.bin"))
        let link = root.appendingPathComponent(".backup-\(UUID().uuidString)")
        try manager.createSymbolicLink(at: link, withDestinationURL: outside)
        let partial = try backup("partial")
        XCTAssertFalse(PichiStagedModelDirectory.restoreLegacyBackup(in: root, prefix: ".backup-", to: target, isComplete: isComplete))
        XCTAssertFalse(manager.fileExists(atPath: target.path))

        let first = try backup("complete")
        let second = try backup("complete")
        XCTAssertFalse(PichiStagedModelDirectory.restoreLegacyBackup(in: root, prefix: ".backup-", to: target, isComplete: isComplete),
                       "Two complete copies are ambiguous")
        try manager.removeItem(at: second)

        XCTAssertTrue(PichiStagedModelDirectory.restoreLegacyBackup(in: root, prefix: ".backup-", to: target, isComplete: isComplete))
        XCTAssertTrue(isComplete(target))
        XCTAssertFalse(manager.fileExists(atPath: first.path))
        XCTAssertEqual(try Data(contentsOf: partial.appendingPathComponent("weights.bin")), Data("partial".utf8), "Other backups stay")
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: link.path), outside.path)
        XCTAssertEqual(try Data(contentsOf: outside.appendingPathComponent("weights.bin")), Data("complete".utf8))

        let later = try backup("complete")
        XCTAssertFalse(PichiStagedModelDirectory.restoreLegacyBackup(in: root, prefix: ".backup-", to: target, isComplete: isComplete),
                       "An existing target is never replaced")
        XCTAssertTrue(manager.fileExists(atPath: later.path))
    }

    func testLegacyBackupStateChangesWithEveryCandidateAndIsNilWithoutOne() throws {
        let root = try Self.temporaryRoot()
        let outside = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let manager = FileManager.default
        let target = root.appendingPathComponent("model", isDirectory: true)
        func state() -> String? {
            PichiStagedModelDirectory.legacyBackupState(in: root, prefix: ".backup-", to: target, files: ["weights.bin", "vocab.txt"])
        }
        XCTAssertNil(state(), "Nothing to hash without a backup")
        // Neither a symbolic link, another name nor a regular file with a backup name is a candidate.
        try manager.createSymbolicLink(at: root.appendingPathComponent(".backup-\(UUID().uuidString)"), withDestinationURL: outside)
        try manager.createDirectory(at: root.appendingPathComponent(".backup-notes"), withIntermediateDirectories: false)
        try Data("x".utf8).write(to: root.appendingPathComponent(".backup-\(UUID().uuidString)"))
        XCTAssertNil(state())

        let folder = root.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let weights = folder.appendingPathComponent("weights.bin")
        try Data("complete".utf8).write(to: weights)
        let single = try XCTUnwrap(state())
        XCTAssertEqual(state(), single, "Reading changes nothing")
        XCTAssertTrue(single.contains("vocab.txt missing"))

        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: weights.path)
        let touched = try XCTUnwrap(state())
        XCTAssertNotEqual(touched, single, "A new modification time changes the state")
        try Data("complete!".utf8).write(to: weights)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: weights.path)
        let resized = try XCTUnwrap(state())
        XCTAssertNotEqual(resized, touched, "A new size changes the state even at the same modification time")

        let second = root.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: second, withIntermediateDirectories: false)
        let pair = try XCTUnwrap(state())
        XCTAssertNotEqual(pair, resized, "Another candidate changes the state")
        try manager.removeItem(at: second)
        XCTAssertEqual(state(), resized)

        try manager.createDirectory(at: target, withIntermediateDirectories: false)
        XCTAssertNil(state(), "An existing target is never restored, so nothing is hashed")
    }

    static func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("PichiStagedModelDirectoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

/// Entries an install must sort before it stages: stage folders of exited processes and of
/// earlier builds go; the current process's stage, a live process's stage, a user folder
/// with a matching prefix, a backup an earlier build left (it may be the only copy of a
/// model), a symbolic link and a regular file stay.
struct StagedLeftovers {
    let removable: [String]
    let kept: [String]
    private let outsideFile: URL

    init(in root: URL, stagePrefix stage: String, backupPrefix backup: String, outside: URL) throws {
        let manager = FileManager.default
        // 99999999 is above the macOS process ID limit, so no process can own it.
        self.removable = ["\(stage)99999999-\(UUID().uuidString)", "\(stage)\(UUID().uuidString)"]
        let directories = ["\(stage)\(getpid())-\(UUID().uuidString)", "\(stage)1-\(UUID().uuidString)", "\(stage)notes",
                           "\(backup)\(UUID().uuidString)"]
        let link = "\(stage)\(UUID().uuidString)"
        let file = "\(stage)\(UUID().uuidString)"
        self.kept = directories + [link, file]
        for name in self.removable + directories {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data("partial".utf8).write(to: folder.appendingPathComponent("weights.bin"))
        }
        self.outsideFile = outside.appendingPathComponent("weights.bin")
        try Data("foreign".utf8).write(to: self.outsideFile)
        try manager.createSymbolicLink(at: root.appendingPathComponent(link), withDestinationURL: outside)
        try Data("foreign".utf8).write(to: root.appendingPathComponent(file))
    }

    func assertOutsideUntouched(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(try? Data(contentsOf: self.outsideFile), Data("foreign".utf8), "A symbolic link was followed", file: file, line: line)
    }
}
