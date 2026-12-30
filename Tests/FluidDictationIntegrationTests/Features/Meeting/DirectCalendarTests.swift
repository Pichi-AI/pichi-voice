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
    private(set) var cancelledRequests = 0
    private var replies: [String]
    private let delayed: Bool
    private let failures: [Int: AccountError]

    init(_ replies: [String], delayed: Bool = false, failures: [Int: AccountError] = [:]) {
        self.replies = replies
        self.delayed = delayed
        self.failures = failures
    }

    func request(_ request: URLRequest) async throws -> Data {
        self.requests.append(request)
        if let failure = self.failures[self.requests.count] { throw failure }
        guard !self.replies.isEmpty else { throw AccountError.networkUnavailable }
        if self.delayed, self.requests.count == 3 {
            do { try await Task.sleep(for: .milliseconds(180)) } catch {
                self.cancelledRequests += 1
                throw error
            }
        }
        return Data(self.replies.removeFirst().utf8)
    }

    func shutdown() { self.stopped = true }
}

/// Simulates both cooperative URLSession requests and a late, non-cancellable reply.
private actor CalendarDelayedHTTP: AccountHTTPRequesting {
    enum Delay { case catalog, refresh, first, second, authorizationCheck, neither }
    private let delay: Delay
    private let duration: Duration
    private let cooperative: Bool
    private let token: String
    private let catalog: String
    private let events: String
    private(set) var inflight = 0
    private(set) var cancelled = 0
    private(set) var starts = [String]()

    @MainActor
    init(_ delay: Delay, duration: Duration = .seconds(4), cooperative: Bool = false) {
        self.delay = delay
        self.duration = duration
        self.cooperative = cooperative
        self.token = DirectCalendarFixtures.token
        self.catalog = DirectCalendarFixtures.lists
        self.events = DirectCalendarFixtures.google
    }

    func request(_ request: URLRequest) async throws -> Data {
        let path = request.url?.path ?? ""
        let kind: Delay
        let response: String
        if path.hasSuffix("/calendarList") {
            kind = .catalog
            response = self.catalog
        } else if path.hasSuffix("/token") {
            kind = .refresh
            response = self.token
        } else {
            kind = path.contains("second") ? .second : .first
            response = self.events
        }
        self.starts.append(path)
        self.inflight += 1
        defer {
            self.inflight -= 1
            if Task.isCancelled { self.cancelled += 1 }
        }
        if self.delay == .authorizationCheck {
            if kind == .first { throw AccountError.reauthenticationRequired }
            if kind == .second { try await Task.sleep(for: .milliseconds(250)) }
            if kind == .catalog, self.starts.count > 2 { try await Task.sleep(for: self.duration) }
        } else if kind == self.delay {
            if self.cooperative {
                try await Task.sleep(for: self.duration)
            } else {
                let delay = self.duration
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18) {
                        continuation.resume()
                    }
                }
            }
        }
        return Data(response.utf8)
    }

    func shutdown() {}
}

private actor CalendarRequestMeter: AccountHTTPRequesting {
    private(set) var peak = 0
    private(set) var active = 0
    private(set) var starts = [ContinuousClock.Instant]()
    func request(_ request: URLRequest) async throws -> Data {
        self.active += 1
        defer { self.active -= 1 }
        self.peak = max(self.peak, self.active)
        self.starts.append(.now)
        let url = try XCTUnwrap(request.url)
        if url.host == "graph.microsoft.com" {
            try await Task.sleep(for: .milliseconds(75))
            return Data(#"{"value":[]}"#.utf8)
        }
        if url.path.hasSuffix("/events"), !url.absoluteString.contains("iteration_key=") {
            return Data(#"{"items":[],"iteration_key":"second"}"#.utf8)
        }
        return Data(#"{"items":[]}"#.utf8)
    }

    func shutdown() {}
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
    {"id":"exception","subject":"Moved","type":"exception","isCancelled":false,"isAllDay":false,"responseStatus":{"response":"accepted"},
     "originalStart":"2026-03-08T06:00:00Z","start":{"dateTime":"2026-03-08T10:30:00.0000000","timeZone":"UTC"},
     "end":{"dateTime":"2026-03-08T11:00:00.0000000","timeZone":"UTC"},"onlineMeeting":{"joinUrl":"https://teams.microsoft.com/meet/1234567890?p=discard"}},
    {"id":"declined","type":"singleInstance","isCancelled":false,"isAllDay":false,
     "responseStatus":{"response":"declined"},"start":{"dateTime":"2026-03-08T09:00:00Z"},"end":{"dateTime":"2026-03-08T10:00:00Z"},"body":{"content":"https://meet.google.com/abc-defg-hij"}},
    {"id":"cancelled","isCancelled":true,"isAllDay":false,"type":"singleInstance","responseStatus":{"response":"accepted"},
     "start":{"dateTime":"2026-03-08T10:00:00Z"},"end":{"dateTime":"2026-03-08T10:30:00Z"},"location":{"displayName":"https://meet.google.com/abc-defg-hij"}}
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

    static func connection(http: any AccountHTTPRequesting, apple: CalendarTestApple, browser: CalendarTestBrowser, vault: CalendarTestCredentials, settings: SettingsStore) -> MeetingCalendarConnection {
        MeetingCalendarConnection(provider: apple, settings: settings, clients: self.clients, makeBrowser: { _ in browser }) { account, client in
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
        XCTAssertTrue(sent[2...3].contains { $0.url?.absoluteString.contains("first%40example.invalid") == true })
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
            for _ in 0..<500 {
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
        let connection = MeetingCalendarConnection(provider: apple, settings: settings, clients: Fixture.clients, makeBrowser: { _ in CalendarTestBrowser() }) { account, client in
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

    func testRejectedEventsAndCatalogRetireOnlyThatAccountUntilExplicitDisconnect() async throws {
        let apple = CalendarTestApple()
        let vault = CalendarTestCredentials()
        let browser = CalendarTestBrowser()
        let settings = Fixture.settings()
        let http = CalendarTestHTTP(
            [Fixture.token, Fixture.lists, Fixture.google],
            failures: [4: .reauthenticationRequired, 5: .reauthenticationRequired]
        )
        let connection = Fixture.connection(http: http, apple: apple, browser: browser, vault: vault, settings: settings)
        await connection.connectDirect(.google)
        let id = try XCTUnwrap(connection.sources.first?.id)
        connection.setEnabled(true, for: id)
        let original = try XCTUnwrap(connection.accounts.first)
        let first = await connection.invitations(from: self.start, to: self.end)
        let previous = try XCTUnwrap(first.first)
        XCTAssertTrue(connection.acceptsRecordingEvent(previous))
        let invalid = await connection.invitations(from: self.start, to: self.end)
        XCTAssertTrue(invalid.isEmpty)
        XCTAssertEqual(connection.needsSignIn, [original.id])
        XCTAssertTrue(connection.sources.isEmpty)
        XCTAssertTrue(connection.selected.isEmpty)
        XCTAssertFalse(connection.recordingCalendarEnabled)
        XCTAssertFalse(connection.acceptsRecordingEvent(previous))
        XCTAssertEqual(connection.accounts, [original], "A transport rejection must not erase preferences")
        XCTAssertNotNil(vault.stored)
        await connection.refresh()
        _ = await connection.invitations(from: self.start, to: self.end)
        let requests = await http.requests
        XCTAssertEqual(requests.count, 5)
        XCTAssertEqual(requests.last?.url?.lastPathComponent, "calendarList")
        let stopped = await http.stopped
        XCTAssertTrue(stopped)
        await connection.prepareForProfileChange()
        XCTAssertTrue(connection.needsSignIn.isEmpty)
        let nextHTTP = CalendarTestHTTP([])
        let restored = Fixture.connection(http: nextHTTP, apple: apple, browser: browser, vault: vault, settings: settings)
        await restored.refresh()
        _ = await restored.invitations(from: self.start, to: self.end)
        XCTAssertEqual(restored.needsSignIn, [original.id])
        XCTAssertFalse(restored.isEnabled(id))
        let restoredRequests = await nextHTTP.requests
        XCTAssertTrue(restoredRequests.isEmpty)
        XCTAssertEqual(browser.urls.count, 1)
        await restored.disconnectDirect(original)
        XCTAssertTrue(restored.accounts.isEmpty)
        XCTAssertTrue(restored.needsSignIn.isEmpty)
        XCTAssertNil(vault.stored)
    }

    func testExpiredOrRejectedRefreshPausesWithoutLoginOrLosingOtherCalendars() async throws {
        for provider in [DirectCalendarProvider.google, .yandex] {
            let browser = CalendarTestBrowser()
            let vault = CalendarTestCredentials()
            let failed = CalendarTestHTTP([Fixture.token, Fixture.lists], failures: [3: .reauthenticationRequired])
            let working = CalendarTestHTTP([Fixture.token, #"{"value":[{"id":"work","name":"Work"}]}"#, Fixture.outlook], delayed: true)
            let connection = MeetingCalendarConnection(
                provider: CalendarTestApple(), settings: Fixture.settings(), clients: Fixture.clients, makeBrowser: { _ in browser }
            ) { account, client in
                DirectCalendarReader(
                    account: account,
                    client: client,
                    credentials: account.provider == provider ? vault : CalendarTestCredentials(),
                    http: account.provider == provider ? failed : working
                )
            }
            await connection.connectDirect(provider)
            let broken = try XCTUnwrap(connection.accounts.first)
            let source = try XCTUnwrap(connection.sources.first)
            connection.setEnabled(true, for: source.id)
            await connection.connectDirect(.outlook)
            let other = try XCTUnwrap(connection.sources.last)
            connection.setEnabled(true, for: other.id)
            let old = try XCTUnwrap(vault.stored)
            vault.stored = DirectCalendarGrant(clientID: old.clientID, access: old.access, refresh: old.refresh, expires: .distantPast)
            let batch = await connection.recordingInvitations(from: self.start, to: self.end, finishing: false, excluding: [], order: [])
            XCTAssertEqual(batch?.events.map(\.calendarID), [other.id])
            XCTAssertEqual(connection.needsSignIn, [broken.id])
            XCTAssertEqual(connection.sources, [other])
            XCTAssertEqual(connection.selected, [other.id])
            XCTAssertTrue(connection.recordingCalendarEnabled)
            let requests = await failed.requests
            XCTAssertEqual(requests.count, provider == .yandex ? 2 : 3)
            if provider == .google { XCTAssertEqual(requests.last?.url?.lastPathComponent, "token") }
            XCTAssertEqual(browser.urls.count, 2)
            await connection.prepareForProfileChange()
        }
    }

    func testCatalogRejectionBlocksInFlightResultsAndDoesNotRetireNewLogin() async throws {
        let vault = CalendarTestCredentials()
        let browser = CalendarTestBrowser()
        let first = CalendarTestHTTP([Fixture.token, Fixture.lists, Fixture.google], delayed: true, failures: [4: .reauthenticationRequired])
        let second = CalendarTestHTTP([Fixture.token, Fixture.lists, Fixture.google])
        var isFirstAttempt = true
        let connection = MeetingCalendarConnection(
            provider: CalendarTestApple(), settings: Fixture.settings(), clients: Fixture.clients, makeBrowser: { _ in browser }
        ) { account, client in
            defer { isFirstAttempt = false }
            return DirectCalendarReader(account: account, client: client, credentials: vault, http: isFirstAttempt ? first : second)
        }
        await connection.connectDirect(.google)
        let account = try XCTUnwrap(connection.accounts.first)
        connection.setEnabled(true, for: try XCTUnwrap(connection.sources.first).id)
        let pending = Task { await connection.invitations(from: self.start, to: self.end) }
        for _ in 0..<200 {
            if await first.requests.count == 3 { break }
            try await Task.sleep(for: .milliseconds(4))
        }
        await connection.refresh()
        XCTAssertEqual(connection.needsSignIn, [account.id])
        let retired = await pending.value
        XCTAssertTrue(retired.isEmpty)
        XCTAssertTrue(connection.sources.isEmpty)
        XCTAssertEqual(browser.urls.count, 1)
        await connection.disconnectDirect(account)
        XCTAssertNil(vault.stored)
        await connection.connectDirect(.google)
        XCTAssertTrue(connection.needsSignIn.isEmpty)
        XCTAssertTrue(connection.selected.isEmpty)
        XCTAssertEqual(browser.urls.count, 2)
        connection.setEnabled(true, for: try XCTUnwrap(connection.sources.first).id)
        let next = await connection.next(from: self.start, until: self.end)
        XCTAssertEqual(next?.title, "Synthetic")
    }

    func testRemovedCalendarCannotBeLinkedFromEarlierChoicesButNetworkFailurePreservesSelection() async throws {
        let onlyB = #"{"items":[{"id":"second","summary":"Calendar B"}]}"#
        let http = CalendarTestHTTP(
            [Fixture.token, Fixture.lists, Fixture.google, onlyB, Fixture.google, #"{"items":[]}"#],
            failures: [4: .networkUnavailable]
        )
        let connection = Fixture.connection(
            http: http,
            apple: CalendarTestApple(),
            browser: CalendarTestBrowser(),
            vault: CalendarTestCredentials(),
            settings: Fixture.settings()
        )
        await connection.connectDirect(.google)
        let first = try XCTUnwrap(connection.sources.first)
        let second = try XCTUnwrap(connection.sources.last)
        connection.setEnabled(true, for: first.id)
        let previous = await connection.invitations(from: self.start, to: self.end)
        let event = try XCTUnwrap(previous.first)
        XCTAssertEqual(event.calendarID, first.id)
        connection.setEnabled(true, for: second.id)
        await connection.refresh()
        XCTAssertTrue(connection.acceptsRecordingEvent(event))
        XCTAssertEqual(connection.selected, [first.id, second.id])
        await connection.refresh()
        XCTAssertFalse(connection.acceptsRecordingEvent(event))
        XCTAssertEqual(connection.selected, [second.id])
        let remaining = await connection.invitations(from: self.start, to: self.end)
        XCTAssertEqual(remaining.map(\.calendarID), [second.id])
        XCTAssertTrue(connection.needsSignIn.isEmpty)
        await connection.refresh()
        XCTAssertFalse(connection.recordingCalendarEnabled)
        XCTAssertTrue(connection.selected.isEmpty)
        XCTAssertFalse(connection.acceptsRecordingEvent(try XCTUnwrap(remaining.first)))
        let calls = await http.requests
        XCTAssertEqual(calls.count, 7)
    }

    func testAccountRecheckCannotLeaveARevokedCalendarAvailableToTheRecorder() async throws {
        let onlyB = #"{"items":[{"id":"second","summary":"Calendar B"}]}"#
        let http = CalendarTestHTTP([Fixture.token, Fixture.lists, Fixture.google, onlyB], failures: [4: .reauthenticationRequired])
        let connection = Fixture.connection(
            http: http,
            apple: CalendarTestApple(),
            browser: CalendarTestBrowser(),
            vault: CalendarTestCredentials(),
            settings: Fixture.settings()
        )
        await connection.connectDirect(.google)
        let first = try XCTUnwrap(connection.sources.first)
        connection.setEnabled(true, for: first.id)
        let offered = await connection.invitations(from: self.start, to: self.end)
        let event = try XCTUnwrap(offered.first)
        let result = await connection.invitations(from: self.start, to: self.end)
        XCTAssertTrue(result.isEmpty)
        XCTAssertTrue(connection.isConnected)
        XCTAssertTrue(connection.needsSignIn.isEmpty)
        XCTAssertEqual(connection.sources.map(\.title), ["Calendar B"])
        XCTAssertFalse(connection.acceptsRecordingEvent(event))
        XCTAssertTrue(connection.selected.isEmpty)
        let later = await connection.invitations(from: self.start, to: self.end)
        XCTAssertTrue(later.isEmpty)
        let calls = await http.requests
        XCTAssertEqual(calls.count, 5)
    }

    func testOneInvalidEventQueryAndTransientFailuresPreserveAccessAndSelection() async throws {
        let vault = CalendarTestCredentials()
        let http = CalendarTestHTTP(
            [Fixture.token, Fixture.lists, Fixture.lists, Fixture.google],
            failures: [3: .reauthenticationRequired, 5: .permissionDenied, 6: .networkUnavailable, 7: .networkUnavailable]
        )
        let connection = Fixture.connection(http: http, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: vault, settings: Fixture.settings())
        await connection.connectDirect(.google)
        let source = try XCTUnwrap(connection.sources.first)
        connection.setEnabled(true, for: source.id)
        for _ in 0..<3 {
            let unavailable = await connection.next(from: self.start, until: self.end)
            XCTAssertNil(unavailable)
            XCTAssertTrue(connection.needsSignIn.isEmpty)
            XCTAssertTrue(connection.recordingCalendarEnabled)
        }
        await connection.refresh()
        let recovered = await connection.next(from: self.start, until: self.end)
        XCTAssertEqual(recovered?.title, "Synthetic")
        XCTAssertTrue(connection.unavailable.isEmpty)
        XCTAssertEqual(connection.selected, [source.id])
        XCTAssertNotNil(vault.stored)
        let requests = await http.requests
        XCTAssertEqual(requests.count, 8)
    }

    func testNoProviderOrConsentMeansNoAccountOrAppleCalendarRead() async {
        let apple = CalendarTestApple()
        apple.permission = .granted
        let browser = CalendarTestBrowser()
        let connection = MeetingCalendarConnection(provider: apple, settings: Fixture.settings(), makeBrowser: { _ in browser })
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

    func testPromptRetainsFastCalendarWhenSecondCalendarDoesNotCooperate() async throws {
        let http = CalendarDelayedHTTP(.second)
        let connection = Fixture.connection(http: http, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: CalendarTestCredentials(), settings: Fixture.settings())
        await connection.connectDirect(.google)
        for source in connection.sources { connection.setEnabled(true, for: source.id) }
        let clock = ContinuousClock()
        let began = clock.now
        let result = await connection.invitations(from: self.start, to: self.end, forPrompt: true)
        let elapsed = began.duration(to: clock.now)
        XCTAssertLessThan(elapsed, .milliseconds(3_600))
        XCTAssertEqual(result.map(\.title), ["Synthetic"])
        XCTAssertEqual(result.first?.calendarID, connection.sources.first?.id)
        XCTAssertEqual(connection.unavailable.count, 1)
        await connection.prepareForProfileChange()
        let pending = await http.inflight
        XCTAssertEqual(pending, 0)
    }

    func testSlowAuthorizationCheckKeepsAnotherCalendarsResultAndDoesNotPauseOnCancellation() async throws {
        let http = CalendarDelayedHTTP(.authorizationCheck)
        let connection = Fixture.connection(http: http, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: CalendarTestCredentials(), settings: Fixture.settings())
        await connection.connectDirect(.google)
        for source in connection.sources { connection.setEnabled(true, for: source.id) }
        let events = await connection.invitations(from: self.start, to: self.end, forPrompt: true)
        XCTAssertEqual(events.map(\.calendarID), [try XCTUnwrap(connection.sources.last).id])
        XCTAssertTrue(connection.needsSignIn.isEmpty)
        XCTAssertEqual(connection.selected.count, 2)
        await connection.prepareForProfileChange()
        let cancelled = await http.cancelled
        XCTAssertEqual(cancelled, 1)
    }

    func testPromptDeadlineAlsoAppliesToColdCatalog() async throws {
        let initial = CalendarTestHTTP([Fixture.token, Fixture.lists])
        let settings = Fixture.settings()
        let vault = CalendarTestCredentials()
        let first = Fixture.connection(http: initial, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: vault, settings: settings)
        await first.connectDirect(.google)
        first.setEnabled(true, for: try XCTUnwrap(first.sources.first).id)
        await first.prepareForProfileChange()
        let http = CalendarDelayedHTTP(.catalog, cooperative: true)
        let restored = Fixture.connection(http: http, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: vault, settings: settings)
        let clock = ContinuousClock()
        let began = clock.now
        let result = await restored.invitations(from: self.start, to: self.end, forPrompt: true)
        let elapsed = began.duration(to: clock.now)
        XCTAssertLessThan(elapsed, .milliseconds(3_600))
        XCTAssertTrue(result.isEmpty)
        await restored.prepareForProfileChange()
        let cancelled = await http.cancelled
        XCTAssertEqual(cancelled, 1)
    }

    func testNormalDeadlineRetainsSecondCalendarEvenWhenFirstIsSlow() async throws {
        let http = CalendarDelayedHTTP(.first, duration: .seconds(19), cooperative: true)
        let connection = Fixture.connection(http: http, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: CalendarTestCredentials(), settings: Fixture.settings())
        await connection.connectDirect(.google)
        for source in connection.sources { connection.setEnabled(true, for: source.id) }
        let clock = ContinuousClock()
        let began = clock.now
        let result = await connection.invitations(from: self.start, to: self.end)
        let elapsed = began.duration(to: clock.now)
        XCTAssertLessThan(elapsed, .seconds(16))
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(14_800))
        XCTAssertEqual(result.map(\.title), ["Synthetic"])
        XCTAssertEqual(result.first?.calendarID, connection.sources.last?.id)
        XCTAssertEqual(connection.unavailable.count, 1)
        await connection.prepareForProfileChange()
        let pending = await http.inflight
        let cancelled = await http.cancelled
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(cancelled, 1)
    }

    func testRefreshDeadlineCancelsSoleConsumerButNotAnotherReader() async throws {
        for shared in [false, true] {
            let initial = CalendarTestHTTP([Fixture.token, Fixture.lists])
            let settings = Fixture.settings()
            let vault = CalendarTestCredentials()
            let first = Fixture.connection(http: initial, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: vault, settings: settings)
            await first.connectDirect(.google)
            first.setEnabled(true, for: try XCTUnwrap(first.sources.first).id)
            await first.prepareForProfileChange()
            let grant = try XCTUnwrap(vault.stored)
            vault.stored = DirectCalendarGrant(clientID: grant.clientID, access: grant.access, refresh: grant.refresh, expires: .distantPast)
            let http = CalendarDelayedHTTP(.refresh, duration: .seconds(4), cooperative: true)
            let restored = Fixture.connection(http: http, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: vault, settings: settings)
            let clock = ContinuousClock()
            let began = clock.now
            let prompt = Task { await restored.invitations(from: self.start, to: self.end, forPrompt: true) }
            await Task.yield()
            let concurrent = shared ? Task { await restored.next(from: self.start, until: self.end) } : nil
            let result = await prompt.value
            let elapsed = began.duration(to: clock.now)
            XCTAssertLessThan(elapsed, .milliseconds(3_600))
            XCTAssertTrue(result.isEmpty)
            let card = await concurrent?.value
            XCTAssertEqual(card?.title, shared ? "Synthetic" : nil)
            await restored.prepareForProfileChange()
            let cancelled = await http.cancelled
            let pending = await http.inflight
            let requests = await http.starts
            XCTAssertEqual(requests.filter { $0.hasSuffix("/token") }.count, 1)
            XCTAssertEqual(pending, 0)
            XCTAssertEqual(cancelled, shared ? 0 : 1)
            if !shared { XCTAssertEqual(vault.stored?.expires, .distantPast) }
        }
    }

    func testCancellingReadDoesNotWaitForLateCallbackOrPublishAnything() async throws {
        let http = CalendarDelayedHTTP(.first, duration: .milliseconds(800))
        let connection = Fixture.connection(http: http, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: CalendarTestCredentials(), settings: Fixture.settings())
        await connection.connectDirect(.google)
        connection.setEnabled(true, for: try XCTUnwrap(connection.sources.first).id)
        let read = Task { await connection.invitations(from: self.start, to: self.end) }
        for _ in 0..<200 {
            if await http.inflight == 1 { break }
            try await Task.sleep(for: .milliseconds(4))
        }
        let clock = ContinuousClock()
        let began = clock.now
        read.cancel()
        let result = await read.value
        XCTAssertLessThan(began.duration(to: clock.now), .milliseconds(400))
        XCTAssertTrue(result.isEmpty)
        XCTAssertTrue(connection.unavailable.isEmpty)
        await connection.disconnectDirect(try XCTUnwrap(connection.accounts.first))
        let active = await http.inflight
        XCTAssertEqual(active, 0)
    }

    func testMovedWithoutRoomAndExplicitCancellationRemoveOnlyStaleAppleOccurrenceButDeclineDoesNot() async throws {
        let moved = #"""
        {"items":[{"id":"new","iCalUID":"same","status":"confirmed","originalStartTime":{"dateTime":"2026-03-08T09:00:00Z"},
        "start":{"dateTime":"2026-03-08T11:00:00Z"},"end":{"dateTime":"2026-03-08T11:30:00Z"},"summary":"In person"}]}
        """#
        let cancelled = #"""
        {"value":[{"id":"exception","iCalUId":"same","isCancelled":true,"originalStart":"2026-03-08T09:00:00Z"}]}
        """#
        let declinedGoogle = moved.replacingOccurrences(of: #""status":"confirmed""#, with: #""attendees":[{"self":true,"responseStatus":"declined"}]"#)
        let declinedGraph = #"""
        {"value":[{"id":"declined","iCalUId":"same","isCancelled":false,"isAllDay":false,"type":"exception",
        "originalStart":"2026-03-08T09:00:00Z","responseStatus":{"response":"declined"},
        "start":{"dateTime":"2026-03-08T11:00:00Z"},"end":{"dateTime":"2026-03-08T11:30:00Z"},
        "onlineMeeting":{"joinUrl":"https://meet.google.com/abc-defg-hij"}}]}
        """#
        let instances = [self.start.addingTimeInterval(32_400), self.start.addingTimeInterval(118_800)]
        for (provider, page, suppress) in [(DirectCalendarProvider.google, moved, true), (.outlook, cancelled, true), (.google, declinedGoogle, false), (.outlook, declinedGraph, false)] {
            let apple = CalendarTestApple()
            apple.permission = .granted
            let settings = Fixture.settings()
            settings.meetingCalendarEnabled = true
            apple.invites = try instances.map { date in
                let summary = MeetingInviteSummary(id: "same", title: "Synced", start: date, end: date.addingTimeInterval(1_800))
                return try XCTUnwrap(EventKitMeetingCalendarProvider.invitation(
                    summary,
                    calendarID: "apple",
                    allDay: false,
                    cancelled: false,
                    declined: false,
                    fields: ["https://meet.google.com/abc-defg-hij"]
                ))
            }
            let list = provider == .google ? Fixture.lists : #"{"value":[{"id":"one","name":"Test"}]}"#
            let http = CalendarTestHTTP([Fixture.token, list, page])
            let connection = Fixture.connection(http: http, apple: apple, browser: CalendarTestBrowser(), vault: CalendarTestCredentials(), settings: settings)
            await connection.connectDirect(provider)
            connection.setEnabled(true, for: try XCTUnwrap(connection.sources.first).id)
            let events = await connection.invitations(from: self.start, to: self.end)
            XCTAssertEqual(events.map(\.start), suppress ? [instances[1]] : instances)
            XCTAssertTrue(events.allSatisfy { $0.calendarID == "apple" })
        }
    }

    func testGoogleSparseDeletionAcrossPagesNeverDeletesTheWholeSeries() async throws {
        let first = #"""
        {"items":[
        {"id":"old","iCalUID":"series","start":{"dateTime":"2026-03-08T09:00:00Z"},"end":{"dateTime":"2026-03-08T10:00:00Z"},"hangoutLink":"https://meet.google.com/abc-defg-hij"},
        {"id":"next","iCalUID":"series","start":{"dateTime":"2026-03-09T09:00:00Z"},"end":{"dateTime":"2026-03-09T10:00:00Z"},"hangoutLink":"https://meet.google.com/abc-defg-hij"}
        ],"nextPageToken":"more"}
        """#
        let http = CalendarTestHTTP([Fixture.token, Fixture.lists, first, #"{"items":[{"id":"old","status":"cancelled"}]}"#])
        let connection = Fixture.connection(http: http, apple: CalendarTestApple(), browser: CalendarTestBrowser(), vault: CalendarTestCredentials(), settings: Fixture.settings())
        await connection.connectDirect(.google)
        connection.setEnabled(true, for: try XCTUnwrap(connection.sources.first).id)
        let events = await connection.invitations(from: self.start, to: self.end)
        XCTAssertEqual(events.map { $0.start.ISO8601Format() }, ["2026-03-09T09:00:00Z"])
        let requests = await http.requests
        XCTAssertTrue(requests.last?.url?.absoluteString.contains("showDeleted=true") == true)
    }

    func testIncompleteOrMalformedProviderRowsCannotNameACall() async throws {
        let google = #"""
        {"items":[
        {"id":"self","attendees":[{"self":true}],"start":{"dateTime":"2026-03-08T09:00:00Z"},"end":{"dateTime":"2026-03-08T10:00:00Z"},"hangoutLink":"https://meet.google.com/abc-defg-hij"},
        {"id":"omit","attendeesOmitted":true,"start":{"dateTime":"2026-03-08T09:00:00Z"},"end":{"dateTime":"2026-03-08T10:00:00Z"},"hangoutLink":"https://meet.google.com/abc-defg-hij"},
        {"id":"status","status":"unrecognized","start":{"dateTime":"2026-03-08T09:00:00Z"},"end":{"dateTime":"2026-03-08T10:00:00Z"},"hangoutLink":"https://meet.google.com/abc-defg-hij"},
        {"id":"floating","start":{"dateTime":"2026-03-08T09:00:00"},"end":{"dateTime":"2026-03-08T10:00:00Z"},"hangoutLink":"https://meet.google.com/abc-defg-hij"}
        ]}
        """#
        let graph = #"""
        {"value":[
        {"id":"missing","start":{"dateTime":"2026-03-08T09:00:00Z"},"end":{"dateTime":"2026-03-08T10:00:00Z"},"onlineMeeting":{"joinUrl":"https://meet.google.com/abc-defg-hij"}},
        {"id":"malformed","isCancelled":0,"isAllDay":false,"type":"singleInstance","responseStatus":{"response":"accepted"},
        "start":{"dateTime":"2026-03-08T09:00:00Z"},"end":{"dateTime":"2026-03-08T10:00:00Z"},"onlineMeeting":{"joinUrl":"https://meet.google.com/abc-defg-hij"}},
        {"id":"no-response","isCancelled":false,"isAllDay":false,"type":"singleInstance",
        "start":{"dateTime":"2026-03-08T09:00:00Z"},"end":{"dateTime":"2026-03-08T10:00:00Z"},"onlineMeeting":{"joinUrl":"https://meet.google.com/abc-defg-hij"}}
        ]}
        """#
        let yandex = Fixture.yandex.replacingOccurrences(of: "layer", with: "not-selected")
        for (provider, data) in [(DirectCalendarProvider.google, google), (.outlook, graph), (.yandex, yandex)] {
            let account = DirectCalendarAccount(id: UUID(), provider: provider, number: 1)
            let http = CalendarTestHTTP([data])
            let api = DirectCalendarAPI(account: account, http: http)
            let calendar = DirectCalendarEntry(source: .init(id: account.sourceID("layer"), title: "Test", accountTitle: "Test"), remoteID: "layer")
            let batch = try await api.events(calendar: calendar, from: self.start, to: self.end, token: "fixture")
            XCTAssertTrue(batch.events.isEmpty)
            XCTAssertTrue(batch.superseded.isEmpty)
        }
    }

    func testLimitIncludesConcurrentReadersDiscoveryAndEveryYandexPage() async throws {
        for provider in [DirectCalendarProvider.outlook, .yandex] {
            let account = DirectCalendarAccount(id: UUID(), provider: provider, number: 1)
            let meter = CalendarRequestMeter()
            let api = DirectCalendarAPI(account: account, http: meter)
            let start = self.start
            let end = self.end
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { _ = try await api.calendars(token: "fixture") }
                for index in 0..<(provider == .outlook ? 9 : 2) {
                    let id = "layer-\(index)"
                    let calendar = DirectCalendarEntry(source: .init(id: account.sourceID(id), title: "Test", accountTitle: "Test"), remoteID: id)
                    group.addTask { _ = try await api.events(calendar: calendar, from: start, to: end, token: "fixture") }
                }
                try await group.waitForAll()
            }
            let peak = await meter.peak
            let active = await meter.active
            let starts = await meter.starts
            XCTAssertEqual(active, 0)
            if provider == .outlook {
                XCTAssertEqual(starts.count, 10)
                XCTAssertLessThanOrEqual(peak, 4)
                XCTAssertGreaterThan(peak, 1)
            } else {
                XCTAssertEqual(starts.count, 5)
                for (earlier, later) in zip(starts, starts.dropFirst()) {
                    XCTAssertGreaterThanOrEqual(earlier.duration(to: later), .milliseconds(200))
                }
            }
        }
    }

    func testSameUIDAndRoomMergeAcrossDifferentEndTimesButAdjacentOccurrenceOrAnotherRoomSurvives() throws {
        let room = MeetingCallLink(service: .googleMeet, room: "abc-defg-hij")
        let second = MeetingCallLink(service: .googleMeet, room: "jkl-mnop-qrs")
        func make(_ calendar: String, uid: String, links: [MeetingCallLink], offset: Double, length: Double) -> MeetingCalendarEvent {
            let date = self.start.addingTimeInterval(offset)
            return MeetingCalendarEvent(
                id: uid + "|" + String(date.timeIntervalSince1970),
                calendarID: calendar,
                title: calendar,
                start: date,
                end: date.addingTimeInterval(length),
                callLinks: links,
                attendees: []
            )
        }
        let uid = DirectCalendarAPI.digest("series")
        let direct = make("direct.google", uid: uid, links: [room], offset: 0, length: 1_800)
        let apple = make("apple", uid: "series", links: [room], offset: 0, length: 2_000)
        let other = make("direct.graph", uid: DirectCalendarAPI.digest("another"), links: [second], offset: 0, length: 1_800)
        let recurrence = make("direct.google", uid: uid, links: [room], offset: 86_400, length: 1_800)
        let result = MeetingCalendarSnapshot.merge([apple, recurrence, other, direct], excluding: [], order: ["direct.google"])
        XCTAssertEqual(Set(result.map(\.id)), [direct.id, other.id, recurrence.id])
        XCTAssertEqual(result.count, 3)
    }
}
#endif
