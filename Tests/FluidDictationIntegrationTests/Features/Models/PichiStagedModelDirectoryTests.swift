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
        let leftovers = try StagedLeftovers(in: root, prefixes: [".download-", ".backup-"], outside: outside)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".other-\(UUID().uuidString)"), withIntermediateDirectories: false)

        PichiStagedModelDirectory.removeStale(in: root, prefixes: [".download-", ".backup-"])

        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
        XCTAssertTrue(remaining.isDisjoint(with: leftovers.removable), "Stale own folders remain: \(remaining)")
        XCTAssertTrue(Set(leftovers.kept).isSubset(of: remaining), "Kept entries were deleted: \(remaining)")
        XCTAssertTrue(remaining.contains { $0.hasPrefix(".other-") })
        leftovers.assertOutsideUntouched()
    }

    static func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("PichiStagedModelDirectoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

/// Entries an install must sort before it stages: folders of exited processes and of
/// earlier builds go; the current process's stage, a live process's stage, a user folder
/// with a matching prefix, a symbolic link and a regular file stay.
struct StagedLeftovers {
    let removable: [String]
    let kept: [String]
    private let outsideFile: URL

    init(in root: URL, prefixes: [String], outside: URL) throws {
        let manager = FileManager.default
        let stage = prefixes[0]
        let legacy = prefixes[prefixes.count - 1]
        // 99999999 is above the macOS process ID limit, so no process can own it.
        self.removable = ["\(stage)99999999-\(UUID().uuidString)", "\(legacy)\(UUID().uuidString)"]
        let directories = ["\(stage)\(getpid())-\(UUID().uuidString)", "\(stage)1-\(UUID().uuidString)", "\(stage)notes"]
        let link = "\(stage)\(UUID().uuidString)"
        let file = "\(legacy)\(UUID().uuidString)"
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
