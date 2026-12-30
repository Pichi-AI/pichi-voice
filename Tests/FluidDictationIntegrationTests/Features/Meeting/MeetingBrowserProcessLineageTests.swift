#if os(macOS)
@testable import FluidVoice_Debug
import Foundation
import XCTest

final class MeetingBrowserProcessLineageTests: XCTestCase {
    private typealias Node = MeetingAudioProcessResolver.ProcessIdentity
    private let root = "/Applications/Google Chrome.app"
    private var main: String { root + "/Contents/MacOS/Google Chrome" }
    private var helper: String { root + "/Contents/Frameworks/Helper.app/Contents/MacOS/Helper" }
    private var owners: [MeetingProcessOwner] {
        [10, 20].map { MeetingProcessOwner(processID: $0, bundleIdentifier: "com.google.Chrome", bundlePath: root) }
    }
    private var nodes: [Int32: Node] {
        [
            10: .init(pid: 10, parent: 1, startedMicros: 100, executable: main),
            20: .init(pid: 20, parent: 1, startedMicros: 200, executable: "/private/relocated/old"),
            30: .init(pid: 30, parent: 20, startedMicros: 300, executable: helper),
            40: .init(pid: 40, parent: 30, startedMicros: 400, executable: helper)
        ]
    }

    private func process(_ pid: Int32) -> AudioProcessDescriptor {
        .init(
            processID: pid,
            bundleIdentifier: "misleading",
            executablePath: pid == 10 ? main : helper,
            isInputRunning: true,
            isOutputRunning: false
        )
    }

    private func resolve(
        _ ids: [Int32],
        candidates: [MeetingProcessOwner] = [],
        read: @escaping MeetingAudioProcessResolver.IdentityReader
    ) -> AudioProcessActivitySnapshot {
        MeetingAudioProcessResolver.resolvingOwners(
            .init(processes: ids.map(process), owners: candidates.isEmpty ? owners : candidates, queryState: .valid),
            sampledAtMicros: 500,
            identity: read
        )
    }

    func testExactProcessAndNestedAudioHelpersUseOnlyTheVerifiedCatalogOwner() {
        for pid: Int32 in [10, 30, 40] {
            let live = nodes
            let result = resolve([pid]) { id, owner in
                XCTAssertEqual(owner?.processID, id <= 20 ? id : nil)
                return live[id]
            }
            let chosen: Int32 = pid == 10 ? 10 : 20
            XCTAssertEqual(result.ownerActivity, [chosen: true])
            XCTAssertTrue(result.ambiguousOwners.isEmpty)
            XCTAssertEqual(result.owners, owners, "A PWA still has two candidate browsers")
        }
    }

    func testMultipleInputsAreIndependentUnlessOneIsUnproven() {
        let live = nodes
        let both = resolve([10, 40]) { id, _ in live[id] }
        XCTAssertEqual(both.ownerActivity, [10: true, 20: true])
        let mixed = resolve([10, 40]) { id, _ in id == 30 ? nil : live[id] }
        XCTAssertEqual(mixed.ambiguousOwners, [10, 20])
        XCTAssertEqual(mixed.ownerActivity, [:])
        XCTAssertNil(MeetingAudioProcessResolver.activeOwnerInputByPID(snapshot: mixed, owning: { _ in true }))
    }

    func testPidReuseReparentingAndDisappearingCopyCannotProveActivityOrSilence() {
        for changing: Int32 in [10, 20, 30, 40] {
            let live = nodes
            var seen: Set<Int32> = []
            let changed = resolve([40]) { id, _ in
                guard id == changing, !seen.insert(id).inserted, let old = live[id] else { return live[id] }
                return .init(pid: id, parent: old.parent, startedMicros: old.startedMicros + 1, executable: old.executable)
            }
            XCTAssertEqual(changed.ambiguousOwners, [10, 20])
            let disappeared = resolve([40]) { id, _ in id == changing ? nil : live[id] }
            XCTAssertEqual(disappeared.ambiguousOwners, [10, 20])
        }
        let live = nodes
        var read = false
        let moved = resolve([40]) { id, _ in
            if id == 30, read { return .init(pid: id, parent: 10, startedMicros: 300, executable: self.helper) }
            if id == 30 { read = true }
            return live[id]
        }
        XCTAssertEqual(moved.ambiguousOwners, [10, 20])
    }

    func testUntrustedChainsStayAmbiguous() {
        let invalid: [Node] = [
            .init(pid: 30, parent: 1, startedMicros: 300, executable: helper),
            .init(pid: 30, parent: 40, startedMicros: 300, executable: helper),
            .init(pid: 30, parent: 20, startedMicros: 300, executable: "/tmp/Helper"),
            .init(pid: 30, parent: 20, startedMicros: 401, executable: helper),
            .init(pid: 30, parent: 20, startedMicros: 100, executable: helper),
            .init(pid: 30, parent: 20, startedMicros: 0, executable: helper),
            .init(pid: 30, parent: 20, startedMicros: 300, executable: root + "/Contents/../../Other"),
            .init(pid: 40, parent: 30, startedMicros: 400, executable: main),
            .init(pid: 40, parent: 30, startedMicros: 501, executable: helper)
        ]
        for replacement in invalid {
            var live = nodes
            live[replacement.pid] = replacement
            let result = resolve([40]) { id, _ in live[id] }
            XCTAssertEqual(result.ambiguousOwners, [10, 20])
        }
    }

    func testNoWalkForSingleOwnerNativeAppPwaOrOverlappingBundles() {
        let single = resolve([30], candidates: [owners[1]]) { _, _ in XCTFail("Single owner"); return nil }
        XCTAssertEqual(single.ownerActivity, [20: true])
        for bundle in ["com.google.Chrome.app.Test", "us.zoom.xos"] {
            var native = owners
            native[0].bundleIdentifier = bundle
            native[1].bundleIdentifier = bundle
            let result = resolve([30], candidates: native) { _, _ in XCTFail("Not a parent browser"); return nil }
            XCTAssertEqual(result.ambiguousOwners, [10, 20])
        }
        var nested = owners
        nested[0].bundlePath = root + "/Contents/Frameworks/Helper.app"
        let result = resolve([30], candidates: nested) { _, _ in XCTFail("Different roots"); return nil }
        XCTAssertEqual(result.ambiguousOwners, [10, 20])
    }
}
#endif
