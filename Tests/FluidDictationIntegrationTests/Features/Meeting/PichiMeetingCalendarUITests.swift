@testable import FluidVoice_Debug
import AppKit
import AuthenticationServices
import SwiftUI
import XCTest

/// Pichi: the calendar chip, the invitee line and the home page calendar prompt as the merged
/// meeting interface draws them. Event titles and names are calendar data and stay verbatim.
@MainActor
final class PichiMeetingCalendarUITests: XCTestCase {
    private var settingsSnapshot: (enabled: Bool, dismissed: Bool)?

    override func setUp() async throws {
        try await super.setUp()
        self.settingsSnapshot = (SettingsStore.shared.meetingCalendarEnabled, SettingsStore.shared.meetingCalendarPromptDismissed)
    }

    override func tearDown() async throws {
        if let snapshot = self.settingsSnapshot {
            SettingsStore.shared.meetingCalendarEnabled = snapshot.enabled
            SettingsStore.shared.meetingCalendarPromptDismissed = snapshot.dismissed
        }
        try await super.tearDown()
    }

    func testInviteeNamesAreListedInTheInterfaceLanguage() {
        let names = ["Ada", "Grace", "Linus"]
        let english = MeetingInviteeLine.spokenList(names, locale: Locale(identifier: "en_US"))
        let russian = MeetingInviteeLine.spokenList(names, locale: Locale(identifier: "ru_RU"))
        for list in [english, russian] {
            let positions = names.compactMap { list.range(of: $0)?.lowerBound }
            XCTAssertEqual(positions.count, names.count, "Every name is spoken verbatim: \(list)")
            XCTAssertEqual(positions, positions.sorted(), "The invite's order is kept: \(list)")
        }
        XCTAssertNotEqual(english, russian, "The joining words follow the given language")
        XCTAssertEqual(MeetingInviteeLine.spokenList(names), MeetingInviteeLine.spokenList(names, locale: AppLocalization.locale),
                       "By default the list follows the interface language, not the system's")
        XCTAssertEqual(MeetingInviteeLine.spokenList(["Ada"], locale: Locale(identifier: "ru_RU")), "Ada")
    }

    func testChipAppearsOnlyForALinkedMeetingOrChoicesAndRoutesTheChoice() async throws {
        let start = Date().addingTimeInterval(-300)
        let weekly = PichiMeetingUIFixtures.event("Weekly sync", start: start)
        let review = PichiMeetingUIFixtures.event("Design review", start: start)
        var linkedSession = PichiMeetingUIFixtures.session("Linked", state: .recording, startedAt: start)
        linkedSession.linkCalendarEvent(weekly, source: .user)
        let link = try XCTUnwrap(linkedSession.calendarLink)

        for dark in [false, true] {
            var chosen: [String] = []
            var declined = 0
            let cases: [(link: MeetingCalendarLink?, choices: [MeetingCalendarEvent], shown: Bool)] = [
                (nil, [], false), (nil, [weekly, review], true), (link, [], true),
            ]
            for item in cases {
                let chip = MeetingCalendarChip(link: item.link, choices: item.choices,
                                               onChoose: { chosen.append($0.title) }, onDecline: { declined += 1 })
                let host = PichiMeetingUIHost(VStack { chip; Spacer() }, size: NSSize(width: 420, height: 120), dark: dark)
                defer { host.close() }
                await host.settle(timeout: 0.3)
                let sizing = NSHostingView(rootView: chip.appTheme(dark ? .dark : .light))
                XCTAssertEqual(sizing.fittingSize.height > 0, item.shown, "dark \(dark): chip shown for \(item.choices.count) choices")

                // Before macOS 27 an AppKit pull-down backs the chip; its items are the menu the user picks from.
                guard item.shown, let popUp = host.popUpButtons().first else { continue }
                if item.link == nil {
                    let titles = host.chooseFromMenu(at: host.center(of: popUp)) { items in
                        items.firstIndex { $0.title == review.title }
                    }
                    XCTAssertEqual(titles, [weekly.title, review.title], "dark \(dark): one item per calendar choice, in order")
                    XCTAssertEqual(chosen, [review.title], "Choosing an event passes that event on")
                } else {
                    XCTAssertTrue(host.texts().contains(weekly.title), "A linked chip names the linked meeting")
                    let titles = host.chooseFromMenu(at: host.center(of: popUp)) { items in
                        items.firstIndex { !$0.isSeparatorItem && !$0.isHidden }
                    }
                    XCTAssertEqual(titles?.count, 1, "dark \(dark): a linked chip offers only to unlink: \(titles ?? [])")
                    XCTAssertFalse(titles?.contains(weekly.title) ?? true, "The unlink item is not the meeting itself")
                    XCTAssertEqual(declined, 1, "Not this meeting declines the link")
                }
            }
        }
    }

    func testInviteeLineShowsOtherAttendeesAndStaysHiddenForAnInviteOfOnlyYou() async throws {
        let event = PichiMeetingUIFixtures.event("Planning", start: Date(), attendees: [
            PichiMeetingUIFixtures.attendee("Grace"), PichiMeetingUIFixtures.attendee("Ada", organizer: true),
            PichiMeetingUIFixtures.attendee("Me", me: true),
        ])
        XCTAssertEqual(event.otherAttendees.map(\.displayName), ["Grace", "Ada"], "You are left out")
        for dark in [false, true] {
            let host = PichiMeetingUIHost(MeetingInviteeLine(event: event), size: NSSize(width: 480, height: 40), dark: dark)
            defer { host.close() }
            await host.settle(timeout: 0.3)
            let sizing = NSHostingView(rootView: MeetingInviteeLine(event: event).appTheme(dark ? .dark : .light))
            XCTAssertGreaterThan(sizing.fittingSize.width, 0, "dark \(dark): the other attendees are listed")
        }
        let nobody = PichiMeetingUIFixtures.event("Solo", start: Date(), attendees: [PichiMeetingUIFixtures.attendee("Me", me: true)])
        XCTAssertEqual(NSHostingView(rootView: MeetingInviteeLine(event: nobody).appTheme(.light)).fittingSize.height, 0,
                       "An invite with only you shows no line")
    }

    /// The list of meetings follows this state and asks for it on every visit. The same answer must not build the list again.
    func testAskingTheCalendarAgainPublishesOnlyWhatChanged() async {
        SettingsStore.shared.meetingCalendarEnabled = true
        let calendar = PichiMeetingUIFakeCalendar(access: .granted)
        calendar.fixedCalendars = [MeetingCalendarSource(id: "work", title: "Work", accountTitle: "Synthetic")]
        let connection = MeetingCalendarConnection(provider: calendar)
        await connection.refresh()
        XCTAssertTrue(connection.hasLoaded)
        var changes = 0
        let observation = connection.objectWillChange.sink { _ in changes += 1 }
        defer { observation.cancel() }

        await connection.refresh()
        XCTAssertEqual(changes, 0, "The same access and the same calendars change nothing on the page")

        calendar.fixedCalendars.append(MeetingCalendarSource(id: "home", title: "Home", accountTitle: "Synthetic"))
        await connection.refresh()
        XCTAssertEqual(connection.calendars.map(\.id), ["work", "home"])
        XCTAssertEqual(changes, 1, "A new calendar is shown")

        calendar.currentAccess = .denied
        await connection.refresh()
        XCTAssertEqual(connection.access, .denied)
        XCTAssertEqual(changes, 2, "Access taken away in System Settings is shown")
    }

    func testEachCalendarActionPassesItsOwnWindowToAnEphemeralAuthenticationSession() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let apple = CalendarTestApple()
        let http = CalendarTestHTTP([])
        var origins = [NSWindow?]()
        var presented = [NSWindow?]()
        let connection = MeetingCalendarConnection(
            provider: apple,
            settings: DirectCalendarFixtures.settings(),
            clients: DirectCalendarFixtures.clients,
            makeBrowser: { window in
                origins.append(window)
                return AccountSystemBrowser(presentationAnchor: { MeetingCalendarConnection.presentationWindow(from: window) }) { session in
                    XCTAssertTrue(session.prefersEphemeralWebBrowserSession)
                    presented.append(session.presentationContextProvider?.presentationAnchor(for: session))
                    return false
                }
            },
            makeReader: { account, client in
                DirectCalendarReader(account: account, client: client, credentials: CalendarTestCredentials(), http: http)
            }
        )
        let controls = MeetingDirectCalendarControls(connection: connection, showSelection: true)
        let host = PichiMeetingUIHost(VStack { controls; Spacer() }, size: NSSize(width: 560, height: 680))
        defer { host.close() }
        for (index, provider) in DirectCalendarProvider.allCases.enumerated() {
            let id = "meeting.calendar.connect." + provider.rawValue
            _ = await host.settle(timeout: 3) { AccessibilityTree.element(id, under: host.view) != nil }
            AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element(id, under: host.view)))
            _ = await host.settle(timeout: 3) { presented.count > index && connection.connecting == nil }
            XCTAssertEqual(origins.count, index + 1)
            XCTAssertEqual(presented.count, index + 1)
            XCTAssertTrue(origins.last.flatMap { $0 } === host.window, "Wrong button window for \(provider)")
            XCTAssertTrue(presented.last.flatMap { $0 } === host.window, "Wrong browser window for \(provider)")
            XCTAssertEqual(connection.directError, MeetingCalendarConnection.signInMessage(AccountSystemBrowser.PresentationFailure.refused))
        }
        XCTAssertTrue(connection.accounts.isEmpty)
        let requests = await http.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(apple.eventsRead + apple.requests, 0)
    }

    func testClosedCalendarSurfaceCannotLaunchInAnotherWindowOrLeakAnErrorResponse() async throws {
        let host = PichiMeetingUIHost(Text("Synthetic"), size: NSSize(width: 400, height: 200))
        defer { host.close() }
        host.window.orderOut(nil)
        let browser = AccountSystemBrowser(presentationAnchor: {
            MeetingCalendarConnection.presentationWindow(from: host.window)
        }) { _ in
            XCTFail("A closed settings window cannot start another session")
            return false
        }
        do {
            _ = try await browser.authenticate(url: try XCTUnwrap(URL(string: "https://example.invalid/login")), callbackScheme: "unit-test")
            XCTFail("Expected a local presentation failure")
        } catch let problem as AccountSystemBrowser.PresentationFailure {
            XCTAssertEqual(problem, .missingWindow)
        }
        let cancelled = AccountSystemBrowser.presentationError(ASWebAuthenticationSessionError(.canceledLogin))
        XCTAssertEqual(cancelled as? AccountError, .cancelled)
        let invalid = AccountSystemBrowser.presentationError(ASWebAuthenticationSessionError(.presentationContextInvalid))
        XCTAssertEqual(invalid as? AccountSystemBrowser.PresentationFailure, .invalidContext)
        let underlying = NSError(domain: "example.invalid", code: 7, userInfo: [NSLocalizedDescriptionKey: "DO_NOT_DISPLAY"])
        let unknown = AccountSystemBrowser.presentationError(underlying)
        XCTAssertEqual(unknown as? AccountSystemBrowser.PresentationFailure, .browserUnavailable)
        XCTAssertFalse(MeetingCalendarConnection.signInMessage(unknown).contains("DO_NOT_DISPLAY"))
        XCTAssertNotEqual(MeetingCalendarConnection.signInMessage(invalid), MeetingCalendarConnection.signInMessage(unknown))
    }

    func testDirectProviderButtonAndCalendarSwitchReadOnlyThatCalendarWithoutApplePermission() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let apple = CalendarTestApple()
        let browser = CalendarTestBrowser()
        let http = CalendarTestHTTP([DirectCalendarFixtures.token, DirectCalendarFixtures.lists, DirectCalendarFixtures.google])
        let settings = DirectCalendarFixtures.settings()
        let connection = DirectCalendarFixtures.connection(
            http: http,
            apple: apple,
            browser: browser,
            vault: CalendarTestCredentials(),
            settings: settings
        )
        let controls = MeetingDirectCalendarControls(connection: connection, showSelection: true)
        let host = PichiMeetingUIHost(VStack { controls; Spacer() }, size: NSSize(width: 560, height: 680))
        defer { host.close() }
        let buttonID = "meeting.calendar.connect.google"
        _ = await host.settle(timeout: 3) { AccessibilityTree.element(buttonID, under: host.view) != nil }
        let disclosure = AppLocalization.text("Read-only account access. Pichi checks only the calendars you choose and shows meetings with a call link. The title, time and room are saved with the matching recording on your Mac.")
        XCTAssertTrue(AccessibilityTree.texts(under: host.view).contains(disclosure))
        XCTAssertTrue(browser.urls.isEmpty)
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element(buttonID, under: host.view)))
        _ = await host.settle(timeout: 3) { AccessibilityTree.switches(under: host.view).count == 2 }
        XCTAssertTrue(connection.selected.isEmpty)
        let toggle = try XCTUnwrap(AccessibilityTree.switches(under: host.view).first)
        AccessibilityTree.press(toggle)
        _ = await host.settle(timeout: 3) { connection.selected.count == 1 }
        let start = Date(timeIntervalSince1970: 1_772_928_000)
        let next = await connection.next(from: start, until: start.addingTimeInterval(86_400))
        XCTAssertEqual(next?.title, "Synthetic")
        XCTAssertTrue(connection.recordingCalendarEnabled)
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.switches(under: host.view).first))
        _ = await host.settle(timeout: 3) { connection.selected.isEmpty }
        XCTAssertFalse(connection.recordingCalendarEnabled)
        let requests = await http.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(apple.requests, 0)
        XCTAssertEqual(apple.eventsRead, 0)
        await connection.disconnectDirect(try XCTUnwrap(connection.accounts.first))
        XCTAssertFalse(connection.isConnected)
    }

    func testRejectedCalendarHidesSwitchesAndOffersExplicitDisconnectWithoutOpeningLogin() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let browser = CalendarTestBrowser()
        let vault = CalendarTestCredentials()
        let http = CalendarTestHTTP([DirectCalendarFixtures.token, DirectCalendarFixtures.lists], failures: [3: .reauthenticationRequired])
        let connection = DirectCalendarFixtures.connection(
            http: http, apple: CalendarTestApple(), browser: browser, vault: vault, settings: DirectCalendarFixtures.settings()
        )
        let controls = MeetingDirectCalendarControls(connection: connection, showSelection: true)
        let host = PichiMeetingUIHost(VStack { controls; Spacer() }, size: NSSize(width: 560, height: 690))
        defer { host.close() }
        let button = "meeting.calendar.connect.google"
        _ = await host.settle(timeout: 3) { AccessibilityTree.element(button, under: host.view) != nil }
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element(button, under: host.view)))
        _ = await host.settle(timeout: 3) { AccessibilityTree.switches(under: host.view).count == 2 }
        let account = try XCTUnwrap(connection.accounts.first)
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.switches(under: host.view).first))
        _ = await host.settle(timeout: 3) { connection.recordingCalendarEnabled }
        XCTAssertTrue(connection.recordingCalendarEnabled)
        await connection.refresh()
        let warning = "meeting.calendar.paused." + account.id.uuidString
        let hidden = await host.settle(timeout: 3) {
            AccessibilityTree.switches(under: host.view).isEmpty && AccessibilityTree.element(warning, under: host.view) != nil
        }
        XCTAssertTrue(hidden)
        XCTAssertNotNil(AccessibilityTree.element("meeting.calendar.disconnect." + account.id.uuidString, under: host.view))
        XCTAssertFalse(connection.recordingCalendarEnabled)
        XCTAssertEqual(browser.urls.count, 1)
        XCTAssertNotNil(vault.stored)
        await connection.disconnectDirect(account)
        XCTAssertNil(vault.stored)
    }

    func testBlockedCalendarPromptStaysAndAnOffCalendarConnectsThroughTheProvider() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        // Denied by macOS after the user turned matching on: the prompt can't be dismissed.
        let denied = PichiMeetingUIFakeCalendar(access: .denied)
        let blocked = MeetingCalendarConnection(provider: denied)
        SettingsStore.shared.meetingCalendarEnabled = true
        SettingsStore.shared.meetingCalendarPromptDismissed = true
        await blocked.refresh()
        XCTAssertTrue(blocked.isBlockedByPermission)
        XCTAssertTrue(MeetingCalendarConnectBanner.isShown(connection: blocked), "A blocked calendar keeps its prompt")
        for dark in [false, true] {
            let host = PichiMeetingUIHost(VStack { MeetingCalendarConnectBanner(connection: blocked); Spacer() },
                                          size: NSSize(width: 520, height: 200), dark: dark)
            defer { host.close() }
            await host.settle(timeout: 0.3)
            XCTAssertGreaterThan(NSHostingView(rootView: MeetingCalendarConnectBanner(connection: blocked).appTheme(.light))
                .fittingSize.height, 0)
        }
        XCTAssertEqual(denied.accessRequests, 0, "Showing the prompt never asks macOS for access")

        // Not decided yet: the prompt offers to connect, unless the user dismissed it.
        let undecided = PichiMeetingUIFakeCalendar(access: .notDetermined)
        let connection = MeetingCalendarConnection(provider: undecided)
        SettingsStore.shared.meetingCalendarEnabled = false
        await connection.refresh()
        XCTAssertFalse(MeetingCalendarConnectBanner.isShown(connection: connection), "A dismissed prompt stays hidden")
        SettingsStore.shared.meetingCalendarPromptDismissed = false
        XCTAssertTrue(MeetingCalendarConnectBanner.isShown(connection: connection))

        let size = NSSize(width: 560, height: 260)
        let host = PichiMeetingUIHost(VStack { MeetingCalendarConnectBanner(connection: connection); Spacer() }, size: size)
        defer { host.close() }
        // Connect lists the calendars first. Only choosing one there asks macOS for access.
        let connect = AppLocalization.text("Connect")
        func connectButton(under root: NSView) async -> NSObject? {
            var button: NSObject?
            await host.settle(timeout: 5) {
                button = AccessibilityTree.elements(labelled: connect, under: root).first
                return button != nil
            }
            return button
        }
        let prompt = await connectButton(under: host.view)
        AccessibilityTree.press(try XCTUnwrap(prompt, "The prompt offers to connect\n\(host.dump())"))
        let list = await host.openedWindow()
        let calendars = try XCTUnwrap(list?.contentView, "Connect lists the calendars\n\(host.dump())")
        XCTAssertEqual(undecided.accessRequests, 0, "The list alone asks for nothing")
        let hint = AppLocalization.text("Direct sign-in requires a registered app. You can use accounts synced with Apple Calendar.")
        let foundHint = await host.settle(timeout: 3) {
            !AccessibilityTree.plainTexts(hint, under: calendars).isEmpty
        }
        XCTAssertTrue(foundHint)
        let apple = await connectButton(under: calendars)
        AccessibilityTree.press(try XCTUnwrap(apple, "Apple Calendar can be connected"))
        let asked = await host.settle(timeout: 5) { undecided.accessRequests > 0 }
        XCTAssertTrue(asked, "Choosing Apple Calendar asks the calendar provider for access")
        _ = await host.settle(timeout: 2) { !connection.isConnecting }
        XCTAssertFalse(SettingsStore.shared.meetingCalendarEnabled, "Matching stays off when access is not granted")
    }
}
