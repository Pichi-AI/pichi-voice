import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import PichiCallObservation
import XCTest

/// Only the two service identities come from the profiles. All control identifiers
/// and values are test tokens, deliberately unrelated to any vendor DOM or AX tree.
private nonisolated enum ConferenceFixture: CaseIterable {
    case jazz, trueConf

    var id: String { self == .jazz ? "salutejazz" : "trueconf" }
    var bundle: String { self == .jazz ? "com.google.Chrome" : "org.trueconf.client" }
    var document: String? { self == .jazz ? "https://salutejazz.ru/fixture" : nil }

    static let call = CommunicationCallRules(
        connected: [.init(identifier: "fixture.connected", ancestorIdentifier: "fixture.self")],
        ended: [.init(identifier: "fixture.ended")],
        ringing: [.init(identifier: "fixture.ringing")],
        held: [.init(identifier: "fixture.hold")],
        prejoin: [.init(identifier: "fixture.preview")])
    static let mic = CommunicationMicrophoneRules(
        muted: [.init(identifier: "fixture.mic", ancestorIdentifier: "fixture.self", expectedValue: "0")],
        unmuted: [.init(identifier: "fixture.mic", ancestorIdentifier: "fixture.self", expectedValue: "1")])

    func registration(call: CommunicationCallRules = Self.call,
                      microphone: CommunicationMicrophoneRules = Self.mic) -> MeetingCommunicationModuleRegistration? {
        switch self {
        case .jazz: SaluteJazzCommunicationModule.makeRegistration(validation: .contractTested, call: call, microphone: microphone)
        case .trueConf: TrueConfCommunicationModule.makeRegistration(validation: .contractTested, call: call, microphone: microphone)
        }
    }

    static func control(_ name: String, value: String? = nil, owner: String = "self") -> CommunicationControlSnapshot {
        .init(role: "AXButton", identifier: "fixture." + name, value: value, ancestorIdentifiers: ["fixture." + owner])
    }

    static let connected = Self.control("connected")
    static let preview = Self.control("preview")
    static let ended = Self.control("ended")
    static let muted = Self.control("mic", value: "0")
    static let unmuted = Self.control("mic", value: "1")

    func surface(_ controls: [CommunicationControlSnapshot], window: UInt32 = 7, pid: Int32 = 42,
                 document: String? = nil) -> CommunicationObservationSnapshot {
        .init(
            bundleIdentifier: self.bundle,
            processID: pid,
            windowID: window,
            documentURL: document ?? self.document,
            controls: controls,
            audioInputActive: true,
            audioOutputActive: true
        )
    }
}

final class SaluteJazzTrueConfObservationTests: XCTestCase {
    private typealias Fixture = ConferenceFixture

    func testShippingRegistrationsCannotPromptBindOrReportMicrophoneEvidence() throws {
        let host = MeetingCommunicationModuleHost.snapshot
        for service in Fixture.allCases {
            let registered = try XCTUnwrap(host.registration(id: service.id))
            XCTAssertEqual(registered.module.descriptor.validation, .researchOnly)
            XCTAssertFalse(registered.allowsLegacyURLDetection)
            XCTAssertTrue(registered.module.descriptor.selectors.isEmpty)
            XCTAssertFalse(registered.module.matches(bundleIdentifier: service.bundle, documentURL: service.document))
            XCTAssertNil(host.resolve(service.surface([Fixture.connected, Fixture.unmuted])))
            XCTAssertNil(host.resolve(service.surface([.init(role: "AXButton"), .init(role: "AXButton")])))
        }
        XCTAssertNil(MeetingAppRegistry.tier(forBundleIdentifier: Fixture.trueConf.bundle))
        XCTAssertNil(MeetingCommunicationModuleHost.nativeModuleID(bundleIdentifier: Fixture.trueConf.bundle))
        for host in ["salutejazz.ru", "jazz.sber.ru", "trueconf.ru"] {
            let tab = BrowserTabURL(
                host: host,
                path: "/fixture",
                callState: .inCall,
                communicationCallState: .inCall,
                communicationModuleID: Fixture.jazz.id
            )
            XCTAssertFalse(tab.hasLiveMeetingEvidence(bundleIdentifier: Fixture.jazz.bundle))
        }
    }

    func testAnIncompleteOrUnscopedProfileCannotBeEnabled() {
        let unscoped = CommunicationMicrophoneRules(muted: Fixture.mic.muted, unmuted: [.init(identifier: "fixture.mic")])
        for service in Fixture.allCases {
            XCTAssertNil(service.registration(call: .init()))
            XCTAssertNil(service.registration(microphone: .init()))
            XCTAssertNil(service.registration(microphone: unscoped))
        }
        let withoutIncomingOrHold = CommunicationCallRules(
            connected: Fixture.call.connected,
            ended: Fixture.call.ended,
            prejoin: Fixture.call.prejoin
        )
        XCTAssertNil(Fixture.trueConf.registration(call: withoutIncomingOrHold))
        XCTAssertNotNil(Fixture.jazz.registration(call: withoutIncomingOrHold))
    }

    func testSyntheticProfilesAcceptOnlyTheObservedOwnerOrDocumentOrigin() throws {
        let jazz = try XCTUnwrap(Fixture.jazz.registration()).module
        let native = try XCTUnwrap(Fixture.trueConf.registration()).module
        XCTAssertTrue(jazz.matches(bundleIdentifier: Fixture.jazz.bundle, documentURL: Fixture.jazz.document))
        XCTAssertFalse(jazz.matches(bundleIdentifier: "fixture.other", documentURL: Fixture.jazz.document))
        for url in ["https://jazz.sber.ru/fixture", "http://salutejazz.ru/fixture", "https://salutejazz.ru.invalid/fixture",
                    "https://tenant.salutejazz.ru/fixture", "https://salutejazz.ru:444/fixture", "https://salutejazz.ru/login",
                    "https://guest@salutejazz.ru/fixture", "https://salutejazz.ru/settings/device"] {
            XCTAssertFalse(jazz.matches(bundleIdentifier: Fixture.jazz.bundle, documentURL: url), url)
            XCTAssertEqual(jazz.evaluate(Fixture.jazz.surface([Fixture.connected, Fixture.unmuted], document: url)).callState, .indeterminate)
        }
        XCTAssertTrue(native.matches(bundleIdentifier: Fixture.trueConf.bundle, documentURL: nil))
        XCTAssertFalse(native.matches(bundleIdentifier: Fixture.trueConf.bundle + ".helper", documentURL: nil))
        XCTAssertFalse(native.matches(bundleIdentifier: Fixture.trueConf.bundle, documentURL: Fixture.jazz.document))
        XCTAssertFalse(native.matches(bundleIdentifier: Fixture.jazz.bundle, documentURL: "https://trueconf.ru/c/fixture"))
    }

    func testEvenAnActiveJazzProfileNamesTheServiceWithoutTreatingItsURLAsACall() throws {
        let jazz = try XCTUnwrap(Fixture.jazz.registration())
        let snapshot = MeetingCommunicationModuleSnapshot(registry: try .init(modules: [jazz.module]), registrations: [jazz])
        XCTAssertEqual(snapshot.registration(host: "salutejazz.ru", path: "/fixture")?.module.descriptor.displayName, "SaluteJazz")
        XCTAssertFalse(jazz.allowsLegacyURLDetection)
        XCTAssertFalse(snapshot.recognizesCallURL(host: "salutejazz.ru", path: "/fixture"))
        XCTAssertEqual(snapshot.resolve(Fixture.jazz.surface([Fixture.preview, Fixture.unmuted]))?.callState, .prejoin)
        XCTAssertEqual(snapshot.resolve(Fixture.jazz.surface([Fixture.connected, Fixture.unmuted]))?.callState, .inCall)
        XCTAssertEqual(snapshot.resolve(Fixture.jazz.surface([Fixture.ended]))?.callState, .ended)
    }

    func testOverlappingRegistrationsCannotUseAnotherModulesURLFallback() throws {
        let jazz = try XCTUnwrap(Fixture.jazz.registration())
        let other = try XCTUnwrap(MeetingCommunicationProfiles.registration(.init(
            id: "fixture.other",
            displayName: "Other",
            browserBundleIdentifiers: [Fixture.jazz.bundle],
            urlRules: [.init(host: "salutejazz.ru")]
        )))
        let single = MeetingCommunicationModuleSnapshot(registry: try .init(modules: [other.module]), registrations: [other])
        XCTAssertTrue(single.recognizesCallURL(host: "salutejazz.ru", path: "/fixture"))
        for entries in [[other, jazz], [jazz, other]] {
            let snapshot = MeetingCommunicationModuleSnapshot(
                registry: try .init(modules: entries.map(\.module)),
                registrations: entries
            )
            XCTAssertNil(snapshot.registration(host: "salutejazz.ru", path: "/fixture"))
            XCTAssertFalse(snapshot.recognizesCallURL(host: "salutejazz.ru", path: "/fixture"))
            XCTAssertNil(snapshot.resolve(Fixture.jazz.surface([Fixture.connected, Fixture.unmuted])))
        }
    }

    func testEachPhaseAndTheTwoLocalMicrophoneStatesRequireDistinctPositiveControls() throws {
        for service in Fixture.allCases {
            let module = try XCTUnwrap(service.registration()).module
            func check(_ controls: [CommunicationControlSnapshot], _ call: CommunicationCallState,
                       _ microphone: CommunicationMicrophoneState = .indeterminate, line: UInt = #line) {
                XCTAssertEqual(
                    module.evaluate(service.surface(controls)),
                    .init(moduleID: service.id, callState: call, microphoneState: microphone),
                    service.id,
                    line: line
                )
            }
            check([], .indeterminate)
            check([Fixture.unmuted], .indeterminate)
            check([Fixture.preview, Fixture.muted], .prejoin)
            check([Fixture.control("ringing"), Fixture.unmuted], .ringing)
            check([Fixture.connected, Fixture.muted], .inCall, .muted)
            check([Fixture.connected, Fixture.unmuted], .inCall, .unmuted)
            check([Fixture.control("hold"), Fixture.unmuted], .onHold)
            check([Fixture.ended, Fixture.unmuted], .ended)
            for other in [Fixture.connected, Fixture.ended, Fixture.preview, Fixture.control("ringing"), Fixture.control("hold")] {
                check([Fixture.connected, other, Fixture.unmuted], .indeterminate)
            }
            check([Fixture.control("connected", owner: "other"), Fixture.unmuted], .indeterminate)
            check([Fixture.connected, Fixture.control("mic", value: "1", owner: "participant")], .inCall)
            check([Fixture.connected, Fixture.muted, Fixture.unmuted], .inCall)
            check([Fixture.connected, Fixture.unmuted, Fixture.unmuted], .inCall)
            check([Fixture.connected, Fixture.control("mic", value: "2")], .inCall)
            XCTAssertEqual(module.evaluate(service.surface([Fixture.connected, Fixture.unmuted], window: 0)).callState, .indeterminate)
            XCTAssertEqual(module.evaluate(service.surface([Fixture.connected, Fixture.unmuted], pid: 0)).callState, .indeterminate)
        }
    }
}

/// Substitute just the AX read. The production registry, per-attempt observer,
/// recording control and PCM privacy gate all run unmodified.
private final nonisolated class ConferenceProbe: MeetingCommunicationObservationReading, @unchecked Sendable {
    // nil means the read failed, while [] is a successful empty window scan.
    typealias Surfaces = [CommunicationObservationSnapshot]
    typealias Reply = MeetingCommunicationAXProbe.Completion

    struct Step {
        let surfaces: Surfaces?
        let version: Int
        let delayed: Bool
        let read = XCTestExpectation(description: "AX read issued")
    }

    private let lock = NSLock()
    private var step: Step?
    private var lateRead: (@Sendable () -> Void)?
    private var seenWindows: [UInt32?] = []
    private var published: [MeetingMicrophoneMuteState] = []
    var windows: [UInt32?] { self.lock.withLock { self.seenWindows } }
    var states: [MeetingMicrophoneMuteState] { self.lock.withLock { self.published } }
    func publish(_ state: MeetingMicrophoneMuteState) { self.lock.withLock { self.published.append(state) } }
    func prepare(_ value: Step) { self.lock.withLock { self.step = value } }
    func finishLateRead() {
        let finish = self.lock.withLock { defer { self.lateRead = nil }; return self.lateRead }
        finish?()
    }

    func request(application: MeetingApplicationIdentity, boundWindowID: UInt32?, boundDocument: String?,
                 allowFocusedBrowserWindow: Bool, modules: MeetingCommunicationModuleSnapshot,
                 completion: @escaping Reply) {
        guard let step = self.lock.withLock({ self.seenWindows.append(boundWindowID); return self.step }) else {
            completion(nil)
            return
        }
        // Deliberately include results outside the requested binding to exercise
        // the observer's own identity checks even if a probe returns a stale row.
        let rows = step.surfaces?.compactMap { snapshot -> MeetingCommunicationObservation? in
            guard let evidence = modules.resolve(snapshot) else { return nil }
            return .init(
                snapshot: snapshot,
                evidence: evidence,
                acquiredAtHostTime: mach_absolute_time(),
                documentVersion: snapshot.documentURL == nil ? nil : .init(urlFingerprint: step.version, frames: [])
            )
        }
        if step.delayed {
            self.lock.withLock { self.lateRead = { completion(rows) } }
        } else {
            completion(rows)
        }
        step.read.fulfill()
    }

    func ownsFocus(application: MeetingApplicationIdentity, windowID: UInt32, boundDocument: String?,
                   documentVersion: MeetingAXDocumentVersion?) -> Bool { false }
}

extension SaluteJazzTrueConfObservationTests {
    func testObserverBindsOneCallKeepsMuteAcrossFailuresAndRejectsLateUnmute() async throws {
        for service in Fixture.allCases {
            let registration = try XCTUnwrap(service.registration())
            let modules = MeetingCommunicationModuleSnapshot(
                registry: try .init(modules: [registration.module]),
                registrations: [registration]
            )
            let probe = ConferenceProbe()
            let gate = MeetingMicrophonePrivacyGate(automaticWatchdog: false)
            let control = MeetingMicrophoneRecordingControl(gate: gate) { probe.publish($0) }
            let observer = MeetingModuleMicrophoneObserver(
                application: .init(bundleIdentifier: service.bundle, processID: 42, displayName: "Fixture"),
                snapshot: modules,
                probe: probe,
                runningOwners: { [] },
                logger: { _ in },
                handler: { control.observe($0) }
            )
            self.addTeardownBlock {
                await observer.stop()
                control.finish()
                await gate.stop()
            }
            // Read callbacks enqueue consumption before signalling. A subsequent
            // empty read is a serial queue barrier, with no polling timer or sleeps.
            func poll(_ surfaces: ConferenceProbe.Surfaces?, version: Int = 1, delayed: Bool = false) async {
                let step = ConferenceProbe.Step(surfaces: surfaces, version: version, delayed: delayed)
                probe.prepare(step)
                observer.requestPoll()
                await self.fulfillment(of: [step.read], timeout: 5)
            }
            let preview = service.surface([Fixture.preview, Fixture.muted], window: 4)
            let muted = service.surface([Fixture.connected, Fixture.muted])
            let open = service.surface([Fixture.connected, Fixture.unmuted])
            let other = service.surface([Fixture.connected, Fixture.unmuted], window: 8)
            observer.start()
            await poll([preview])
            await poll([muted, other])
            await poll([preview, muted])
            await poll(nil)
            XCTAssertEqual(probe.windows, [nil, nil, nil, 7])
            XCTAssertEqual(probe.states, [.unmuted, .unmuted, .muted])
            await poll([other])
            await poll([service.surface([Fixture.connected, Fixture.unmuted], pid: 43)])
            await poll([service.surface([Fixture.connected, Fixture.unmuted, Fixture.unmuted])])
            if service == .jazz {
                await poll([open], version: 2)
                await poll([service.surface([Fixture.connected, Fixture.unmuted], document: "https://salutejazz.ru/other")])
            }
            await poll([])
            XCTAssertEqual(probe.states, [.unmuted, .unmuted, .muted])
            let denied = try await self.submitPCM(to: gate)
            XCTAssertFalse(denied)

            await poll([open])
            await poll([])
            XCTAssertEqual(probe.states.last, .unmuted)
            let resumed = try await self.submitPCM(to: gate)
            XCTAssertTrue(resumed)

            control.setManuallyMuted(true)
            await poll([muted])
            await poll([open])
            await poll([])
            XCTAssertEqual(probe.states.last, .manuallyMuted)
            let manual = try await self.submitPCM(to: gate)
            XCTAssertFalse(manual)
            control.setManuallyMuted(false)
            XCTAssertEqual(probe.states.last, .unmuted)

            await poll([service.surface([Fixture.ended, Fixture.unmuted])])
            await poll([open], delayed: true)
            XCTAssertEqual(probe.states.last, .muted)
            let beforeStop = probe.states
            await observer.stop()
            probe.finishLateRead()
            await observer.stop()
            XCTAssertEqual(probe.states, beforeStop)
            let ended = try await self.submitPCM(to: gate)
            XCTAssertFalse(ended)
        }
    }

    private func submitPCM(to gate: MeetingMicrophonePrivacyGate) async throws -> Bool {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48))
        buffer.frameLength = 48
        try XCTUnwrap(buffer.floatChannelData?[0]).initialize(repeating: 0.25, count: 48)
        let start = CMClockMakeHostTimeFromSystemUnits(mach_absolute_time())
        let sample = try XCTUnwrap(meetingMicrophoneSynthesizeSampleBuffer(from: buffer, presentationTime: start))
        // The gate rejects future PCM. Let this 1 ms synthetic packet finish.
        try await Task.sleep(for: .milliseconds(2))
        return gate.submit(sample, deliveryQueue: .global()) { _ in }
    }
}
