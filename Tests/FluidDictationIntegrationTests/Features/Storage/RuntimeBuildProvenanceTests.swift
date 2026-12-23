@testable import FluidVoice_Debug
import Foundation
import MachO
import XCTest

/// Pichi: the first line of a diagnostics log says which build wrote it. Only a full commit hash and a well-formed image
/// identifier may appear there; anything else is written as "unavailable".
final class RuntimeBuildProvenanceTests: XCTestCase {
    private func command(_ kind: UInt32, _ size: UInt32, _ payload: [UInt8] = []) -> Data {
        Data([kind, size].flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) } } + payload)
    }

    func testOnlyAFullCommitHashIsWritten() {
        let revision = "0123456789ABCDEF0123456789ABCDEF01234567"
        XCTAssertEqual(RuntimeBuildProvenance.sanitizedSourceRevision(revision), revision.lowercased())
        let refused: [Any?] = [
            nil,
            123,
            "unknown",
            "$(PICHI_SOURCE_REVISION)",
            String(repeating: "0", count: 39),
            String(repeating: "0", count: 41),
            String(repeating: "\u{ff10}", count: 40),
            String(repeating: "g", count: 40),
            String(repeating: "0", count: 39) + "\n",
        ]
        for value in refused {
            XCTAssertEqual(RuntimeBuildProvenance.sanitizedSourceRevision(value), "unavailable", String(describing: value))
        }
    }

    func testTheImageIdentifierIsReadOnlyFromWellFormedLoadCommands() {
        let uuid = self.command(UInt32(LC_UUID), 24, Array(0..<16))
        let other = self.command(UInt32(LC_SOURCE_VERSION), 16, Array(repeating: 0, count: 8))
        XCTAssertEqual(RuntimeBuildProvenance.uuid(loadCommands: other + uuid, commandCount: 2), "00010203-0405-0607-0809-0A0B0C0D0E0F")
        XCTAssertNil(RuntimeBuildProvenance.uuid(loadCommands: other, commandCount: 1))
        let malformed: [(Data, Int)] = [
            (Data(uuid.dropLast()), 1),
            (uuid, 2),
            (uuid, -1),
            (uuid, Int.max),
            (uuid + uuid, 2),
            (self.command(UInt32(LC_UUID), UInt32.max), 1),
            (self.command(UInt32(LC_UUID), 0), 1),
            (self.command(UInt32(LC_UUID), 16, Array(0..<8)), 1),
            (self.command(UInt32(LC_UUID), 23, Array(0..<15)), 1),
            (uuid + Data(repeating: 0, count: 8), 1),
            (Data(repeating: 0, count: 65_537), 1),
        ]
        for (index, sample) in malformed.enumerated() {
            XCTAssertNil(RuntimeBuildProvenance.uuid(loadCommands: sample.0, commandCount: sample.1), "sample \(index)")
        }
    }

    func testTheLineNamesTheRunningBuild() {
        let line = RuntimeBuildProvenance.line(sourceRevision: String(repeating: "a", count: 40))
        XCTAssertTrue(line.contains("BUILDPROVENANCE"))
        XCTAssertTrue(line.contains("XCTestLoaded=true"))
        XCTAssertTrue(line.contains("SourceRevision=" + String(repeating: "a", count: 40)))
        XCTAssertFalse(line.contains("CodeImageUUID=unavailable"))
    }
}
