#if os(macOS)
import AppKit
import Combine
import SwiftUI

/// The extension is installed in Chrome, separately from the signed Mac helper.
/// A local receipt alone cannot tell which browser profile has the extension.
@MainActor
final class MeetingBrowserSetup: ObservableObject {
    typealias Registration = MeetingBrowserRegistration
    typealias Browser = @MainActor () -> URL?
    typealias Open = @MainActor (URL, URL) async throws -> Void

    enum State: Equatable {
        case checking, absent, preparing, ready, connected, other, noChrome, unavailable, failed, openFailed

        var detail: String {
            switch self {
            case .checking: "Checking the Chrome connection…"
            case .absent: "Follow microphone changes in Google Meet and Telemost, even in a background tab. Confirm installation in Chrome."
            case .preparing: "Preparing the connection on this Mac…"
            case .ready: "The Mac connector is ready. Add Pichi Voice in Chrome, then open the extension during a meeting to check the connection."
            case .connected: "A meeting signal reached this Mac. Check the microphone indicator when recording."
            case .other: "Another local connector is present. It was left unchanged. Open the extension during a meeting to check the connection."
            case .noChrome: "Install Google Chrome on this Mac to use the extension."
            case .unavailable: "Use a signed Pichi Voice build with the Chrome connector."
            case .failed: "Could not prepare the Chrome connector. Check your installation and try again."
            case .openFailed: "The connector is ready, but Chrome could not open the store. Try again."
            }
        }

        var action: String {
            switch self {
            case .absent: "Install in Chrome"
            case .ready, .openFailed: "Open Chrome Web Store"
            case .connected, .other: "Check connection"
            default: "Check again"
            }
        }

        var busy: Bool { self == .checking || self == .preparing }
    }

    @Published private(set) var state = State.checking
    private let registration: Registration
    private let signals: MeetingBrowserSignals
    private let browser: Browser
    private let open: Open
    private var revision = 0

    init(
        registration: Registration = Registration(),
        signals: MeetingBrowserSignals = .shared,
        browser: @escaping Browser = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") },
        open: @escaping Open = { store, application in
            _ = try await NSWorkspace.shared.open([store], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration())
        }
    ) {
        self.registration = registration
        self.signals = signals
        self.browser = browser
        self.open = open
    }

    func refresh() async {
        guard self.state != .preparing else { return }
        self.revision &+= 1
        let revision = self.revision
        guard self.browser() != nil else { self.state = .noChrome; return }
        let registration = self.registration
        let status = await Task.detached(priority: .utility) { registration.status() }.value
        guard !Task.isCancelled, self.revision == revision else { return }
        switch status {
        case .ready, .otherInstallation:
            if self.signals.hasRecentMeetingSignal { self.state = .connected }
            else { self.state = status == .ready ? .ready : .other }
        case .absent: self.state = .absent
        case .unavailable: self.state = .unavailable
        }
    }

    func perform() async {
        guard !self.state.busy, !Task.isCancelled else { return }
        guard self.state == .absent || self.state == .ready || self.state == .openFailed else {
            await self.refresh()
            return
        }
        guard let application = self.browser() else { self.state = .noChrome; return }
        self.revision &+= 1
        self.state = .preparing
        let registration = self.registration
        let writer = Task.detached(priority: .userInitiated) { try registration.install() }
        do {
            try await withTaskCancellationHandler { try await writer.value } onCancel: { writer.cancel() }
        } catch {
            self.state = .failed
            return
        }
        self.signals.retryRegistrationIfNeeded()
        guard !Task.isCancelled else { self.state = .ready; return }
        do {
            try await self.open(Registration.storeURL, application)
            self.state = .ready
        } catch {
            self.state = .openFailed
        }
    }
}

struct MeetingBrowserSettings: View {
    @StateObject private var setup = MeetingBrowserSetup()
    @State private var action: Task<Void, Never>?
    @State private var refreshID = 0

    var body: some View {
        FluidManagementGroup(title: "Browser") {
            MeetingAdaptiveSetupRow(title: "Pichi Voice for Chrome", detail: self.setup.state.detail, trailingSwitch: true) {
                Button(AppLocalization.text(self.setup.state.action)) {
                    guard self.action == nil else { return }
                    self.action = Task {
                        await self.setup.perform()
                        if !Task.isCancelled { self.action = nil }
                    }
                }
                .fluidAction()
                .disabled(self.setup.state.busy)
                .accessibilityHint(Text(AppLocalization.text(self.setup.state.detail)))
                .accessibilityIdentifier("meeting.settings.chrome-extension")
            }
        }
        .task(id: self.refreshID) { await self.setup.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            self.refreshID &+= 1
        }
        .onDisappear {
            self.action?.cancel()
            self.action = nil
        }
    }
}
#endif
