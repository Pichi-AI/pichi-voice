import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class MeetingVideoSwitchTests: XCTestCase {
    private let videoSwitch = "meeting.setup.video.switch"
    private let allowScreen = "meeting.setup.video.switch.allow-screen"
    private let allowAccessibility = "meeting.setup.video.switch.allow-accessibility"
    private let general = "meeting.settings.video.automatic"
    private let promptSwitch = "meeting.video.optIn"
    private let promptSource = "meeting.video.source"

    override func setUp() async throws {
        try await super.setUp()
        PichiHostedAccessibility.turnOn(for: self)
        MeetingNextVideoChoice.shared.value = nil
        self.addTeardownBlock { MeetingNextVideoChoice.shared.value = nil }
    }

    func testSwitchedOffNoAccessIsCheckedAndNothingIsSaid() async throws {
        let access = VideoAccess(), settings = try self.makeSettings()
        XCTAssertFalse(settings.meetingVideoEnabled, "Off until it is chosen")
        let host = self.show(access, settings)
        defer { host.close() }
        await self.wait(for: self.videoSwitch, in: host)
        XCTAssertFalse(try self.isOn(self.videoSwitch, in: host))
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await host.settle(timeout: 0.3)
        XCTAssertEqual(access.checks, 0)
        XCTAssertEqual(access.requests, 0)
        XCTAssertEqual(self.shownHints(in: host), [])
    }

    func testMissingAccessIsNamedOneAtATimeAndItsButtonLeadsToIt() async throws {
        let access = VideoAccess(), settings = try self.makeSettings()
        let host = self.show(access, settings)
        defer { host.close() }
        await self.wait(for: self.videoSwitch, in: host)
        try self.press(self.videoSwitch, in: host)
        await self.wait(for: .screenAccess, in: host)
        XCTAssertTrue(settings.nextMeetingHasVideo)
        XCTAssertFalse(settings.meetingVideoEnabled)
        XCTAssertFalse(self.isShown(self.allowAccessibility, in: host))
        XCTAssertEqual(access.requests, 0, "The switch itself asks for nothing")

        try self.press(self.allowScreen, in: host)
        await host.settle { access.requests == 1 && access.controller.requiresSettings && !access.controller.isRequesting }
        XCTAssertEqual(access.requests, 1)
        XCTAssertEqual(access.guide.panes, [])
        await host.settle {
            AccessibilityTree.element(self.allowScreen, under: host.view).flatMap(AccessibilityTree.isEnabled) == true
        }
        try self.press(self.allowScreen, in: host)
        await host.settle { !access.guide.panes.isEmpty }
        XCTAssertEqual(access.requests, 1, "After a refusal macOS does not ask again")
        XCTAssertEqual(access.guide.panes.map(\.query), ["Privacy_ScreenCapture"])

        access.allow(screen: true, accessibility: false)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await self.wait(for: .accessibility, in: host)
        XCTAssertFalse(self.isShown(self.allowScreen, in: host))
        try self.press(self.allowAccessibility, in: host)
        await host.settle { access.accessibilityOpened == 1 }
        XCTAssertEqual(access.accessibilityOpened, 1)

        access.allow(screen: true, accessibility: true)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await self.wait(for: .reminder, in: host)
        XCTAssertFalse(self.isShown(self.allowAccessibility, in: host))
        try self.press(self.videoSwitch, in: host)
        await host.settle { self.shownHints(in: host).isEmpty }
        XCTAssertEqual(self.shownHints(in: host), [])
        XCTAssertFalse(settings.nextMeetingHasVideo)
    }

    func testScreenAccessIsLeftToThePageThatOffersIt() async throws {
        let page = SetupState()
        page.offersScreenAccess = true
        let host = self.show(VideoAccess(), try self.makeSettings(isOn: true), page)
        defer { host.close() }
        await self.wait(for: .accessibility, in: host)
        XCTAssertFalse(self.isShown(self.allowScreen, in: host))

        page.offersScreenAccess = false
        await self.wait(for: .screenAccess, in: host)
        XCTAssertTrue(self.isShown(self.allowScreen, in: host))

        page.video = self.window
        await self.wait(for: .reminder, in: host)
    }

    func testProtectedMeetingsAreSaidToHaveNoVideo() async throws {
        let protections: [(name: String, turn: (SettingsStore, Bool) -> Void)] = [
            ("data cleanup", { $0.meetingPIIRedactionEnabled = $1 }),
            ("no saved audio", { $0.meetingSaveAudio = !$1 }),
        ]
        for (name, turn) in protections {
            let settings = try self.makeSettings(isOn: true)
            XCTAssertFalse(settings.nextMeetingIsProtected, name)
            let host = self.show(VideoAccess(), settings)
            defer { host.close() }
            await self.wait(for: .screenAccess, in: host)
            turn(settings, true)
            await self.wait(for: .protected, in: host)
            XCTAssertFalse(self.isShown(self.allowScreen, in: host), "An access that changes nothing is not asked for")
            turn(settings, false)
            await self.wait(for: .screenAccess, in: host)
        }
    }

    func testAccessIsCheckedAgainOnlyOnReturnToTheApp() async throws {
        let access = VideoAccess()
        let host = self.show(access, try self.makeSettings(isOn: true))
        defer { host.close() }
        await self.wait(for: .screenAccess, in: host)
        let checks = access.checks
        await host.settle(timeout: 0.5)
        XCTAssertEqual(access.checks, checks, "Nothing asks again by itself")

        access.allow(screen: true, accessibility: true)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await self.wait(for: .reminder, in: host)
        XCTAssertEqual(access.requests, 0)
    }

    func testAnApplicationWithoutCallVideoIsSaidBeforeTheRecording() async throws {
        let page = SetupState()
        page.applications = [self.browser]
        page.chooseApplication(self.browser)
        let host = self.show(VideoAccess(), try self.makeSettings(isOn: true), page)
        defer { host.close() }
        await self.wait(for: .application, in: host)
        XCTAssertFalse(self.isShown(self.allowScreen, in: host), "An access that changes nothing is not asked for")
        let modules = MeetingCommunicationModuleHost.snapshot
        for application in modules.callWindowVideoApplications + modules.callPageVideoServices {
            XCTAssertTrue(self.says(application, in: host), host.dump())
            XCTAssertTrue(MeetingCallVideoReason.windowNotFound.message.contains(application))
        }
        page.video = self.window
        await self.wait(for: .reminder, in: host)
    }

    func testEveryLineAndReasonIsTranslated() {
        for line in [
            "Record video", "Record the call window automatically", "Call window, auto (%@)", "Choose a source…",
            "Protected meetings are recorded without video.", "Video needs Screen Recording access.", "Video needs Accessibility access.",
            "Tell the participants about the video recording.",
            "The call window is found in apps: %@. In a browser, only in Chrome: %@. Choose another source in Video.",
            "Finds the call window in apps: %@. In a browser, records only the call page and only in Chrome: %@. Works when computer audio is recorded. You can choose otherwise for each recording.",
            "When you share your screen or a window in %@, the video includes it too.",
            "For calls in Chrome, a shared tab is included too. Begin sharing during the recording. A shared screen also needs macOS 27 or later and a single monitor.",
            "No video yet: the call window has not been found. It is found in apps: %@. In a browser, only in Chrome: %@. The sound is not affected.",
            "Applies to the next recording of a source you choose. The automatic call window has its own quality.",
        ] {
            XCTAssertNotEqual(AppBrand.text(line, locale: PichiInterfaceLanguage.russian.locale), line)
        }
        XCTAssertEqual(Set(MeetingCallVideoReason.allCases.map(\.message)).count, MeetingCallVideoReason.allCases.count)
    }

    func testTheRowSaysWhatTheNextRecordingDoes() throws {
        let settings = try self.makeSettings()
        let off = AppLocalization.text("Off"), on = MeetingCallVideoText.source, choose = AppLocalization.text("Choose a source…")
        func label(
            _ mode: MeetingCaptureMode = .onlineCall,
            microphoneOff: Bool = false,
            application: String? = nil
        ) -> String {
            settings.automaticVideoLabel(
                mode: mode,
                microphoneOff: microphoneOff,
                application: application.map { MeetingVideoWindowFixture.selection($0) }
            )
        }
        XCTAssertTrue(on.contains("Zoom"))
        XCTAssertEqual(label(), off)
        settings.nextMeetingHasVideo = true
        XCTAssertEqual(label(), on)
        settings.meetingVideoEnabled = true
        XCTAssertEqual(label(), on)
        settings.nextMeetingHasVideo = false
        XCTAssertEqual(label(), off)
        settings.meetingVideoEnabled = true
        XCTAssertEqual(label(), on, "The later choice counts")
        XCTAssertEqual(label(.systemAudio), on)
        XCTAssertEqual(label(.inRoom), off)
        XCTAssertEqual(label(microphoneOff: true), off)
        XCTAssertEqual(label(application: "us.zoom.xos"), on)
        for bundle in ["com.apple.Safari", "com.tinyspeck.slackmacgap", "ru.keepcoder.Telegram"] {
            XCTAssertEqual(label(application: bundle), choose, bundle)
        }
        for bundle in ["com.microsoft.teams2", "com.google.Chrome"] { XCTAssertEqual(label(application: bundle), on, bundle) }
        settings.meetingPIIRedactionEnabled = true
        XCTAssertEqual(label(), off)
    }

    func testTheChoiceForOneRecordingWinsOverTheSavedSetting() throws {
        self.keepSharedSetting(isOn: nil)
        XCTAssertTrue(SettingsStore.shared.defaults === PrivateProfileDefaults.shared)
        // Its own store over the same values: the setter of the shared one also reaches the running app.
        let settings = SettingsStore(defaults: PrivateProfileDefaults.shared, initializeDesktop: false)
        var configuration = self.configuration
        func isWanted() -> Bool { MeetingCallVideoParts().isWanted(for: configuration) }
        for isOn in [nil, true, false] {
            if let isOn { settings.meetingVideoEnabled = isOn }
            configuration.recordsCallWindow = nil
            XCTAssertEqual(isWanted(), isOn ?? false)
            for choice in [true, false] {
                configuration.recordsCallWindow = choice
                XCTAssertEqual(isWanted(), choice)
                XCTAssertEqual(settings.meetingVideoEnabled, isOn ?? false)
            }
        }
        configuration.recordsCallWindow = true
        configuration.mode = .inRoom
        configuration.applicationAudioScope = nil
        XCTAssertFalse(isWanted(), "There is no call to find")
    }

    func testAConfigurationSavedBeforeTheChoiceIsRead() throws {
        var configuration = self.configuration
        configuration.recordsCallWindow = false
        let saved = try JSONEncoder().encode(configuration)
        XCTAssertEqual(try JSONDecoder().decode(MeetingCaptureConfiguration.self, from: saved).recordsCallWindow, false)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        XCTAssertNotNil(fields.removeValue(forKey: "recordsCallWindow"))
        let older = try JSONDecoder().decode(MeetingCaptureConfiguration.self, from: JSONSerialization.data(withJSONObject: fields))
        configuration.recordsCallWindow = nil
        XCTAssertEqual(older, configuration)
    }

    func testTheGeneralSettingIsSavedAndNamesTheApplications() async throws {
        let access = VideoAccess(), settings = try self.makeSettings()
        let view = MeetingVideoSetting(settings: settings).environment(\.meetingVideoAccess, access.environment)
        let host = PichiMeetingUIHost(view, size: NSSize(width: 460, height: 300))
        defer { host.close() }
        await self.wait(for: self.general, in: host)
        let modules = MeetingCommunicationModuleHost.snapshot
        for application in modules.callWindowVideoApplications + modules.callPageVideoServices {
            XCTAssertTrue(self.says(application, in: host), host.dump())
        }
        XCTAssertTrue(self.says(MeetingCallVideoText.sharing, in: host), host.dump())
        XCTAssertEqual(access.checks, 0)
        access.allow(screen: true, accessibility: false)
        try self.press(self.general, in: host)
        await self.wait(for: "\(self.general).allow-accessibility", in: host)
        XCTAssertTrue(settings.meetingVideoEnabled)
        XCTAssertEqual(access.requests, 0)
        try self.press(self.general, in: host)
        await host.settle { !settings.meetingVideoEnabled }
        XCTAssertFalse(settings.meetingVideoEnabled)
    }

    func testTheSwitchOfThePageIsForTheNextRecordingWhereverItStarts() async throws {
        self.keepSharedSetting(isOn: true)
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let settings = SettingsStore.shared, page = SetupState()
        func isWantedElsewhere() -> Bool { MeetingCallVideoParts().isWanted(for: self.configuration) }
        let host = self.showPage(page)
        defer { host.close() }
        await self.wait(for: self.videoSwitch, in: host)
        XCTAssertTrue(self.isShown("meeting.setup.video", in: host), "The row stays for the choice of a source")
        XCTAssertTrue(try self.isOn(self.videoSwitch, in: host))
        XCTAssertTrue(self.says(MeetingCallVideoText.source, in: host), host.dump())
        XCTAssertTrue(isWantedElsewhere())
        let place = host.window.convertFromScreen(
            AccessibilityTree.frame(of: try XCTUnwrap(AccessibilityTree.element(self.videoSwitch, under: host.view)))
        )
        XCTAssertFalse(place.isEmpty)
        XCTAssertTrue(host.view.bounds.contains(place), "\(place)")

        try self.press(self.videoSwitch, in: host)
        await host.settle { !self.says(MeetingCallVideoText.source, in: host) }
        XCTAssertFalse(self.says(MeetingCallVideoText.source, in: host))
        XCTAssertTrue(settings.meetingVideoEnabled)
        XCTAssertFalse(isWantedElsewhere(), "A recording that begins away from the page has no video either")

        page.video = self.window
        await host.settle { self.says("Demo · Plan", in: host) }
        XCTAssertTrue(try self.isOn(self.videoSwitch, in: host), "The chosen source is recorded")
        XCTAssertFalse(settings.nextMeetingHasVideo, "The chosen source belongs to the page")
        try self.press(self.videoSwitch, in: host)
        await host.settle { page.video == nil }
        XCTAssertNil(page.video, "Without video there is no source chosen by hand either")
        XCTAssertFalse(settings.nextMeetingHasVideo)
        XCTAssertEqual(page.starts, 0)

        page.state = .processing(session: PichiMeetingUIFixtures.session("Call", state: .processing), stage: .transcribing)
        await host.settle { !self.isShown(self.videoSwitch, in: host) }
        page.state = .setup(isStarting: false, recentSession: nil)
        await self.wait(for: self.videoSwitch, in: host)
        XCTAssertFalse(try self.isOn(self.videoSwitch, in: host), "Nothing was recorded, so the choice still waits")

        var inRoom = self.configuration
        inRoom.mode = .inRoom
        inRoom.applicationAudioScope = nil
        XCTAssertFalse(MeetingCallVideoParts().takeWanted(for: inRoom))
        XCTAssertFalse(isWantedElsewhere(), "A meeting without a call does not use it up")
        XCTAssertFalse(MeetingCallVideoParts().takeWanted(for: self.configuration))
        XCTAssertTrue(isWantedElsewhere(), "Only one recording goes without video")
        page.state = .processing(session: PichiMeetingUIFixtures.session("Call", state: .processing), stage: .transcribing)
        await host.settle { !self.isShown(self.videoSwitch, in: host) }
        page.state = .setup(isStarting: false, recentSession: nil)
        await self.wait(for: self.videoSwitch, in: host)
        XCTAssertTrue(try self.isOn(self.videoSwitch, in: host))
        XCTAssertTrue(settings.meetingVideoEnabled)
    }

    func testTheSwitchOfThePageIsShownOnlyForComputerAudioAndNotWhileStarting() async throws {
        self.keepSharedSetting(isOn: false)
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let page = SetupState()
        let host = self.showPage(page)
        defer { host.close() }
        await self.wait(for: self.videoSwitch, in: host)
        try self.press(self.videoSwitch, in: host)
        await host.settle { SettingsStore.shared.nextMeetingHasVideo }
        XCTAssertTrue(SettingsStore.shared.nextMeetingHasVideo)
        XCTAssertFalse(SettingsStore.shared.meetingVideoEnabled)
        XCTAssertTrue(try self.isOn(self.videoSwitch, in: host))

        page.state = .setup(isStarting: true, recentSession: nil)
        await host.settle { self.isSwitchEnabled(in: host) == false }
        XCTAssertEqual(self.isSwitchEnabled(in: host), false)
        page.state = .setup(isStarting: false, recentSession: nil)
        await host.settle { self.isSwitchEnabled(in: host) == true }
        XCTAssertEqual(self.isSwitchEnabled(in: host), true)

        page.draft.mode = .inRoom
        await host.settle { !self.isShown(self.videoSwitch, in: host) }
        XCTAssertFalse(self.isShown(self.videoSwitch, in: host))
        XCTAssertEqual(self.shownHints(in: host), [])
        page.draft.mode = .onlineCall
        await self.wait(for: self.videoSwitch, in: host)
        XCTAssertTrue(SettingsStore.shared.nextMeetingHasVideo, "A meeting in person does not change the choice")
    }

    func testTurnOffVideoInThePanelTurnsOffTheAutomaticOneToo() async throws {
        let page = SetupState(), settings = try self.makeSettings(isOn: true)
        page.video = self.window
        var system = MeetingScreenPanel.Sources()
        system.allowed = { true }
        system.hasAccess = { true }
        system.choices = { _ in [] }
        let source = Binding(get: { page.video }, set: { page.video = $0 })
        source.turningOff(settings).wrappedValue = self.window
        XCTAssertTrue(settings.nextMeetingHasVideo, "A chosen source leaves the choice alone")
        let host = PichiMeetingUIHost(
            MeetingScreenPanel(selected: source.turningOff(settings), system: system),
            size: NSSize(width: 560, height: 520)
        )
        defer { host.close() }
        func button() -> NSObject? { AccessibilityTree.elements(labelled: AppLocalization.text("Turn off video"), under: host.view).first }
        await host.settle { button() != nil }
        AccessibilityTree.press(try XCTUnwrap(button(), host.dump()))
        await host.settle { page.video == nil }
        XCTAssertNil(page.video)
        XCTAssertFalse(settings.nextMeetingHasVideo)
        XCTAssertTrue(settings.meetingVideoEnabled)
    }

    func testTheChoiceInThePromptIsForItsRecordingAlone() async throws {
        for isOn in [true, false] {
            self.keepSharedSetting(isOn: isOn)
            let profile = try PichiMeetingGuestProfile(composingAccount: true)
            defer { profile.restore() }
            var requests: [MeetingCaptureConfiguration] = []
            let zoom = MeetingVideoWindowFixture.selection("us.zoom.xos", processID: 42)
            let controller = self.prompt(zoom) { requests.append($0) }
            func open() async {
                controller.handleShortcut()
                _ = await self.settle { controller.canConfirm }
                XCTAssertTrue(controller.canConfirm)
            }
            func change() async throws {
                let host = PichiMeetingUIHost(MeetingRecordingSourcePromptContent(controller: controller), size: NSSize(width: 392, height: 348))
                defer { host.close() }
                await self.wait(for: self.promptSwitch, in: host)
                XCTAssertEqual(try self.isOn(self.promptSwitch, in: host), isOn)
                XCTAssertEqual(self.isShown(self.promptSource, in: host), isOn)
                try self.press(self.promptSwitch, in: host)
                await host.settle { controller.snapshot?.recordsCallWindow == !isOn }
                XCTAssertEqual(try self.isOn(self.promptSwitch, in: host), !isOn)
                XCTAssertEqual(self.isShown(self.promptSource, in: host), !isOn)
            }
            await open()
            try await change()
            controller.cancel()
            XCTAssertTrue(requests.isEmpty)

            await open()
            XCTAssertNil(controller.snapshot?.recordsCallWindow, "A closed prompt leaves nothing")
            try await change()
            controller.refresh()
            _ = await self.settle { controller.canConfirm }
            XCTAssertEqual(controller.snapshot?.recordsCallWindow, !isOn, "New sources do not undo the choice")
            controller.confirm()
            _ = await self.settle { !controller.isPresented }
            await open()
            controller.confirm()
            _ = await self.settle { !controller.isPresented }

            XCTAssertEqual(requests.map(\.recordsCallWindow), [!isOn, nil])
            XCTAssertEqual(requests.map { MeetingCallVideoParts().isWanted(for: $0) }, [!isOn, isOn])
            XCTAssertEqual(SettingsStore.shared.meetingVideoEnabled, isOn)
        }
    }

    func testThePromptStartsWithTheChoiceForTheNextRecording() async throws {
        for isOn in [true, false] {
            self.keepSharedSetting(isOn: isOn)
            let profile = try PichiMeetingGuestProfile(composingAccount: true)
            defer { profile.restore() }
            let controller = self.prompt(MeetingVideoWindowFixture.selection("us.zoom.xos", processID: 42)) { _ in }
            SettingsStore.shared.nextMeetingHasVideo = !isOn
            controller.handleShortcut()
            _ = await self.settle { controller.canConfirm }
            let host = PichiMeetingUIHost(MeetingRecordingSourcePromptContent(controller: controller), size: NSSize(width: 392, height: 348))
            defer { host.close() }
            await self.wait(for: self.promptSwitch, in: host)
            XCTAssertEqual(try self.isOn(self.promptSwitch, in: host), !isOn)
            controller.cancel()
            XCTAssertEqual(SettingsStore.shared.nextMeetingHasVideo, !isOn, "A closed prompt records nothing")
        }
    }

    func testTheChoiceForTheNextRecordingStaysInItsProfile() throws {
        self.keepSharedSetting(isOn: false)
        SettingsStore.shared.nextMeetingHasVideo = true
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        XCTAssertNil(MeetingNextVideoChoice.shared.value)
    }

    func testThePromptRecordsTheSourceChosenOnThePage() async throws {
        self.keepSharedSetting(isOn: false)
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let bounds = MeetingVideoWindow.Bounds(rect: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let display = MeetingVideoWindow.Display(id: 7, bounds: bounds, rotation: 0, serial: 1)
        let area = MeetingVideoWindow.Bounds(rect: CGRect(x: 10, y: 10, width: 640, height: 480))
        func source(_ selection: MeetingVideoWindow.ScreenSelection, generation: UUID = PrivateProfileStorage.current.generation) -> MeetingVideoWindow {
            MeetingVideoWindow(
                id: 7,
                processID: 99,
                bundleID: "com.example.slides",
                application: "Slides",
                title: "Plan",
                generation: generation,
                screenSelection: selection
            )
        }
        let zoom = MeetingVideoWindowFixture.selection("us.zoom.xos", processID: 42)
        var requests: [MeetingCaptureConfiguration] = []
        var fails = false
        let controller = self.prompt(zoom, fails: { fails }) { requests.append($0) }
        let selections: [MeetingVideoWindow.ScreenSelection] = [
            .display(display), .region(display, area), .window(startedMicros: 1), .application(display, startedMicros: 1),
        ]
        for selection in selections {
            let chosen = source(selection)
            requests = []
            fails = true
            controller.handleShortcut(windowVideo: chosen)
            _ = await self.settle { controller.errorMessage != nil }
            fails = false
            controller.refresh()
            _ = await self.settle { controller.canConfirm }
            let host = PichiMeetingUIHost(MeetingRecordingSourcePromptContent(controller: controller), size: NSSize(width: 392, height: 348))
            defer { host.close() }
            await self.wait(for: self.promptSource, in: host)
            XCTAssertTrue(try self.isOn(self.promptSwitch, in: host))
            XCTAssertTrue(self.says(chosen.sourceLabel, in: host), host.dump())

            controller.selectSystemAudio()
            await host.settle(timeout: 0.2)
            controller.selectApplication(zoom)
            await host.settle(timeout: 0.2)
            XCTAssertEqual(controller.snapshot?.windowVideo, chosen, "The sound does not change the picture")
            controller.refresh()
            _ = await self.settle { controller.canConfirm }
            controller.confirm()
            _ = await self.settle { !controller.isPresented }
            XCTAssertEqual(requests.map(\.windowVideo), [chosen])

            controller.handleShortcut(windowVideo: chosen)
            _ = await self.settle { controller.canConfirm }
            await self.wait(for: self.promptSource, in: host)
            try self.press(self.promptSwitch, in: host)
            await host.settle { controller.snapshot?.windowVideo == nil }
            controller.refresh()
            _ = await self.settle { controller.canConfirm }
            XCTAssertNil(controller.snapshot?.windowVideo, "New sources do not bring back a removed one")
            controller.cancel()
            controller.handleShortcut()
            _ = await self.settle { controller.canConfirm }
            XCTAssertNil(controller.snapshot?.windowVideo, "The next prompt starts anew")
            controller.cancel()
        }
        controller.handleShortcut(windowVideo: source(.display(display), generation: UUID()))
        _ = await self.settle { controller.canConfirm }
        XCTAssertNil(controller.snapshot?.windowVideo, "A choice of another profile is not used")
        controller.cancel()
    }

    func testThePromptNamesTheCallWindowOrTheChosenOne() async throws {
        let settings = try self.makeSettings(isOn: true), page = SetupState()
        let host = self.showPicker(settings, page, application: MeetingVideoWindowFixture.selection("us.zoom.xos"))
        defer { host.close() }
        await self.wait(for: self.promptSource, in: host)
        XCTAssertTrue(self.says(MeetingCallVideoText.source, in: host), host.dump())
        let link = try XCTUnwrap(AccessibilityTree.element(self.promptSource, under: host.view))
        let place = host.window.convertFromScreen(AccessibilityTree.frame(of: link))
        XCTAssertGreaterThan(place.width, 0)
        XCTAssertLessThanOrEqual(place.maxX, host.view.bounds.maxX, "Both fit the narrow prompt")
        XCTAssertLessThan(place.height, 24, "In one line")

        page.video = self.window
        await host.settle { self.says("Demo · Plan", in: host) }
        XCTAssertTrue(self.says("Demo · Plan", in: host), host.dump())
        try self.press(self.promptSwitch, in: host)
        await host.settle { page.video == nil }
        XCTAssertNil(page.video)
        XCTAssertEqual(page.recordsCallWindow, false, "Off is off for the automatic video too")
        XCTAssertFalse(self.isShown(self.promptSource, in: host))
        XCTAssertTrue(settings.meetingVideoEnabled)
    }

    func testThePromptPromisesNoCallWindowThatCannotBeFound() async throws {
        let settings = try self.makeSettings(isOn: true)
        let browser = self.showPicker(settings, SetupState(), application: MeetingVideoWindowFixture.selection("com.apple.Safari"))
        defer { browser.close() }
        await self.wait(for: self.promptSwitch, in: browser)
        XCTAssertFalse(try self.isOn(self.promptSwitch, in: browser))
        XCTAssertFalse(self.isShown(self.promptSource, in: browser))
        let computer = self.showPicker(settings, SetupState(), application: nil)
        defer { computer.close() }
        await self.wait(for: self.promptSource, in: computer)
        XCTAssertTrue(try self.isOn(self.promptSwitch, in: computer))
    }

    private final class SetupState: ObservableObject {
        @Published var draft = MeetingTranscriptionSetupDraft(
            defaults: .unconfigured,
            autoDetectEnabled: false,
            browserDetectionEnabled: false,
            fallbackLanguageCode: "ru"
        )
        @Published var state = MeetingTranscriptionCanvasState.setup(isStarting: false, recentSession: nil)
        @Published var video: MeetingVideoWindow?
        @Published var recordsCallWindow: Bool?
        @Published var applications: [MeetingApplicationOption] = []
        @Published var offersScreenAccess = false
        var starts = 0

        func chooseApplication(_ application: MeetingApplicationOption) {
            self.draft.applicationAudioScope = .selectedApplication
            self.draft.usesAutomaticApplication = false
            self.draft.selectedApplicationID = application.id
        }
    }

    private let browser = MeetingApplicationOption(identity: MeetingVideoWindowFixture.selection("com.apple.Safari", processID: 70))
    private let window = MeetingVideoWindow(
        id: 4,
        processID: 33,
        bundleID: "test",
        application: "Demo",
        title: "Plan",
        generation: PrivateProfileStorage.current.generation,
        screenSelection: .window(startedMicros: 8)
    )
    private let configuration = MeetingCaptureConfiguration(
        mode: .onlineCall,
        title: "Call",
        applicationAudioScope: .systemAudio,
        microphone: .init(captureDeviceID: "mic", displayName: "Synthetic")
    )

    private struct HostedSwitch: View {
        @ObservedObject var page: SetupState
        let access: VideoAccess
        let settings: SettingsStore

        var body: some View {
            MeetingVideoSwitch(
                mode: self.page.draft.mode,
                microphoneOff: false,
                application: self.page.applications.first?.identity,
                source: self.$page.video,
                isStarting: false,
                pageOffersScreenAccess: self.page.offersScreenAccess,
                settings: self.settings
            )
            .environment(\.meetingVideoAccess, self.access.environment)
        }
    }

    private struct PickerPage: View {
        @ObservedObject var page: SetupState
        let settings: SettingsStore
        let application: MeetingApplicationIdentity?

        var body: some View {
            MeetingWindowVideoPicker(
                selected: self.$page.video,
                recordsCallWindow: self.$page.recordsCallWindow,
                application: self.application,
                settings: self.settings
            )
        }
    }

    private struct SetupPage: View {
        @ObservedObject var page: SetupState
        let access: VideoAccess
        let notes = MeetingNotesModel { _, _ in throw CancellationError() }

        var body: some View {
            MeetingTranscriptionCanvas(
                setupDraft: self.$page.draft,
                windowVideo: self.$page.video,
                state: self.page.state,
                applications: self.page.applications,
                microphones: [],
                readiness: .checking,
                errorMessage: nil,
                notes: self.notes,
                onStart: { self.page.starts += 1 },
                onStop: {},
                onRetrySession: { _ in },
                onRevealAudio: { _ in },
                onRecordAgain: { _ in },
                onCopyTranscript: { _, _ in true },
                onExportTranscript: { _, _, _ in },
                onReassignSegments: { _, _, _ in },
                onNameUnknownSegment: { _, _, _ in },
                onUndoCorrection: { _ in false },
                onRenameSession: { _, _ in },
                onAssignSpeakers: { _, _ in nil },
                canUndoCorrection: { _ in false },
                isQuiescent: true,
                onRepairSetup: {},
                isRetrying: false,
                onCloseSelection: nil
            )
            .environment(\.meetingVideoAccess, self.access.environment)
        }
    }

    private func show(_ access: VideoAccess, _ settings: SettingsStore, _ page: SetupState? = nil) -> PichiMeetingUIHost {
        PichiMeetingUIHost(HostedSwitch(page: page ?? SetupState(), access: access, settings: settings), size: NSSize(width: 420, height: 300))
    }

    private func showPage(_ page: SetupState) -> PichiMeetingUIHost {
        PichiMeetingUIHost(SetupPage(page: page, access: VideoAccess()), size: NSSize(width: 520, height: 820))
    }

    /// The prompt is 392 points wide with 16 points on each side.
    private func showPicker(_ settings: SettingsStore, _ page: SetupState, application: MeetingApplicationIdentity?) -> PichiMeetingUIHost {
        PichiMeetingUIHost(PickerPage(page: page, settings: settings, application: application), size: NSSize(width: 360, height: 40))
    }

    private func prompt(
        _ application: MeetingApplicationIdentity,
        fails: @escaping () -> Bool = { false },
        start: @escaping (MeetingCaptureConfiguration) -> Void
    ) -> MeetingRecordingSourcePromptController {
        let shared = SettingsStore.shared.defaults, recent = SettingsStore.Keys.meetingRecentApplication
        let kept = PichiDefaultsSnapshot(shared, keys: [SettingsStore.Keys.fluidMeetEnabled, SettingsStore.Keys.meetingRecordingDefaults, recent])
        shared.set(true, forKey: SettingsStore.Keys.fluidMeetEnabled)
        shared.removeObject(forKey: recent)
        self.addTeardownBlock { @MainActor in kept.restore() }
        var defaults = MeetingRecordingDefaults.unconfigured
        defaults.mode = .onlineCall
        defaults.applicationAudioScope = .selectedApplication
        let microphone = MeetingMicrophoneIdentity(captureDeviceID: "mic", coreAudioUID: "mic", displayName: "Synthetic")
        let snapshot = MeetingRecordingSourceSnapshot(
            defaults: defaults,
            applications: [application],
            microphones: MeetingMicrophoneCatalogSnapshot(identities: [microphone], defaultCoreAudioUID: "mic"),
            selectedApplication: application,
            selectedMicrophoneID: "mic"
        )
        return MeetingRecordingSourcePromptController(showsPanel: false, load: { _ in
            if fails() { throw MeetingCaptureError.microphoneUnavailable }
            return snapshot
        }, start: {
            start(try $0.configuration(applications: $0.applications, microphones: $0.microphones.identities))
        })
    }

    private func settle(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        return condition()
    }

    private func says(_ text: String, in host: PichiMeetingUIHost) -> Bool {
        AccessibilityTree.texts(under: host.view).contains { $0.contains(text) }
    }

    private func isOn(_ identifier: String, in host: PichiMeetingUIHost) throws -> Bool {
        AccessibilityTree.isOn(try XCTUnwrap(AccessibilityTree.element(identifier, under: host.view), identifier))
    }

    private func shownHints(in host: PichiMeetingUIHost) -> [MeetingVideoHint] {
        MeetingVideoHint.allCases.filter { self.isShown("\(self.videoSwitch).\($0.rawValue)", in: host) }
    }

    private func wait(for hint: MeetingVideoHint, in host: PichiMeetingUIHost, line: UInt = #line) async {
        await host.settle { self.shownHints(in: host) == [hint] }
        XCTAssertEqual(self.shownHints(in: host), [hint], line: line)
    }

    private func isSwitchEnabled(in host: PichiMeetingUIHost) -> Bool? {
        AccessibilityTree.element(self.videoSwitch, under: host.view).flatMap(AccessibilityTree.isEnabled)
    }

    private func isShown(_ identifier: String, in host: PichiMeetingUIHost) -> Bool {
        AccessibilityTree.element(identifier, under: host.view) != nil
    }

    private func wait(for identifier: String, in host: PichiMeetingUIHost, line: UInt = #line) async {
        let isShown = await host.settle { self.isShown(identifier, in: host) }
        XCTAssertTrue(isShown, identifier, line: line)
    }

    private func press(_ identifier: String, in host: PichiMeetingUIHost) throws {
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element(identifier, under: host.view), identifier))
    }

    private func makeSettings(isOn: Bool = false) throws -> SettingsStore {
        let name = "MeetingVideoSwitchTests-\(UUID().uuidString)"
        self.addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        if isOn { defaults.set(true, forKey: SettingsStore.Keys.meetingVideoEnabled) }
        return SettingsStore(defaults: defaults, initializeDesktop: false)
    }

    private func keepSharedSetting(isOn: Bool?) {
        let defaults = SettingsStore.shared.defaults, key = SettingsStore.Keys.meetingVideoEnabled
        let kept = PichiDefaultsSnapshot(defaults, keys: [key])
        if let isOn { defaults.set(isOn, forKey: key) } else { defaults.removeObject(forKey: key) }
        self.addTeardownBlock { @MainActor in kept.restore() }
    }
}

/// Stands in for macOS, which is never asked here.
@MainActor
private final class VideoAccess {
    private final nonisolated class Screen: @unchecked Sendable {
        private let lock = NSLock()
        private var allowed = false
        private var count = 0
        var checks: Int { self.lock.withLock { self.count } }
        func allow(_ allowed: Bool) { self.lock.withLock { self.allowed = allowed } }
        func check() -> Bool {
            self.lock.withLock {
                self.count += 1
                return self.allowed
            }
        }
    }

    final class Guide: PermissionDragGuidePresenting {
        private(set) var panes: [URL] = []
        func present(
            instruction: String,
            settingsPaneURL: URL,
            isGranted: @escaping @Sendable () -> Bool,
            onGranted: @escaping @MainActor () -> Void
        ) -> UUID {
            self.panes.append(settingsPaneURL)
            return UUID()
        }

        func dismiss(requestID: UUID) {}
    }

    let guide = Guide()
    var accessibilityOpened = 0
    private(set) var requests = 0
    private(set) lazy var controller = DictationScreenPermissionController(
        check: { [screen] in screen.check() },
        request: { [weak self] in
            self?.requests += 1
            return false
        },
        guide: self.guide
    )
    private let screen = Screen()
    private var isAccessibilityAllowed = false
    private var accessibilityChecks = 0

    var checks: Int { self.screen.checks + self.accessibilityChecks }

    func allow(screen: Bool, accessibility: Bool) {
        self.screen.allow(screen)
        self.isAccessibilityAllowed = accessibility
    }

    var environment: MeetingVideoAccess {
        .init(
            makeScreenAccess: { self.controller },
            checkAccessibility: { self.checkAccessibility() },
            openAccessibilitySettings: { self.accessibilityOpened += 1 }
        )
    }

    private func checkAccessibility() -> Bool {
        self.accessibilityChecks += 1
        return self.isAccessibilityAllowed
    }
}
