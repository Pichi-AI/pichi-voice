import Contacts
import CoreLocation
import CoreMedia
import Foundation
import MapKit
import XCTest
#if os(iOS)
@testable import PichiVoiceMobile
#else
@testable import FluidVoice_Debug
#endif

/// A place saved without an address gets one when there is a network again, and the recording is
/// otherwise unchanged. Also the lookup a start link relies on once Pichi has left the screen.
@MainActor
final class MeetingLocationAddressTests: XCTestCase {
    private var directory: URL!
    private var suite: String!
    private var settings: SettingsStore!

    override func setUp() async throws {
        try await super.setUp()
        self.directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingLocationAddressTests-\(UUID().uuidString)", isDirectory: true)
        self.suite = "MeetingLocationAddress.\(UUID().uuidString)"
        self.settings = try SettingsStore(defaults: XCTUnwrap(UserDefaults(suiteName: self.suite)))
        self.settings.meetingLocationEnabled = true
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: self.suite)
        try? FileManager.default.removeItem(at: self.directory)
        try await super.tearDown()
    }

    func testAnAddressIsFoundWhenTheNetworkReturnsAndNothingElseChanges() async throws {
        let stand = self.stand()
        let offline = try await stand.save(self.recording(latitude: 10))
        let fromCaller = try await stand.save(self.recording(latitude: 11, name: "Synthetic office"))
        let addressed = try await stand.save(self.recording(latitude: 12, addresses: self.allLanguages("Known")))
        _ = try await stand.save(self.recording(latitude: nil))
        let fingerprint = try PichiProtectedPublicationSource.localFingerprint(for: offline)
        let order = try await stand.store.loadHistory().map(\.id)

        stand.apple.answer = .offline
        await stand.coordinator.sweepExpiredAudio()
        await self.until { stand.apple.asked.count == 1 }
        let untouched = try await stand.load(offline.id)
        XCTAssertEqual(untouched.location?.addresses, [:], "No network: the coordinates stay as they were")

        let revision = stand.coordinator.retentionSweepRevision
        stand.apple.answer = .street("Synthetic Street 1")
        try XCTUnwrap(stand.network.online)()
        await self.until { stand.coordinator.retentionSweepRevision != revision }

        let found = try await stand.load(offline.id)
        let language = AppLocalization.language
        XCTAssertTrue(found.location?.address(for: language)?.contains("Synthetic Street 1") == true)
        XCTAssertNotNil(found.savedLocationLabel(language: language), "The recording now shows its place")
        XCTAssertEqual(found.updatedAt, offline.updatedAt)
        XCTAssertEqual(found.title, offline.title)
        XCTAssertEqual(try PichiProtectedPublicationSource.localFingerprint(for: found), fingerprint,
                       "An address found later is no edit: nothing is sent to the cloud again")
        let orderAfter = try await stand.store.loadHistory().map(\.id)
        XCTAssertEqual(orderAfter, order)
        XCTAssertEqual(Set(stand.apple.asked), [10], "Only the recording that lacks an address leaves the device")
        let caller = try await stand.load(fromCaller.id)
        XCTAssertEqual(caller.locationName, "Synthetic office")
        XCTAssertEqual(caller.location?.addresses, [:])
        let known = try await stand.load(addressed.id)
        XCTAssertEqual(known.location, addressed.location)
        let again = try await stand.store.addLocationAddress("Another", language: language, to: offline.id,
                                                             expectedOwnership: .guest)
        XCTAssertNil(again, "A saved address is never replaced")
    }

    func testWithPichisLocationOffNoPositionLeavesTheDevice() async throws {
        let stand = self.stand()
        _ = try await stand.save(self.recording(latitude: 10))
        self.settings.meetingLocationEnabled = false
        await stand.coordinator.sweepExpiredAudio()
        stand.network.online?()
        await self.settle()
        XCTAssertEqual(stand.apple.asked, [])
    }

    /// Pichi's own switch can still be on when the person takes the access back in the settings of the system.
    func testWithoutTheAccessOfTheSystemNoPositionLeavesTheDevice() async throws {
        let stand = self.stand()
        let saved = try await stand.save(self.recording(latitude: 10))
        stand.apple.answer = .street("Synthetic Street 6")
        for status in [CLAuthorizationStatus.denied, .restricted, .notDetermined] {
            stand.sensor.status = status
            await stand.coordinator.sweepExpiredAudio()
            stand.network.online?()
            await self.settle()
            XCTAssertEqual(stand.apple.asked, [], "\(status.rawValue)")
        }

        stand.sensor.status = .authorizedAlways
        await stand.coordinator.sweepExpiredAudio()
        await self.untilSaved(saved.id, in: stand)
        XCTAssertEqual(stand.apple.asked, [10])
    }

    func testRevokingSystemAccessDuringLookupDropsTheLateAddressUntilANewLookup() async throws {
        let stand = self.stand()
        let saved = try await stand.save(self.recording(latitude: 10))
        stand.apple.answer = .held
        await stand.coordinator.sweepExpiredAudio()
        await self.until { stand.apple.held != nil }

        // Pichi's own switch stays on while access changes in System Settings.
        stand.sensor.status = .denied
        try stand.apple.finishHeldLookup(street: "Synthetic Street 8")
        await self.until { stand.sensor.checkedWhileDenied }
        let online = try XCTUnwrap(stand.network.online)
        stand.apple.answer = .street("Synthetic Street 9")
        online()
        let unchanged = try await stand.load(saved.id)
        XCTAssertEqual(unchanged.location, saved.location)
        XCTAssertEqual(stand.apple.asked, [10], "A network change cannot restart a lookup without access")

        stand.sensor.status = .authorizedAlways
        online()
        await self.untilSaved(saved.id, in: stand)
        let refreshed = try await stand.load(saved.id)
        XCTAssertEqual(stand.apple.asked, [10, 10])
        XCTAssertTrue(refreshed.location?.address(for: AppLocalization.language)?.contains("Synthetic Street 9") == true)
    }

    func testTurningLocationOffDuringALookupSavesNothing() async throws {
        let stand = self.stand()
        let saved = try await stand.save(self.recording(latitude: 10))
        stand.apple.answer = .held
        await stand.coordinator.sweepExpiredAudio()
        await self.until { stand.apple.held != nil }
        stand.service.setEnabled(false)
        await self.until { stand.apple.held == nil }
        await self.settle()
        let after = try await stand.load(saved.id)
        XCTAssertEqual(after.location?.addresses, [:])
    }

    func testAStartingRecordingDropsTheLookupWhichGoesOnLater() async throws {
        let stand = self.stand()
        let saved = try await stand.save(self.recording(latitude: 10))
        stand.apple.answer = .held
        await stand.coordinator.sweepExpiredAudio()
        await self.until { stand.apple.held != nil }

        // The start fails in this stand's capture; what matters is that it was admitted.
        _ = try? await stand.coordinator.startRecording(configuration: self.configuration)
        await self.until { stand.apple.held == nil }
        XCTAssertEqual(stand.apple.cancelled, 1, "The request in progress is dropped")

        stand.apple.answer = .street("Synthetic Street 2")
        stand.network.online?()
        await self.until { stand.coordinator.retentionSweepRevision > 0 && stand.apple.asked.count >= 2 }
        await self.untilSaved(saved.id, in: stand)
    }

    func testAStopWhileTheAddressIsAwaitedKeepsThePositionAndTheAddressFollows() async throws {
        let stand = self.stand(capturing: true)
        stand.apple.answer = .held
        let session = try await stand.coordinator.startRecording(configuration: self.configuration)
        await self.until { stand.sensor.asking != nil }
        try stand.service.locationManager(XCTUnwrap(stand.sensor.asking), didUpdateLocations: [self.fix(accuracy: 10)])
        await self.until { stand.apple.held != nil }
        XCTAssertEqual(stand.coordinator.activeSession?.location?.latitude, 10, "Kept before any address")
        XCTAssertEqual(stand.apple.asked.count, 1, "No lookup of the backfill while recording")

        // The transcription fails, so no sweep of the history follows this recording.
        stand.apple.answer = .street("Synthetic Street 4")
        _ = try? await stand.coordinator.stopAndTranscribe()
        await self.untilSaved(session.id, in: stand)
        let saved = try await stand.load(session.id)
        XCTAssertEqual(saved.location?.latitude, 10)
        XCTAssertTrue(saved.location?.address(for: AppLocalization.language)?.contains("Synthetic Street 4") == true)
        await stand.coordinator.shutdownForTermination()
    }

    func testLeavingTheProfileOrTurningPlacesOffDropsTheWaitingPositions() async throws {
        let stand = self.stand()
        _ = try await stand.save(self.recording(latitude: 10))
        await stand.coordinator.sweepExpiredAudio()
        await self.until { stand.apple.asked.count == 1 }
        try await stand.coordinator.prepareForPrivateProfileTransition()
        stand.apple.answer = .street("Synthetic Street 5")
        stand.network.online?()
        await self.settle()
        XCTAssertEqual(stand.apple.asked.count, 1, "A position of the profile being left stays on the device")

        stand.apple.answer = .offline
        await stand.coordinator.sweepExpiredAudio()
        await self.until { stand.apple.asked.count == 2 }
        stand.service.setEnabled(false)
        await self.settle()
        stand.service.setEnabled(true)
        stand.apple.answer = .street("Synthetic Street 5")
        stand.network.online?()
        await self.settle()
        XCTAssertEqual(stand.apple.asked.count, 2, "Turning places off dropped the list")
    }

    func testThePositionOfADeletedRecordingIsNotSentAgain() async throws {
        let stand = self.stand()
        let kept = try await stand.save(self.recording(latitude: 10))
        let deleted = try await stand.save(self.recording(latitude: 11))
        await stand.coordinator.sweepExpiredAudio()
        await self.until { !stand.apple.asked.isEmpty }
        await self.settle()
        let before = stand.apple.asked.count

        try await stand.coordinator.deleteSession(id: deleted.id)
        stand.apple.answer = .street("Synthetic Street 6")
        try XCTUnwrap(stand.network.online)()
        await self.untilSaved(kept.id, in: stand)
        await self.settle()
        XCTAssertEqual(Array(stand.apple.asked.dropFirst(before)), [10])
    }

    func testDeletingARecordingDuringItsLookupDropsTheRequestAndTheOthersFollow() async throws {
        let stand = self.stand()
        let kept = try await stand.save(self.recording(latitude: 10))
        let deleted = try await stand.save(self.recording(latitude: 11))
        stand.apple.answer = .held
        await stand.coordinator.sweepExpiredAudio()
        await self.until { stand.apple.held != nil }
        XCTAssertEqual(stand.apple.asked, [11], "The newest recording is asked about first")

        stand.apple.answer = .street("Synthetic Street 7")
        try await stand.coordinator.deleteSession(id: deleted.id)
        await self.untilSaved(kept.id, in: stand)
        XCTAssertEqual(stand.apple.cancelled, 1)
        XCTAssertEqual(stand.apple.asked, [11, 10])
    }

    func testOneReasonAsksNoMoreThanTheLimitAndAnUnknownPlaceIsNotAskedAgain() async throws {
        let stand = self.stand()
        let limit = MeetingLocationAddressBackfill.requestLimit
        for index in 0..<(limit + 3) {
            _ = try await stand.save(self.recording(latitude: Double(index) / 10))
        }
        stand.apple.answer = .nothing
        await stand.coordinator.sweepExpiredAudio()
        await self.until { stand.apple.asked.count == limit }
        await self.settle()
        XCTAssertEqual(stand.apple.asked.count, limit)
        stand.network.online?()
        await self.until { stand.apple.asked.count == limit + 3 }
        await stand.coordinator.sweepExpiredAudio()
        await self.settle()
        XCTAssertEqual(stand.apple.asked.count, limit + 3, "Apple has no address there")
    }

    func testALookupBegunOffScreenTakesTheFirstFixOfAContinuousLookup() async throws {
        let sensor = Sensor()
        let apple = Apple()
        apple.answer = .street("Synthetic Street 3")
        let service = MeetingLocationService(settings: self.settings, makeManager: { Sensor.Manager(sensor: sensor) },
                                             makeGeocoder: { Geocoder(apple: apple) }, isOffScreen: { true })
        XCTAssertTrue(service.hasLocationAccess)
        let lookup = Task { await service.locate(startedAt: Date(), languages: [.english]) }
        await self.until { sensor.asking != nil }
        XCTAssertEqual(sensor.continuousLookups, 1)
        XCTAssertEqual(sensor.singleRequests, 0)

        let manager = try XCTUnwrap(sensor.asking)
        service.locationManager(manager, didFailWithError: CLError(.locationUnknown))
        service.locationManager(manager, didUpdateLocations: [self.fix(accuracy: 5_000)])
        XCTAssertEqual(sensor.singleRequests, 0, "The continuous lookup goes on by itself")
        service.locationManager(manager, didUpdateLocations: [self.fix(accuracy: 10)])
        let found = await lookup.value
        XCTAssertEqual(found?.latitude, 10)
        XCTAssertNotNil(found?.address(for: .english))

        sensor.status = .denied
        XCTAssertFalse(service.hasLocationAccess)
    }

    // MARK: - Stand

    private struct Stand {
        let store: MeetingSessionStore
        let service: MeetingLocationService
        let coordinator: MeetingSessionCoordinator
        let apple: Apple
        let network: Network
        let sensor: Sensor

        func save(_ session: MeetingSession) async throws -> MeetingSession {
            try await self.store.create(session)
            return try await self.load(session.id)
        }

        func load(_ id: MeetingSessionID) async throws -> MeetingSession {
            let session = try await self.store.loadTranscript(id: id)
            return try XCTUnwrap(session)
        }
    }

    private final class Network {
        var online: (@MainActor () -> Void)?
    }

    private var configuration: MeetingCaptureConfiguration {
        .init(mode: .inRoom, title: "Synthetic", microphone: .init(captureDeviceID: "mic-1", displayName: "Mic"))
    }

    private func stand(capturing: Bool = false) -> Stand {
        let apple = Apple()
        let network = Network()
        let store = MeetingSessionStore(rootDirectory: self.directory)
        let sensor = Sensor()
        let service = MeetingLocationService(settings: self.settings, makeManager: { Sensor.Manager(sensor: sensor) },
                                             makeGeocoder: { Geocoder(apple: apple) })
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: Capture(succeeds: capturing), processing: Processing(), audioArbiter: Arbiter(), settings: self.settings,
            locationResolver: service,
            watchNetwork: { online in
                network.online = online
                return network
            })
        return Stand(store: store, service: service, coordinator: coordinator, apple: apple, network: network,
                     sensor: sensor)
    }

    private func recording(latitude: Double?, name: String? = nil, addresses: [String: String] = [:]) -> MeetingSession {
        var session = MeetingSession(
            configuration: .init(mode: .inRoom, title: "Synthetic meeting",
                                 microphone: .init(captureDeviceID: "mic-1", displayName: "Mic")),
            startedAt: Date(timeIntervalSinceNow: -3600 + (latitude ?? 0)),
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                            firstPresentationTime: nil)
        )
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(60)
        session.transcriptIsComplete = true
        session.profileOwnership = .guest
        session.audioTracks = [Capture.track]
        session.locationName = name
        session.location = latitude.map {
            MeetingLocation(latitude: $0, longitude: 20, horizontalAccuracy: 10, capturedAt: session.startedAt,
                            addresses: addresses)
        }
        return session
    }

    private func allLanguages(_ text: String) -> [String: String] {
        Dictionary(uniqueKeysWithValues: PichiInterfaceLanguage.allCases.map { ($0.rawValue, text) })
    }

    private func fix(accuracy: Double) -> CLLocation {
        CLLocation(coordinate: .init(latitude: 10, longitude: 20), altitude: 0, horizontalAccuracy: accuracy,
                   verticalAccuracy: -1, timestamp: Date())
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "Timed out", file: file, line: line)
    }

    private func untilSaved(_ id: MeetingSessionID, in stand: Stand) async {
        for _ in 0..<500 {
            if (try? await stand.load(id))?.location?.addresses.isEmpty == false { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("The address was not saved")
    }

    /// Long enough for a request that must not happen to have happened.
    private func settle() async {
        try? await Task.sleep(nanoseconds: 200_000_000)
    }
}

/// Apple's address search: what it answers, and which latitudes it was asked about.
@MainActor
private final class Apple {
    enum Answer { case offline, nothing, held, street(String) }
    var answer = Answer.offline
    private(set) var asked: [Double] = []
    private(set) var cancelled = 0
    private(set) var held: (location: CLLocation, completion: CLGeocodeCompletionHandler)?

    func ask(_ location: CLLocation, _ completion: @escaping CLGeocodeCompletionHandler) {
        self.asked.append(location.coordinate.latitude)
        switch self.answer {
        case .offline: completion(nil, CLError(.network))
        case .nothing: completion(nil, CLError(.geocodeFoundNoResult))
        case .held: self.held = (location, completion)
        case let .street(street): completion([self.placemark(at: location, street: street)], nil)
        }
    }

    private func placemark(at location: CLLocation, street: String) -> MKPlacemark {
        let address = CNMutablePostalAddress()
        address.street = street
        address.city = "Synthetic City"
        return MKPlacemark(coordinate: location.coordinate, postalAddress: address)
    }

    func finishHeldLookup(street: String) throws {
        let request = try XCTUnwrap(self.held)
        self.held = nil
        request.completion([self.placemark(at: request.location, street: street)], nil)
    }

    func cancel() {
        guard let held = self.held else { return }
        self.held = nil
        self.cancelled += 1
        held.completion(nil, CLError(.geocodeCanceled))
    }
}

private final class Geocoder: CLGeocoder {
    private let apple: Apple
    init(apple: Apple) {
        self.apple = apple
        super.init()
    }

    override func reverseGeocodeLocation(_ location: CLLocation, preferredLocale locale: Locale?,
                                         completionHandler: @escaping CLGeocodeCompletionHandler) {
        MainActor.assumeIsolated { self.apple.ask(location, completionHandler) }
    }

    override func cancelGeocode() {
        MainActor.assumeIsolated { self.apple.cancel() }
    }
}

/// A position sensor with access already allowed.
@MainActor
private final class Sensor {
    var status = CLAuthorizationStatus.authorizedAlways
    private(set) var checkedWhileDenied = false
    private(set) var singleRequests = 0
    private(set) var continuousLookups = 0
    private(set) var asking: CLLocationManager?

    final class Manager: CLLocationManager {
        private let sensor: Sensor
        init(sensor: Sensor) {
            self.sensor = sensor
            super.init()
        }

        override var authorizationStatus: CLAuthorizationStatus {
            MainActor.assumeIsolated {
                if self.sensor.status == .denied { self.sensor.checkedWhileDenied = true }
                return self.sensor.status
            }
        }

        override func requestWhenInUseAuthorization() {}
        override func requestLocation() {
            MainActor.assumeIsolated {
                self.sensor.singleRequests += 1
                self.sensor.asking = self
            }
        }

        override func startUpdatingLocation() {
            MainActor.assumeIsolated {
                self.sensor.continuousLookups += 1
                self.sensor.asking = self
            }
        }

        override func stopUpdatingLocation() {}
    }
}

private final class Capture: MeetingCaptureControlling, @unchecked Sendable {
    private let succeeds: Bool
    init(succeeds: Bool) {
        self.succeeds = succeeds
    }

    static var track: MeetingAudioTrack {
        MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "mic-1", sourceDisplayName: "Mic", format: nil,
                          timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                          firstPresentationTime: nil), health: .waiting, chunks: [])
    }

    func preflightPermissions() async throws {
        if !self.succeeds { throw CancellationError() }
    }

    func start(session: MeetingSession, configuration: MeetingCaptureConfiguration, sessionDirectory: URL,
               eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
               liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?) async throws -> MeetingCaptureStartResult {
        MeetingCaptureStartResult(tracks: [Self.track], firstPresentationTime: nil)
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        MeetingCaptureStopResult(tracks: [Self.track], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

private final class Processing: MeetingProcessingControlling {
    func process(session: MeetingSession, sessionDirectory: URL,
                 progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        throw CancellationError()
    }
}

@MainActor
private final class Arbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
        MeetingAudioActivityLease(id: UUID())
    }

    func release(_ lease: MeetingAudioActivityLease) async {}
}
