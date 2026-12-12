import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the dashboard's recent meeting transcriptions. Each completed meeting gets one row, a meeting
/// still recording gets none, and at most four are listed. The rows are measured, not clicked: other
/// dashboard controls start model setup or copy text.
@MainActor
final class PichiDashboardMeetingsTests: XCTestCase {
    private final class Sessions: @unchecked Sendable {
        var value: [MeetingSession] = []
    }

    private func settle(_ view: NSView, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        var found: [T] = []
        func walk(_ view: NSView) {
            if let match = view as? T { found.append(match) }
            view.subviews.forEach(walk)
        }
        walk(view)
        return found
    }

    private func meeting(_ index: Int, state: MeetingSessionState = .completed) -> MeetingSession {
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                               firstPresentationTime: nil)
        var session = MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: .inRoom,
                title: "Synthetic meeting \(index)",
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
            ),
            startedAt: Date(timeIntervalSinceNow: -3600 * Double(index + 1)),
            timebase: timebase
        )
        session.state = state
        if state == .completed { session.endedAt = session.startedAt.addingTimeInterval(1800) }
        return session
    }

    func testRecentMeetingsListOneRowPerCompletedMeetingUpToFour() async throws {
        let settings = SettingsStore.shared
        let meetEnabled = settings.fluidMeetEnabled
        if !meetEnabled { settings.fluidMeetEnabled = true }
        defer { if !meetEnabled { settings.fluidMeetEnabled = false } }

        let sessions = Sessions()
        let snapshot = MeetingHistorySnapshot { sessions.value }
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        let dashboard = DashboardView(
            asr: asr,
            meetingHistory: snapshot,
            selectedSidebarItem: .constant(nil),
            requestedMeetingRoute: .constant(nil),
            accessibilityEnabled: true,
            openAccessibilitySettings: {},
            openFluidIntelligenceDemo: {},
            openShortcutSettings: {}
        )
        let size = NSSize(width: 1000, height: 800)
        let host = NSHostingView(rootView: AnyView(dashboard.frame(width: size.width, height: size.height).appTheme(.dark)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        // The page's content height once it held still for a few layout passes.
        func height(_ list: [MeetingSession]) async throws -> CGFloat {
            sessions.value = list
            await snapshot.refresh()
            var readings: [CGFloat] = []
            for _ in 0..<60 {
                try await self.settle(host, timeout: 0.1)
                readings.append(self.all(NSScrollView.self, in: host).compactMap { $0.documentView?.frame.height }.max() ?? 0)
                if readings.count >= 3, readings.suffix(3).allSatisfy({ $0 > 0 && $0 == readings.last }) { break }
            }
            return readings.last ?? 0
        }

        // Other dashboard sections load on their own, such as the statistics and the screen access check
        // that can add a setup card. A pass counts once the first list measures the same before and after.
        var pass: [CGFloat] = []
        for _ in 0..<3 {
            pass = [
                try await height([self.meeting(1)]),
                try await height([self.meeting(1), self.meeting(2)]),
                try await height([self.meeting(1), self.meeting(2, state: .recording)]),
                try await height((1...4).map { self.meeting($0) }),
                try await height((1...5).map { self.meeting($0) }),
                try await height([self.meeting(1)]),
            ]
            if abs(pass[5] - pass[0]) <= 0.5 { break }
        }
        XCTAssertTrue(snapshot.hasLoaded)
        let (one, two, recording, four, five, oneAgain) = (pass[0], pass[1], pass[2], pass[3], pass[4], pass[5])
        XCTAssertEqual(oneAgain, one, accuracy: 0.5, "The rest of the dashboard held still while measuring")
        XCTAssertGreaterThan(two - one, 30, "A second completed meeting adds a row")
        XCTAssertEqual(recording, one, accuracy: 0.5, "A meeting still recording is not listed")
        XCTAssertEqual(four - one, 3 * (two - one), accuracy: 1.5, "Each completed meeting adds the same row")
        XCTAssertEqual(five, four, accuracy: 0.5, "The dashboard lists four meetings at most")
    }
}
