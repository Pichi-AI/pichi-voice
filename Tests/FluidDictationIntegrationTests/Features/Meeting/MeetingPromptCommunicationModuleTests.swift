@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class MeetingPromptCommunicationModuleTests: XCTestCase {
    func testNativeCallPromptCarriesTheModuleOfItsApplication() {
        let harness = PromptModuleHarness()
        harness.detector.handleWorkspaceEvent(.init(kind: .activated, bundleIdentifier: "us.zoom.xos", processID: 100), at: harness.clock.now())
        harness.detector.handleWindowSnapshot([.init(processID: 100, windowID: 900, title: "Zoom Meeting", layer: 0)], at: harness.clock.now())
        harness.detector.handleMicEdge(.init(isActive: true), at: harness.clock.now())

        XCTAssertEqual(harness.prompts.map(\.tier), [.nativeTier1])
        XCTAssertEqual(harness.prompts.map(\.communicationModuleID), ["zoom"])
    }

    func testBrowserCallPromptCarriesTheModuleOfItsTab() {
        let harness = PromptModuleHarness()
        harness.workspace.frontmostProcessID = 8
        harness.detector.handleBackfill([.init(kind: .launched, bundleIdentifier: "com.google.Chrome", processID: 8)])
        harness.detector.handleBrowserTabURL(.init(host: "meet.google.com", path: "/abc-defg-hij", communicationModuleID: "google-meet"),
                                             pid: 8, bundleIdentifier: "com.google.Chrome", at: harness.clock.now())
        harness.detector.handleMicEdge(.init(isActive: true), at: harness.clock.now())

        XCTAssertEqual(harness.prompts.count, 1)
        XCTAssertNotEqual(harness.prompts.first?.tier, .nativeTier1)
        XCTAssertEqual(harness.prompts.first?.communicationModuleID, "google-meet")
    }
}

@MainActor
private final class PromptModuleHarness {
    let clock = PromptModuleClock()
    let workspace = PromptModuleWorkspace()
    var prompts: [MeetingAutoDetector.PromptRequest] = []
    let detector: MeetingAutoDetector

    init() {
        self.detector = MeetingAutoDetector(
            workspaceEvents: self.workspace,
            micActivity: PromptModuleMicrophone(),
            audioProcessActivity: PromptModuleAudioProcesses(),
            windowSnapshotProvider: PromptModuleWindows(),
            browserTabReader: PromptModuleBrowserTabs(),
            activityGate: PromptModuleGate(),
            clock: self.clock,
            isNativeDetectionEnabled: { true },
            isBrowserDetectionEnabled: { true },
            rejectionLogger: { _ in }
        )
        self.detector.onPromptRequested = { [weak self] request in self?.prompts.append(request) }
    }
}

@MainActor
private final class PromptModuleClock: MeetingClockProviding {
    func now() -> Date { Date(timeIntervalSince1970: 1_700_000_000) }
}

@MainActor
private final class PromptModuleWorkspace: WorkspaceEventsProviding {
    var onEvent: ((WorkspaceEvent) -> Void)?
    var frontmostProcessID: Int32?
    func start(isRegistryApp: @escaping (String) -> Bool, onBackfill: @escaping ([WorkspaceEvent]) -> Void) {}
    func stop() {}
}

@MainActor
private final class PromptModuleMicrophone: MicActivitySignalProviding {
    var onEdge: ((MicActivityEdge) -> Void)?
    func start() {}
    func stop() {}
}

@MainActor
private final class PromptModuleAudioProcesses: AudioProcessActivityProviding {
    func snapshot() async -> AudioProcessActivitySnapshot {
        AudioProcessActivitySnapshot(processes: [], owners: [], queryState: .valid)
    }
}

@MainActor
private final class PromptModuleWindows: WindowSnapshotProviding {
    func snapshot(interestPIDs: Set<Int32>) -> [WindowSnapshot] { [] }
    func titles(processID: Int32) async -> [String] { [] }
}

@MainActor
private final class PromptModuleBrowserTabs: BrowserTabReading {
    func frontmostTabURL(bundleIdentifier: String, processID: Int32) async -> BrowserTabURL? { nil }
}

@MainActor
private final class PromptModuleGate: DetectionActivityGate {
    var isIdle = true
    func preflightPasses() -> Bool { true }
}
