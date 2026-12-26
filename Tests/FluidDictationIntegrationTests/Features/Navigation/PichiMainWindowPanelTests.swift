import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the main window's content panel draws its hairline border inside the panel, so the page keeps
/// exactly the window margin around it in both appearances.
@MainActor
final class PichiMainWindowPanelTests: XCTestCase {
    func testContentPanelKeepsTheWindowMarginAroundThePageInBothAppearances() {
        for (theme, scheme) in [(AppTheme.light, ColorScheme.light), (AppTheme.dark, ColorScheme.dark)] {
            let panel = Color.clear
                .frame(width: 300, height: 200)
                .mainWindowContentPanel()
                .environment(\.colorScheme, scheme)
                .appTheme(theme)
            let size = NSHostingController(rootView: panel).sizeThatFits(in: NSSize(width: 1_000, height: 1_000))
            XCTAssertEqual(size.width, 300 + 2 * MainWindowChrome.margin, accuracy: 0.5, "\(scheme)")
            XCTAssertEqual(size.height, 200 + 2 * MainWindowChrome.margin, accuracy: 0.5, "\(scheme)")
        }
    }

    /// One color runs from the sidebar through the title bar, and a drag inside the page never moves the window.
    func testWindowChromeContinuesTheSidebarColorThroughTheTitleBar() async {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let chrome = MainWindowChromeConfiguratorView()
        window.contentView?.addSubview(chrome)
        chrome.enabled = true
        for theme in [AppTheme.light, AppTheme.dark] {
            let color = NSColor(theme.palette.sidebarBackground)
            chrome.chromeColor = color
            await self.nextMainQueueTurn()
            XCTAssertEqual(window.backgroundColor, color)
            XCTAssertTrue(window.isOpaque)
            XCTAssertTrue(window.titlebarAppearsTransparent)
            XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
            XCTAssertFalse(window.isMovableByWindowBackground)
        }

        chrome.enabled = false
        await self.nextMainQueueTurn()
        XCTAssertEqual(window.backgroundColor, .windowBackgroundColor)
        XCTAssertFalse(window.titlebarAppearsTransparent)
        XCTAssertFalse(window.styleMask.contains(.fullSizeContentView))
    }

    /// Every page lies on the window's one card and has the card's color. The window color, which the sidebar shares,
    /// would make the card around a page disappear.
    func testPagesHaveTheColorOfTheirCard() async throws {
        // Compare the card itself. A randomly placed seasonal particle can cover the sampled pixel.
        let seasonal = SettingsStore.shared.seasonalThemeEnabled
        defer { SettingsStore.shared.seasonalThemeEnabled = seasonal }
        SettingsStore.shared.seasonalThemeEnabled = false
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        let files = FileTranscriptionService(asrService: asr)
        let commands = CommandModeService()
        let actions = MeetingHomeActions(
            openMeeting: { _ in }, startRecording: {}, retry: { _ in }, revealAudio: { _ in }, exportAudio: { _ in },
            exportTranscript: { _, _ in }, requestAudioDeletion: { _ in }, requestDeletion: { _ in }, rename: { _, _ in },
            recordAgain: { _ in }, openIntegrations: {}
        )
        let transcript = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.session("Review", state: .completed))
        for scheme in [ColorScheme.light, .dark] {
            let theme = AppTheme.adaptive(accent: .fluidGreen, colorScheme: scheme)
            func corner(_ page: some View) async throws -> [Int] {
                let host = PichiMeetingUIHost(page.appTheme(theme), size: NSSize(width: 900, height: 700), dark: scheme == .dark)
                defer { host.close() }
                await host.settle(timeout: 0.4)
                return try host.rgb(at: NSPoint(x: 6, y: 6))
            }
            let card = try await corner(theme.palette.contentBackground)
            let sidebar = try await corner(theme.palette.sidebarBackground)
            XCTAssertNotEqual(card, sidebar, "\(scheme): the card is visible beside the sidebar")
            let shared = try await corner(Color.clear.fluidCanvas())
            XCTAssertEqual(shared, card, "\(scheme): the background the parent's pages share")
            let meetings = try await corner(MeetingHomeList(
                sessions: [transcript], historyErrorMessage: nil, actionErrorMessage: nil, isLoading: false,
                isQuiescent: true, canStartRecording: true, actions: actions
            ))
            XCTAssertEqual(meetings, card, "\(scheme): the meeting list")
            let filePage = try await corner(FileTranscriptionView(asrService: asr, transcriptionService: files))
            XCTAssertEqual(filePage, card, "\(scheme): the file page")
            let commandPage = try await corner(CommandModeView(service: commands, isActive: false).environmentObject(AppServices.shared))
            XCTAssertEqual(commandPage, card, "\(scheme): the command page")
        }
    }

    /// The configurator applies its changes on the next turn of the main queue.
    private func nextMainQueueTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }
}
