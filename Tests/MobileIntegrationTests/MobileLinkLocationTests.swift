import CoreLocation
import UIKit
import XCTest
@testable import PichiVoiceMobile

/// Where a recording started by another app's link is made. The place the link names always wins;
/// without one Pichi's own lookup runs only when it is switched on, and a start link never asks
/// for access. The link, the bridge, the coordinator, the location service and the store are the
/// app's own; the position sensor, the address search, the microphone and the model are invented.
@MainActor
final class MobileLinkLocationTests: XCTestCase {
    private static let token = MobileLocalAPI.makeToken()

    // MARK: The three rules

    func testThePlaceFromTheLinkReplacesPichisOwnLookup() async throws {
        let stand = try Stand(detectsLocation: true)
        addTeardownBlock { await stand.fixture.cleanup() }
        let id = try await stand.start("location=%D0%9A%D0%BB%D0%B8%D0%BD%D0%B8%D0%BA%D0%B0%2C%20%D0%BA%D0%B0%D0%B1.%203")
        stand.leaveScreen()
        try await settle()
        XCTAssertEqual(stand.device.lookups, 0, "Core Location is not asked")
        let saved = try await stand.stop(id)
        XCTAssertEqual(saved.locationName, "Клиника, каб. 3")
        XCTAssertNil(saved.location)
        XCTAssertEqual(saved.savedLocationLabel(language: .russian), "Клиника, каб. 3")
    }

    func testWithoutAPlaceAndWithPichisLookupOffThePlaceStaysEmpty() async throws {
        let stand = try Stand(detectsLocation: false)
        addTeardownBlock { await stand.fixture.cleanup() }
        for items in ["", "location=", "location=%20%20"] {
            let id = try await stand.start(items)
            stand.leaveScreen()
            try await settle()
            let saved = try await stand.stop(id)
            XCTAssertNil(saved.locationName, items)
            XCTAssertNil(saved.location, items)
            XCTAssertNil(saved.savedLocationLabel(language: .russian), items)
        }
        XCTAssertEqual(stand.device.lookups, 0)
        XCTAssertEqual(stand.device.prompts, 0)
    }

    /// Pichi leaves the screen about a second after the link. The single request has not answered
    /// by then, so the first usable fix of a continuous lookup is what gets saved.
    func testWithoutAPlacePichisOwnIsSavedAfterPichiHasLeftTheScreen() async throws {
        let stand = try Stand(detectsLocation: true)
        addTeardownBlock { await stand.fixture.cleanup() }
        let id = try await stand.start("")
        try await waitUntil { stand.device.singleRequests == 1 }
        XCTAssertEqual(stand.device.continuousLookups, 0, "on screen one request is enough")
        stand.leaveScreen()
        XCTAssertEqual(stand.device.continuousLookups, 1)
        stand.device.deliver(accuracy: 500)
        stand.device.fail(.locationUnknown)
        XCTAssertEqual(stand.device.singleRequests, 1, "the continuous lookup goes on by itself")
        XCTAssertNil(stand.fixture.coordinator.activeSession?.location)
        stand.device.deliver(accuracy: 65)
        try await waitUntil { stand.fixture.coordinator.activeSession?.location != nil }

        // No internet: the position is kept, there is no address to show.
        let saved = try await stand.stop(id)
        XCTAssertNil(saved.locationName)
        let place = try XCTUnwrap(saved.location)
        XCTAssertEqual(place.latitude, SyntheticDevice.latitude)
        XCTAssertEqual(place.longitude, SyntheticDevice.longitude)
        XCTAssertEqual(place.horizontalAccuracy, 65)
        XCTAssertEqual(place.addresses, [:])
        XCTAssertNil(saved.savedLocationLabel(language: .russian))
    }

    // MARK: Edges

    func testAStartLinkNeverAsksForLocationAccess() async throws {
        for status in [CLAuthorizationStatus.notDetermined, .denied, .restricted] {
            let stand = try Stand(detectsLocation: true, status: status)
            addTeardownBlock { await stand.fixture.cleanup() }
            let id = try await stand.start("")
            XCTAssertEqual(try stand.lastAnswer()["status"], "recording", "the caller is answered as usual")
            stand.leaveScreen()
            try await settle()
            XCTAssertEqual(stand.device.prompts, 0, "status \(status.rawValue)")
            XCTAssertEqual(stand.device.lookups, 0, "status \(status.rawValue)")
            let saved = try await stand.stop(id)
            XCTAssertNil(saved.location)
            XCTAssertNil(saved.locationName)
        }
    }

    /// Pichi's own Record button asks as it did before.
    func testTheRecordButtonStillAsksForLocationAccess() async throws {
        let stand = try Stand(detectsLocation: true, status: .notDetermined)
        addTeardownBlock { await stand.fixture.cleanup() }
        try await MobileMeetingRecordingActions.start(coordinator: stand.fixture.coordinator,
            required: stand.fixture.required, privacyActivation: stand.fixture.privacy, settings: stand.fixture.settings)
        try await waitUntil { stand.device.prompts == 1 }
        _ = try await stand.fixture.coordinator.stopAndTranscribe()
    }

    /// With "Precise Location" off iOS gives kilometres. Such a fix does not name the place.
    func testAnApproximateLocationIsNotSaved() async throws {
        let stand = try Stand(detectsLocation: true)
        addTeardownBlock { await stand.fixture.cleanup() }
        let id = try await stand.start("")
        try await waitUntil { stand.device.singleRequests == 1 }
        stand.leaveScreen()
        stand.device.deliver(accuracy: 3_000)
        // iOS stops serving an app that has been away for some seconds.
        stand.device.fail(.denied)
        try await settle()
        let saved = try await stand.stop(id)
        XCTAssertNil(saved.location)
    }

    /// The first recording is stopped before an answer comes; the answer that arrives later
    /// belongs to nobody, and the next recording gets its own place only.
    func testEachRecordingGetsOnlyItsOwnPlace() async throws {
        let stand = try Stand(detectsLocation: true)
        addTeardownBlock { await stand.fixture.cleanup() }
        let first = try await stand.start("external_id=visit-1")
        try await waitUntil { stand.device.singleRequests == 1 }
        stand.leaveScreen()
        let abandoned = try XCTUnwrap(stand.device.asking)
        let stoppedFirst = try await stand.stop(first)
        XCTAssertNil(stoppedFirst.location)

        let second = try await stand.start("external_id=visit-2")
        try await waitUntil { stand.device.singleRequests == 2 }
        stand.device.deliver(accuracy: 20, to: abandoned)
        try await settle()
        XCTAssertNil(stand.fixture.coordinator.activeSession?.location)
        stand.device.deliver(accuracy: 30)
        try await waitUntil { stand.fixture.coordinator.activeSession?.location != nil }
        let stoppedSecond = try await stand.stop(second)
        XCTAssertEqual(stoppedSecond.location?.horizontalAccuracy, 30)
        let storedFirst = try await stand.fixture.store.load(id: first)
        XCTAssertNil(storedFirst?.location, "an older recording never gets the current place")
    }

    // MARK: The service

    func testALookupBegunOffScreenIsContinuousAndEndsWhenIOSStopsServingIt() async throws {
        let device = SyntheticDevice(status: .authorizedWhenInUse)
        device.isOffScreen = true
        let notifications = NotificationCenter()
        let fixture = try MobileKioskRecordingTests.Fixture()
        addTeardownBlock { await fixture.cleanup() }
        let service = device.service(settings: fixture.settings, notifications: notifications)
        XCTAssertTrue(service.hasLocationAccess)
        let lookup = Task { await service.locate(startedAt: Date(), languages: [.russian]) }
        try await waitUntil { device.continuousLookups == 1 }
        XCTAssertEqual(device.singleRequests, 0)
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(device.continuousLookups, 1, "it already follows")
        device.fail(.denied)
        let found = await lookup.value
        XCTAssertNil(found)
        // Nothing runs: leaving the screen again starts nothing.
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(device.continuousLookups, 1)
    }

    // MARK: Stand

    /// One app allowed to use the Local API over a synthetic recording.
    @MainActor
    private final class Stand {
        let fixture: MobileKioskRecordingTests.Fixture
        let device: SyntheticDevice
        private let notifications = NotificationCenter()
        private let bridge: MobileLocalAPIBridge
        private let answers = Answers()

        init(detectsLocation: Bool, status: CLAuthorizationStatus = .authorizedWhenInUse) throws {
            let device = SyntheticDevice(status: status)
            let notifications = self.notifications
            fixture = try MobileKioskRecordingTests.Fixture(locationResolver: {
                device.service(settings: $0, notifications: notifications)
            })
            self.device = device
            fixture.settings.meetingLocationEnabled = detectsLocation
            let visible = MobilePrivatePublicationContext(profile: PrivateProfileSnapshot(id: "guest", context: nil,
                generation: UUID(), rootDirectory: fixture.root, legacyRootDirectory: fixture.root, isReadable: true),
                projectionRevision: UUID())
            let dictionary = MobileWordDictionary(folder: fixture.root.appendingPathComponent("dictionaries"),
                                                  settings: fixture.settings)
            let recorder = MobileLocalAPICoordinatorRecording(coordinator: fixture.coordinator, required: fixture.required,
                privacyActivation: fixture.privacy, settings: fixture.settings,
                publications: MobilePrivatePublicationTasks(capture: { visible }, validate: { $0 == visible }),
                store: fixture.store, wordDictionary: { dictionary })
            let grant = MobileLocalAPI.Grant(returnScheme: "myapp", profileID: "guest",
                tokenSHA256: MobileLocalAPI.tokenDigest(MobileLinkLocationTests.token), createdAt: Date())
            let answers = self.answers
            bridge = MobileLocalAPIBridge(recorder: recorder, grantStore: MobileLocalAPIMemoryGrantStore([grant]),
                environment: MobileLocalAPIEnvironment(waitUntilReady: {}, visibleProfileID: { "guest" }, refusal: { nil },
                    confirm: { _ in false }, open: { answers.opened.append($0) }, microphoneDenied: { false },
                    isInFront: { true }, beginBackgroundActivity: { _, _ in {} }),
                ports: [47_797], endedRecordingGrace: .milliseconds(50))
        }

        func leaveScreen() {
            device.isOffScreen = true
            notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        }

        private func open(_ command: String, _ items: String) async throws {
            let url = "pichivoice://v1/session/\(command)?token=\(MobileLinkLocationTests.token)&return_url=myapp://done&\(items)"
            XCTAssertTrue(bridge.handle(try XCTUnwrap(URL(string: url))))
            await bridge.waitForLinks()
        }

        func lastAnswer() throws -> [String: String] {
            let url = try XCTUnwrap(answers.opened.last)
            var answer: [String: String] = [:]
            for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] { answer[item.name] = item.value }
            return answer
        }

        /// Opens the start link with Pichi in front, as iOS does.
        func start(_ items: String) async throws -> UUID {
            device.isOffScreen = false
            try await open("start", items)
            return try XCTUnwrap(try lastAnswer()["session_id"].flatMap(UUID.init(uuidString:)))
        }

        /// Opens the stop link and returns the stored recording once its processing has ended.
        func stop(_ id: UUID) async throws -> MeetingSession {
            try await open("stop", "session_id=\(id.uuidString)")
            var saved: MeetingSession?
            // A build machine can stand still for more than a minute, also while the sound file is being closed.
            let deadline = ContinuousClock.now.advanced(by: .seconds(240))
            while saved?.state != .completed, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
                saved = try await fixture.store.load(id: id)
            }
            XCTAssertEqual(saved?.state, .completed)
            return try XCTUnwrap(saved)
        }
    }

    @MainActor
    private final class Answers {
        var opened: [URL] = []
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(150)) }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }
}

/// The position sensor and the address search of an iPhone or iPad without internet.
@MainActor
private final class SyntheticDevice {
    static let latitude = 48.2082, longitude = 16.3738
    var status: CLAuthorizationStatus
    var isOffScreen = false
    private(set) var prompts = 0
    private(set) var singleRequests = 0
    private(set) var continuousLookups = 0
    var lookups: Int { singleRequests + continuousLookups }
    /// The manager of the lookup asked last.
    private(set) var asking: Manager?

    init(status: CLAuthorizationStatus) { self.status = status }

    func service(settings: SettingsStore, notifications: NotificationCenter) -> MeetingLocationService {
        MeetingLocationService(settings: settings, makeManager: { Manager(device: self) },
            makeGeocoder: { OfflineGeocoder() }, isOffScreen: { self.isOffScreen }, notifications: notifications)
    }

    func deliver(accuracy: Double, to manager: Manager? = nil) {
        guard let manager = manager ?? asking else { return XCTFail("nothing was asked") }
        let location = CLLocation(coordinate: .init(latitude: Self.latitude, longitude: Self.longitude), altitude: 0,
                                  horizontalAccuracy: accuracy, verticalAccuracy: -1, timestamp: Date())
        manager.delegate?.locationManager?(manager, didUpdateLocations: [location])
    }

    func fail(_ code: CLError.Code) {
        guard let manager = asking else { return XCTFail("nothing was asked") }
        manager.delegate?.locationManager?(manager, didFailWithError: CLError(code))
    }

    final class Manager: CLLocationManager {
        private weak var device: SyntheticDevice?
        init(device: SyntheticDevice) {
            self.device = device
            super.init()
        }
        override var authorizationStatus: CLAuthorizationStatus {
            MainActor.assumeIsolated { device?.status ?? .denied }
        }
        override func requestWhenInUseAuthorization() {
            MainActor.assumeIsolated { device?.prompts += 1 }
        }
        override func requestLocation() {
            MainActor.assumeIsolated { device?.singleRequests += 1; device?.asking = self }
        }
        override func startUpdatingLocation() {
            MainActor.assumeIsolated { device?.continuousLookups += 1; device?.asking = self }
        }
        override func stopUpdatingLocation() {}
    }

    private final class OfflineGeocoder: CLGeocoder {
        override func reverseGeocodeLocation(_ location: CLLocation, preferredLocale locale: Locale?,
                                             completionHandler: @escaping CLGeocodeCompletionHandler) {
            completionHandler(nil, CLError(.network))
        }
    }
}
