#if os(macOS)
@testable import FluidVoice_Debug
import Foundation
import XCTest

private final class CalendarMemoryDefaults: UserDefaults, @unchecked Sendable {
    var values = [String: Any]()
    override func set(_ value: Any?, forKey key: String) { self.values[key] = value }
    override func set(_ value: Bool, forKey key: String) { self.values[key] = value }
    override func object(forKey key: String) -> Any? { self.values[key] }
    override func bool(forKey key: String) -> Bool { self.values[key] as? Bool ?? false }
    override func data(forKey key: String) -> Data? { self.values[key] as? Data }
    // swiftlint:disable:next discouraged_optional_collection
    override func stringArray(forKey key: String) -> [String]? { self.values[key] as? [String] }
}

final class CalendarTestCredentials: DirectCalendarCredentials, @unchecked Sendable {
    var stored: DirectCalendarGrant?
    var refusal = false

    func read() throws -> DirectCalendarGrant {
        guard let stored else { throw AccountError.credentialsUnavailable }
        return stored
    }

    func write(_ grant: DirectCalendarGrant) throws { self.stored = grant }
    func remove() throws {
        if self.refusal { throw AccountError.credentialsUnavailable }
        self.stored = nil
    }
}

@MainActor
final class CalendarTestBrowser: AccountBrowserAuthenticating {
    var urls = [URL]()
    var cancelSignIn = false
    var wrongState = false
    var wait = false
    func cancel() { self.cancelSignIn = true }
    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        self.urls.append(url)
        if self.cancelSignIn { throw AccountError.cancelled }
        if self.wait { try await Task.sleep(for: .seconds(3)) }
        let fields = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let redirect = try XCTUnwrap(fields.first { $0.name == "redirect_uri" }?.value)
        let state = try XCTUnwrap(fields.first { $0.name == "state" }?.value)
        XCTAssertTrue(redirect.hasPrefix(callbackScheme + ":"))
        XCTAssertEqual(fields.first { $0.name == "code_challenge_method" }?.value, "S256")
        XCTAssertEqual(fields.first { $0.name == "code_challenge" }?.value?.count, 43)
        return try XCTUnwrap(URL(string: redirect + "?code=synthetic%2Bexample&state=" + (self.wrongState ? "different" : state)))
    }
}

actor CalendarTestHTTP: AccountHTTPRequesting {
    var requests = [URLRequest]()
    var stopped = false
    private var replies: [String]
    private let delayed: Bool

    init(_ replies: [String], delayed: Bool = false) {
        self.replies = replies
        self.delayed = delayed
    }

    func request(_ request: URLRequest) async throws -> Data {
        self.requests.append(request)
        guard !self.replies.isEmpty else { throw AccountError.networkUnavailable }
        if self.delayed, self.requests.count == 3 {
            try await Task.sleep(for: .milliseconds(180))
        }
        return Data(self.replies.removeFirst().utf8)
    }

    func shutdown() { self.stopped = true }
}

final class CalendarTestApple: MeetingCalendarProviding, @unchecked Sendable {
    var permission: MeetingCalendarAccess = .denied
    var requests = 0
    var eventsRead = 0
    var calendarsRead = 0
    var invites = [MeetingCalendarEvent]()
    func access() -> MeetingCalendarAccess { self.permission }
    func requestAccess() async throws -> Bool {
        self.requests += 1
        return self.permission == .granted
    }
    func calendars() -> [MeetingCalendarSource] {
        self.calendarsRead += 1
        return []
    }
    func events(from start: Date, to end: Date, excludingCalendarIDs: Set<String>) -> [MeetingCalendarEvent] {
        self.eventsRead += 1
        return self.invites
    }
}

@MainActor
enum DirectCalendarFixtures {
    static let configuration: [String: Any] = [
        "CFBundleIdentifier": "example.meet",
        "CFBundleURLTypes": [["CFBundleURLSchemes": ["example.meet", "msauth.example.meet", "com.googleusercontent.apps.123-example"]]],
        "PichiCalendar.google": "123-example.apps.googleusercontent.com",
        "PichiCalendar.outlook": "11111111-1111-4111-a111-111111111111",
        "PichiCalendar.yandex": String(repeating: "a", count: 32),
    ]
    static let clients = DirectCalendarClient.configured(info: configuration)
    static let token = #"{"access_token":"fixture","token_type":"Bearer","expires_in":3600,"refresh_token":"renew"}"#
    static let lists = #"{"items":[{"id":"first@example.invalid","summary":"Calendar A"},{"id":"second","summary":"Calendar B"}]}"#
    static let google = #"""
    {"items":[
    {"id":"one","iCalUID":"private@example.invalid","summary":"Synthetic","start":{"dateTime":"2026-03-08T03:30:00-07:00"},
     "end":{"dateTime":"2026-03-08T04:00:00-07:00"},"conferenceData":{"entryPoints":[{"entryPointType":"video","uri":"https://meet.google.com/abc-defg-hij?private=value"}]}},
    {"id":"two","start":{"dateTime":"2026-03-08T11:30:00Z"},"end":{"dateTime":"2026-03-08T12:00:00Z"},"status":"cancelled","hangoutLink":"https://meet.google.com/abc-defg-hij"},
    {"id":"three","start":{"dateTime":"2026-03-08T09:30:00Z"},"end":{"dateTime":"2026-03-08T10:00:00Z"},"attendees":[{"self":true,"responseStatus":"declined"}],"hangoutLink":"https://meet.google.com/abc-defg-hij"},
    {"id":"four","start":{"date":"2026-03-08"},"end":{"date":"2026-03-09"},"hangoutLink":"https://meet.google.com/abc-defg-hij"},
    {"id":"five","start":{"dateTime":"2026-03-08T09:30:00Z"},"end":{"dateTime":"2026-03-08T10:00:00Z"},"description":"https://meet.google.com"},
    {"id":"six","start":{"dateTime":"2026-03-08T09:30:00Z"},"end":{"dateTime":"2026-03-08T10:00:00Z"},"conferenceData":{"entryPoints":[{"entryPointType":"phone","uri":"https://meet.google.com/abc-defg-hij"}]}}
    ]}
    """#
    static let outlook = #"""
    {"value":[
    {"id":"exception","subject":"Moved","type":"exception","originalStart":"2026-03-08T06:00:00Z","start":{"dateTime":"2026-03-08T10:30:00.0000000","timeZone":"UTC"},
     "end":{"dateTime":"2026-03-08T11:00:00.0000000","timeZone":"UTC"},"onlineMeeting":{"joinUrl":"https://teams.microsoft.com/meet/1234567890?p=discard"}},
    {"id":"declined","responseStatus":{"response":"declined"},"start":{"dateTime":"2026-03-08T09:00:00Z"},"end":{"dateTime":"2026-03-08T10:00:00Z"},"body":{"content":"https://meet.google.com/abc-defg-hij"}},
    {"id":"cancelled","isCancelled":true,"start":{"dateTime":"2026-03-08T10:00:00Z"},"end":{"dateTime":"2026-03-08T10:30:00Z"},"location":{"displayName":"https://meet.google.com/abc-defg-hij"}}
    ]}
    """#
    static let yandex = #"""
    {"items":[
    {"event_id":"series","calendars":[{"calendar_id":"layer"}],"summary":"Repeat","start":{"date_time":"2026-03-08T13:30:00","time_zone":"Europe/Moscow"},
     "end":{"date_time":"2026-03-08T14:00:00","time_zone":"Europe/Moscow"},"conference":{"conference_data":{"connections":[{"type":"VIDEO","uri":"https://telemost.yandex.ru/j/1234567890"}]}}},
    {"event_id":"series","calendars":[{"calendar_id":"layer"}],"summary":"Repeat","recurrence_id":"2026-03-09T10:30:00Z","start":{"date_time":"2026-03-09T15:30:00","time_zone":"Europe/Moscow"},
     "end":{"date_time":"2026-03-09T16:00:00","time_zone":"Europe/Moscow"},"description":"https://telemost.yandex.ru/j/1234567890"}
    ]}
    """#

    static func settings() -> SettingsStore {
        SettingsStore(defaults: CalendarMemoryDefaults(), initializeDesktop: false)
    }

    static func connection(http: CalendarTestHTTP, apple: CalendarTestApple, browser: CalendarTestBrowser, vault: CalendarTestCredentials, settings: SettingsStore) -> MeetingCalendarConnection {
        MeetingCalendarConnection(provider: apple, settings: settings, clients: self.clients, browser: browser) { account, client in
            DirectCalendarReader(account: account, client: client, credentials: vault, http: http)
        }
    }
}

@MainActor
final class DirectCalendarTests: XCTestCase {
    private typealias Fixture = DirectCalendarFixtures

    private var start: Date { Date(timeIntervalSince1970: 1_772_928_000) }
    private var end: Date { self.start.addingTimeInterval(172_800) }

    func testSignedNativeConfigurationAndMissingOrInvalidCallbacks() {
        XCTAssertEqual(Fixture.clients.count, 3)
        XCTAssertEqual(Fixture.clients[.google]?.redirect.absoluteString, "com.googleusercontent.apps.123-example:/oauth2redirect")
        XCTAssertEqual(Fixture.clients[.outlook]?.redirect.absoluteString, "msauth.example.meet://auth")
        XCTAssertEqual(Fixture.clients[.yandex]?.redirect.absoluteString, "example.meet://calendar-yandex")
        var info = Fixture.configuration
        info["CFBundleURLTypes"] = []
        XCTAssertTrue(DirectCalendarClient.configured(info: info).isEmpty)
        info = Fixture.configuration
        info["PichiCalendar.google"] = "$(MISSING)"
        info["PichiCalendar.outlook"] = "https://invalid.example"
        info["PichiCalendar.yandex"] = ""
        XCTAssertTrue(DirectCalendarClient.configured(info: info).isEmpty)
    }

    func testConnectionSelectionNextAndRemovalWithoutEventKitPermission() async throws {
        let apple = CalendarTestApple()
        let vault = CalendarTestCredentials()
        let browser = CalendarTestBrowser()
        let http = CalendarTestHTTP([Fixture.token, Fixture.lists, Fixture.google, Fixture.google, Fixture.google])
        let settings = Fixture.settings()
        let connection = Fixture.connection(http: http, apple: apple, browser: browser, vault: vault, settings: settings)
        await connection.connectDirect(.google)
        XCTAssertTrue(connection.isConnected)
        XCTAssertFalse(connection.appleConnected)
        XCTAssertFalse(settings.meetingCalendarEnabled)
        XCTAssertEqual(connection.sources.count, 2)
        let before = await connection.next(from: self.start, until: self.end)
        XCTAssertNil(before)
        let requests = await http.requests
        XCTAssertEqual(requests.count, 2)
        let body = try XCTUnwrap(String(data: try XCTUnwrap(requests.first?.httpBody), encoding: .utf8))
        XCTAssertTrue(body.contains("code_verifier="))
        XCTAssertTrue(body.contains("code=synthetic%2Bexample"))
        XCTAssertFalse(body.contains("client_secret"))
        XCTAssertTrue(browser.urls.first?.absoluteString.contains("calendar.events.readonly") == true)
        for source in connection.sources {
            XCTAssertFalse(source.id.contains("@"))
            connection.setEnabled(true, for: source.id)
        }
        let events = await connection.invitations(from: self.start, to: self.end, forPrompt: true)
        XCTAssertEqual(events.count, 1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.start.ISO8601Format(), "2026-03-08T10:30:00Z")
        XCTAssertEqual(event.callLinks, [.init(service: .googleMeet, room: "abc-defg-hij")])
        XCTAssertTrue(event.attendees.isEmpty)
        let persisted = try XCTUnwrap(String(data: JSONEncoder().encode(event), encoding: .utf8))
        XCTAssertFalse(persisted.contains("private"))
        XCTAssertFalse(persisted.contains("example.invalid"))
        connection.setEnabled(false, for: try XCTUnwrap(connection.sources.last).id)
        let next = await connection.next(from: self.start, until: self.end)
        XCTAssertEqual(next?.title, "Synthetic")
        let sent = await http.requests
        XCTAssertEqual(sent.count, 5)
        XCTAssertTrue(sent[2].url?.absoluteString.contains("first%40example.invalid") == true)
        XCTAssertTrue(sent[2].url?.absoluteString.contains("singleEvents=true") == true)
        XCTAssertEqual(sent[2].value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertEqual(apple.requests, 0)
        XCTAssertEqual(apple.eventsRead, 0)
        let account = try XCTUnwrap(connection.accounts.first)
        await connection.disconnectDirect(account)
        XCTAssertNil(vault.stored)
        XCTAssertFalse(connection.isConnected)
        let stopped = await http.stopped
        XCTAssertTrue(stopped)
    }

    func testOutlookAndYandexExpandedOccurrencesKeepActualStartAndOnlyVideoRooms() async throws {
        for provider in [DirectCalendarProvider.outlook, .yandex] {
            let outlook = provider == .outlook
            let catalog = outlook ? #"{"value":[{"id":"layer","name":"Work"}]}"# : #"{"items":[{"calendar_id":"layer","name":"Work"}]}"#
            let http = CalendarTestHTTP([Fixture.token, catalog, outlook ? Fixture.outlook : Fixture.yandex])
            let connection = Fixture.connection(http: http, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: CalendarTestCredentials(), settings: Fixture.settings())
            await connection.connectDirect(provider)
            let source = try XCTUnwrap(connection.sources.first)
            connection.setEnabled(true, for: source.id)
            let results = await connection.invitations(from: self.start, to: self.end)
            XCTAssertEqual(results.count, outlook ? 1 : 2)
            XCTAssertEqual(results.first?.start.ISO8601Format(), "2026-03-08T10:30:00Z")
            XCTAssertEqual(results.first?.callLinks?.first?.service, outlook ? .teams : .yandexTelemost)
            if !outlook {
                XCTAssertNotEqual(results.first?.id, results.last?.id)
                XCTAssertEqual(results.last?.start.ISO8601Format(), "2026-03-09T12:30:00Z")
            }
            let requests = await http.requests
            let eventRequest = try XCTUnwrap(requests.last)
            XCTAssertEqual(eventRequest.value(forHTTPHeaderField: "Authorization"), outlook ? "Bearer fixture" : "OAuth fixture")
            XCTAssertTrue(eventRequest.url?.absoluteString.contains(outlook ? "/calendars/layer/calendarView" : "include_declined_events=false") == true)
        }
    }

    func testCancelAndWrongStateNeverExchangeOrPersist() async {
        for cancel in [true, false] {
            let http = CalendarTestHTTP([])
            let browser = CalendarTestBrowser()
            let vault = CalendarTestCredentials()
            browser.cancelSignIn = cancel
            browser.wrongState = !cancel
            let connection = Fixture.connection(http: http, apple: CalendarTestApple(), browser: browser, vault: vault, settings: Fixture.settings())
            await connection.connectDirect(.google)
            XCTAssertNil(connection.connecting)
            XCTAssertEqual(connection.directError == nil, cancel)
            XCTAssertFalse(connection.isConnected)
            XCTAssertNil(vault.stored)
            let requests = await http.requests
            XCTAssertTrue(requests.isEmpty)
        }
    }

    func testDisconnectedOrConcealedProfileCannotDeliverLateRead() async throws {
        for disconnect in [true, false] {
            let http = CalendarTestHTTP([Fixture.token, Fixture.lists, Fixture.google], delayed: true)
            let vault = CalendarTestCredentials()
            let connection = Fixture.connection(http: http, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: vault, settings: Fixture.settings())
            await connection.connectDirect(.google)
            connection.setEnabled(true, for: try XCTUnwrap(connection.sources.first).id)
            let read = Task { await connection.next(from: self.start, until: self.end) }
            for _ in 0..<100 {
                if await http.requests.count == 3 { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            if disconnect {
                await connection.disconnectDirect(try XCTUnwrap(connection.accounts.first))
            } else {
                await connection.prepareForProfileChange()
            }
            let result = await read.value
            XCTAssertNil(result)
            XCTAssertTrue(connection.accounts.isEmpty)
            XCTAssertTrue(connection.sources.isEmpty)
            XCTAssertEqual(vault.stored == nil, disconnect)
        }
    }

    func testBadPaginationNeverSendsTokenToAnotherHostAndAppleRemainsAvailable() async throws {
        let apple = CalendarTestApple()
        apple.permission = .granted
        apple.invites = [MeetingCalendarEvent(id: "local", calendarID: "apple", title: "Local", start: self.start.addingTimeInterval(100), end: self.end, callLinks: [.init(service: .zoom, room: "1234567890")], attendees: [])]
        let settings = Fixture.settings()
        settings.meetingCalendarEnabled = true
        let http = CalendarTestHTTP([Fixture.token, #"{"value":[{"id":"layer","name":"Work"}]}"#, #"{"value":[],"@odata.nextLink":"https://other.invalid/path"}"#])
        let connection = Fixture.connection(http: http, apple: apple, browser: CalendarTestBrowser(), vault: CalendarTestCredentials(), settings: settings)
        await connection.connectDirect(.outlook)
        connection.setEnabled(true, for: try XCTUnwrap(connection.sources.first).id)
        let result = await connection.next(from: self.start, until: self.end)
        XCTAssertEqual(result?.title, "Local")
        XCTAssertEqual(connection.unavailable.count, 1)
        let requests = await http.requests
        XCTAssertEqual(requests.count, 3)
        connection.disconnect()
        XCTAssertTrue(connection.isConnected)
        XCTAssertFalse(connection.appleConnected)
    }

    func testFourSourcesMergeOneRoomButKeepNextOccurrenceAndPreferredTitle() async throws {
        let apple = CalendarTestApple()
        apple.permission = .granted
        let settings = Fixture.settings()
        settings.meetingCalendarEnabled = true
        let google = CalendarTestHTTP([Fixture.token, Fixture.lists, Fixture.google])
        let graphRoom = Fixture.outlook.replacingOccurrences(of: "teams.microsoft.com/meet/1234567890", with: "meet.google.com/abc-defg-hij")
        let outlook = CalendarTestHTTP([Fixture.token, #"{"value":[{"id":"layer","name":"Work"}]}"#, graphRoom])
        let telemost = Fixture.yandex.replacingOccurrences(of: "telemost.yandex.ru/j/1234567890", with: "meet.google.com/abc-defg-hij")
        let yandex = CalendarTestHTTP([Fixture.token, #"{"items":[{"calendar_id":"layer","name":"Team"}]}"#, telemost])
        let connection = MeetingCalendarConnection(provider: apple, settings: settings, clients: Fixture.clients, browser: CalendarTestBrowser()) { account, client in
            let http = account.provider == .google ? google : (account.provider == .outlook ? outlook : yandex)
            return DirectCalendarReader(account: account, client: client, credentials: CalendarTestCredentials(), http: http)
        }
        for provider in DirectCalendarProvider.allCases {
            await connection.connectDirect(provider)
            let account = try XCTUnwrap(connection.accounts.last)
            let calendar = try XCTUnwrap(connection.directSources[account.id]?.first)
            connection.setEnabled(true, for: calendar.id)
            if provider == .outlook { settings.meetingCalendarOrder = [calendar.id] }
        }
        let time = self.start.addingTimeInterval(37_800)
        let room = MeetingCallLink(service: .googleMeet, room: "abc-defg-hij")
        apple.invites = [
            MeetingCalendarEvent(id: "copy", calendarID: "apple", title: "Local", start: time, end: time.addingTimeInterval(1_800), callLinks: [room], attendees: []),
        ]
        let events = await connection.invitations(from: self.start, to: self.end)
        XCTAssertEqual(events.map(\.title), ["Moved", "Repeat"])
        XCTAssertEqual(MeetingCalendarEventMatcher.match(events: events, recordingStart: time, call: room), .matched(try XCTUnwrap(events.first)))
        XCTAssertTrue(connection.unavailable.isEmpty)
    }

    func testMovedExceptionSuppressesOnlyTheOldCopyOfTheSameOccurrence() async throws {
        let changed = Fixture.google.replacingOccurrences(
            of: #""summary":"Synthetic""#,
            with: #""summary":"Synthetic","originalStartTime":{"dateTime":"2026-03-08T09:30:00Z"}"#
        )
        let http = CalendarTestHTTP([Fixture.token, Fixture.lists, changed])
        let apple = CalendarTestApple()
        apple.permission = .granted
        let settings = Fixture.settings()
        settings.meetingCalendarEnabled = true
        let connection = Fixture.connection(http: http, apple: apple, browser: CalendarTestBrowser(), vault: CalendarTestCredentials(), settings: settings)
        await connection.connectDirect(.google)
        connection.setEnabled(true, for: try XCTUnwrap(connection.sources.first).id)
        let old = self.start.addingTimeInterval(34_200)
        for date in [old, old.addingTimeInterval(86_400)] {
            let summary = MeetingInviteSummary(id: "private@example.invalid", title: "Stale", start: date, end: date.addingTimeInterval(60))
            let invite = EventKitMeetingCalendarProvider.invitation(
                summary,
                calendarID: "local",
                allDay: false,
                cancelled: false,
                declined: false,
                fields: ["https://meet.google.com/abc-defg-hij"]
            )
            apple.invites.append(try XCTUnwrap(invite))
        }
        let events = await connection.invitations(from: self.start, to: self.end)
        XCTAssertEqual(Set(events.map(\.start)), [old.addingTimeInterval(3_600), old.addingTimeInterval(86_400)])
    }

    func testSelectionRestoresWithoutLoginAndRotatedTokenIsStoredBeforeUse() async throws {
        let settings = Fixture.settings()
        let apple = CalendarTestApple()
        let vault = CalendarTestCredentials()
        let browser = CalendarTestBrowser()
        let http = CalendarTestHTTP([Fixture.token, Fixture.lists])
        let first = Fixture.connection(http: http, apple: apple, browser: browser, vault: vault, settings: settings)
        await first.connectDirect(.google)
        let source = try XCTUnwrap(first.sources.first)
        first.setEnabled(true, for: source.id)
        await first.prepareForProfileChange()
        let grant = try XCTUnwrap(vault.stored)
        vault.stored = DirectCalendarGrant(clientID: grant.clientID, access: grant.access, refresh: grant.refresh, expires: .distantPast)
        let nextHTTP = CalendarTestHTTP([
            #"{"access_token":"updated","token_type":"bearer","expires_in":3599,"refresh_token":"rotated"}"#,
            #"{"items":[],"nextPageToken":"ab+c"}"#, Fixture.lists, #"{"items":[],"nextPageToken":"next"}"#, Fixture.google,
        ])
        let second = Fixture.connection(http: nextHTTP, apple: apple, browser: browser, vault: vault, settings: settings)
        XCTAssertEqual(second.selected, [source.id])
        let result = await second.next(from: self.start, until: self.end)
        XCTAssertEqual(result?.title, "Synthetic")
        XCTAssertEqual(vault.stored?.refresh, "rotated")
        XCTAssertEqual(browser.urls.count, 1)
        let requests = await nextHTTP.requests
        XCTAssertEqual(requests.count, 5)
        let refresh = try XCTUnwrap(requests.first?.httpBody)
        XCTAssertTrue(try XCTUnwrap(String(data: refresh, encoding: .utf8)).contains("grant_type=refresh_token"))
        XCTAssertTrue(requests.contains { $0.url?.absoluteString.contains("pageToken=ab%2Bc") == true })
        XCTAssertTrue(requests.last?.url?.absoluteString.contains("pageToken=next") == true)
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer updated")
        let defaults = try XCTUnwrap(settings.defaults as? CalendarMemoryDefaults)
        for data in defaults.values.values.compactMap({ $0 as? Data }) {
            let text = try XCTUnwrap(String(data: data, encoding: .utf8))
            XCTAssertFalse(text.contains("@"))
            XCTAssertFalse(text.contains("Calendar A"))
            XCTAssertFalse(text.contains("fixture"))
            XCTAssertFalse(text.contains("renew"))
        }
    }

    func testFailedCalendarDoesNotEraseOtherSelectedCalendarOrLeaveStaleValues() async throws {
        let http = CalendarTestHTTP([Fixture.token, Fixture.lists, "bad response", Fixture.google, #"{"items":[]}"#, #"{"items":[]}"#])
        let connection = Fixture.connection(http: http, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: CalendarTestCredentials(), settings: Fixture.settings())
        await connection.connectDirect(.google)
        for source in connection.sources { connection.setEnabled(true, for: source.id) }
        let result = await connection.next(from: self.start, until: self.end)
        XCTAssertEqual(result?.title, "Synthetic")
        XCTAssertEqual(connection.unavailable.count, 1)
        let fresh = await connection.next(from: self.start, until: self.end)
        XCTAssertNil(fresh)
        XCTAssertTrue(connection.unavailable.isEmpty)
    }

    func testKeychainFailureCanBeRetriedWithoutContinuingToRead() async throws {
        let http = CalendarTestHTTP([Fixture.token, Fixture.lists])
        let vault = CalendarTestCredentials()
        let settings = Fixture.settings()
        let connection = Fixture.connection(http: http, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: vault, settings: settings)
        await connection.connectDirect(.google)
        connection.setEnabled(true, for: try XCTUnwrap(connection.sources.first).id)
        let account = try XCTUnwrap(connection.accounts.first)
        vault.refusal = true
        await connection.disconnectDirect(account)
        XCTAssertNotNil(connection.directError)
        XCTAssertNotNil(vault.stored)
        let result = await connection.next(from: self.start, until: self.end)
        XCTAssertNil(result)
        let requests = await http.requests
        XCTAssertEqual(requests.count, 2)
        await connection.prepareForProfileChange()
        let retryHTTP = CalendarTestHTTP([])
        let retry = Fixture.connection(http: retryHTTP, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: vault, settings: settings)
        await retry.refresh()
        let retryRequests = await retryHTTP.requests
        XCTAssertTrue(retryRequests.isEmpty)
        XCTAssertTrue(retry.selected.isEmpty)
        vault.refusal = false
        await retry.disconnectDirect(account)
        XCTAssertNil(retry.directError)
        XCTAssertNil(vault.stored)
        XCTAssertTrue(retry.accounts.isEmpty)
    }

    func testNoProviderOrConsentMeansNoAccountOrAppleCalendarRead() async {
        let apple = CalendarTestApple()
        apple.permission = .granted
        let browser = CalendarTestBrowser()
        let connection = MeetingCalendarConnection(provider: apple, settings: Fixture.settings(), browser: browser)
        await connection.refresh()
        for provider in DirectCalendarProvider.allCases { await connection.connectDirect(provider) }
        let events = await connection.invitations(from: self.start, to: self.end)
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(browser.urls.isEmpty)
        XCTAssertEqual(apple.requests, 0)
        XCTAssertEqual(apple.calendarsRead, 0)
        XCTAssertEqual(apple.eventsRead, 0)
    }

    func testCancellingAnActiveSignInJoinsItBeforeAllowingAnotherAttempt() async throws {
        let http = CalendarTestHTTP([Fixture.token, Fixture.lists])
        let vault = CalendarTestCredentials()
        let browser = CalendarTestBrowser()
        browser.wait = true
        let connection = Fixture.connection(http: http, apple: CalendarTestApple(), browser: browser, vault: vault, settings: Fixture.settings())
        let task = Task { await connection.connectDirect(.google) }
        for _ in 0..<200 {
            if !browser.urls.isEmpty { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(connection.connecting, .google)
        await connection.connectDirect(.outlook)
        XCTAssertEqual(browser.urls.count, 1)
        connection.cancelConnection()
        await task.value
        XCTAssertNil(connection.connecting)
        XCTAssertNil(connection.directError)
        XCTAssertFalse(connection.isConnected)
        let sent = await http.requests
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNil(vault.stored)
    }

    func testExpiredYandexGrantNeverUsesAClientSecretOrSilentlySwitchesToAnotherAccount() async throws {
        let id = try XCTUnwrap(Fixture.clients[.yandex]?.clientID)
        let account = DirectCalendarAccount(id: UUID(), provider: .yandex, number: 1)
        let vault = CalendarTestCredentials()
        let http = CalendarTestHTTP([])
        let reader = DirectCalendarReader(account: account, client: Fixture.clients[.yandex], credentials: vault, http: http)
        for client in [id, "different"] {
            vault.stored = DirectCalendarGrant(clientID: client, access: "synthetic", refresh: "fixture", expires: client == id ? .distantPast : .distantFuture)
            do {
                _ = try await reader.calendars()
                XCTFail("Must ask to sign in again")
            } catch {
                XCTAssertEqual(error as? AccountError, .reauthenticationRequired)
            }
        }
        let requests = await http.requests
        XCTAssertTrue(requests.isEmpty)
        try await reader.stop(removing: false)
    }

    func testIncompleteScopesOrUnusableCatalogNeverLeaveAnAccount() async {
        for replies in [
            [#"{"access_token":"fixture","token_type":"bearer","expires_in":3600,"scope":"openid"}"#],
            [Fixture.token, #"{"items":[]}"#],
            [Fixture.token, "bad response"],
        ] {
            let http = CalendarTestHTTP(replies)
            let vault = CalendarTestCredentials()
            let connection = Fixture.connection(http: http, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: vault, settings: Fixture.settings())
            await connection.connectDirect(.google)
            XCTAssertFalse(connection.isConnected)
            XCTAssertTrue(connection.sources.isEmpty)
            XCTAssertNotNil(connection.directError)
            XCTAssertNil(vault.stored)
            let requests = await http.requests
            XCTAssertEqual(requests.count, replies.count)
        }
    }
}
#endif
