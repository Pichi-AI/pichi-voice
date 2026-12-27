import ApplicationServices
import XCTest
@testable import FluidVoice_Debug

final class MeetingZoomParticipantMonitorTests: XCTestCase {
    private typealias Labels = MeetingZoomParticipantLabels
    private let queue = DispatchQueue(label: "meeting.zoom.participants.tests")
    private let rosters = MeetingZoomCallRosterStore()
    private let pause = MeetingCallReadingPause()
    private let window = AXUIElementCreateApplication(getpid())

    func testTileLabelSuppliesNameAndMicrophoneInBothLanguages() {
        XCTAssertEqual(Labels.tile("Имя А, Звук компьютера включен, Video off"), self.person("Имя А", .on))
        XCTAssertEqual(Labels.tile("Имя А, Звук компьютера выключен, Video off"), self.person("Имя А", .off))
        XCTAssertEqual(Labels.tile("Имя А, Звук компьютера отключён"), self.person("Имя А", .off))
        XCTAssertEqual(Labels.tile("Person A, Computer audio unmuted, Video off"), self.person("Person A", .on))
        XCTAssertEqual(Labels.tile("Person A, Computer audio muted"), self.person("Person A", .off))
    }

    func testTileNameKeepsCommasAndStatusWordsChosenByThePerson() {
        XCTAssertEqual(Labels.tile("Фамилия, Имя, Звук компьютера включен"), self.person("Фамилия, Имя", .on))
        XCTAssertEqual(Labels.tile("Фамилия,Имя, Звук компьютера включен"), self.person("Фамилия,Имя", .on))
        XCTAssertEqual(
            Labels.tile("Person, Computer audio muted, Computer audio unmuted"),
            self.person("Person, Computer audio muted", .on)
        )
    }

    func testUnknownTileLabelDoesNotInventAParticipant() {
        for label in [nil, "", "Имя А", "Имя А, Новый статус", "Video off", "Звук компьютера включен", ", Звук компьютера включен"] {
            XCTAssertNil(Labels.tile(label), label ?? "nil")
        }
    }

    func testTileWithoutComputerAudioStillCountsAsAPerson() {
        XCTAssertEqual(Labels.tile("Имя А, Video off"), self.person("Имя А", .unknown))
    }

    func testPanelTextSeparatesRolesAndTheLocalUserFromTheName() {
        XCTAssertEqual(Labels.panel("Имя А (Организатор, я)"), self.person("Имя А", .unknown, local: true))
        XCTAssertEqual(Labels.panel("Person A (Host, me)"), self.person("Person A", .unknown, local: true))
        XCTAssertEqual(Labels.panel("Имя Б (Гость)"), self.person("Имя Б", .unknown))
        XCTAssertEqual(Labels.panel("Имя Б"), self.person("Имя Б", .unknown))
        XCTAssertEqual(Labels.panel("Имя Б (Отдел продаж)"), self.person("Имя Б (Отдел продаж)", .unknown))
        XCTAssertEqual(Labels.panel("Имя А (я, Новая роль)"), self.person("Имя А", .unknown, local: true))
        XCTAssertNil(Labels.panel(" "))
        XCTAssertNil(Labels.panel("(я)"))
    }

    func testOnePersonOnBothSurfacesIsCountedOnce() {
        let merged = MeetingZoomParticipantRoster.merged(
            tiles: [self.person("Имя А", .on), self.person("Имя Б", .off)],
            panel: [self.person("Имя А", .unknown, local: true), self.person("Имя Б", .unknown), self.person("Имя В", .unknown)]
        )
        XCTAssertEqual(merged, [
            self.person("Имя А", .on, local: true),
            self.person("Имя Б", .off),
            self.person("Имя В", .unknown),
        ])
    }

    func testTwoPeopleWithTheSameNameStaySeparateWithoutGuessingTheLocalUser() {
        let merged = MeetingZoomParticipantRoster.merged(
            tiles: [self.person("Имя А", .on), self.person("Имя А", .off)],
            panel: [self.person("Имя А", .unknown, local: true), self.person("Имя А", .unknown)]
        )
        XCTAssertEqual(merged, [self.person("Имя А", .on), self.person("Имя А", .off)])
    }

    func testLogReportsNumbersAndStatesOnceWithoutNames() async {
        let source = ScriptedSource([self.reading()])
        let log = LogCapture()
        let monitor = MeetingZoomParticipantMonitor(source: source, queue: self.queue, rosters: self.rosters, pause: self.pause, logger: { log.append($0) })
        await self.poll(monitor, at: 10)
        await self.poll(monitor, at: 11)

        XCTAssertEqual(log.lines, [
            "zoom_participants tiles=2 panel=2 unrecognized_tiles=0 p1=self,mic_on p2=mic_off",
        ])
        XCTAssertFalse(log.lines.joined().contains("Имя"))
        XCTAssertEqual(monitor.participants.map(\.name), ["Имя А", "Имя Б"])
    }

    func testFailedReadKeepsKnownParticipantsAndReportsOnlyTheFailure() async {
        let source = ScriptedSource([
            self.reading(),
            MeetingZoomParticipantReading(tiles: .unavailable, panel: .unavailable),
        ])
        let log = LogCapture()
        let monitor = MeetingZoomParticipantMonitor(source: source, queue: self.queue, rosters: self.rosters, pause: self.pause, logger: { log.append($0) })
        await self.poll(monitor, at: 10)
        await self.poll(monitor, at: 11)

        XCTAssertEqual(monitor.participants.map(\.name), ["Имя А", "Имя Б"])
        XCTAssertEqual(log.lines.last, "zoom_participants tiles=failed panel=failed unrecognized_tiles=0 p1=self,mic_on p2=mic_off")
    }

    func testPanelFailureKeepsItsPeopleAndTheLocalUser() async {
        let tiles = MeetingZoomParticipantSurface.read([MeetingZoomParticipantRow(participant: self.person("Имя А", .off))])
        let source = ScriptedSource([
            self.reading(),
            MeetingZoomParticipantReading(tiles: tiles, panel: .unavailable),
            MeetingZoomParticipantReading(tiles: tiles, panel: .absent),
        ])
        let monitor = MeetingZoomParticipantMonitor(source: source, queue: self.queue, rosters: self.rosters, pause: self.pause, logger: { _ in })
        await self.poll(monitor, at: 10)
        await self.poll(monitor, at: 11)
        XCTAssertEqual(monitor.participants, [self.person("Имя А", .off, local: true), self.person("Имя Б", .unknown)])
        await self.poll(monitor, at: 12)
        XCTAssertEqual(monitor.participants, [self.person("Имя А", .off)])
    }

    func testTreeReadsGalleryTilesAndParticipantPanel() {
        let reading = self.read(self.zoomWindow())
        XCTAssertEqual(reading.tiles.rows.map(\.participant), [self.person("Имя А", .off), self.person("Имя Б", .on)])
        XCTAssertEqual(reading.panel.rows.map(\.participant), [
            self.person("Имя А", .unknown, local: true),
            self.person("Имя Б", .unknown),
        ])
        XCTAssertEqual(reading.unrecognizedTiles, 0)
    }

    func testTreeReadsASingleTileOutsideTheGalleryAndReportsAClosedPanel() {
        let window = Node("AXWindow", children: [Node("AXTabGroup", description: "Имя А, Звук компьютера включен")])
        let reading = self.read(window)
        XCTAssertEqual(reading.tiles.rows.map(\.participant), [self.person("Имя А", .on)])
        XCTAssertEqual(reading.panel, .absent)
    }

    func testTreeIgnoresHeadingsOtherListsAndUnknownTiles() {
        let window = Node("AXWindow", children: [
            Node("AXTabGroup", description: "Новая подпись"),
            Node("AXOutline", description: "Чат", children: [self.panelRow("Имя В")]),
            Node("AXOutline", description: "Список участников", children: [
                Node("AXCell", children: [Node("AXStaticText", value: "Зал ожидания (1)")]),
                self.panelRow("Имя Б"),
            ]),
        ])
        let reading = self.read(window)
        XCTAssertEqual(reading.tiles, .read([]))
        XCTAssertEqual(reading.unrecognizedTiles, 1)
        XCTAssertEqual(reading.panel.rows.map(\.participant), [self.person("Имя Б", .unknown)])
    }

    func testTreeReportsAFailedWalk() {
        let failed = self.read(self.zoomWindow(), visits: 2)
        XCTAssertEqual(failed, MeetingZoomParticipantReading(tiles: .unavailable, panel: .unavailable))
    }

    func testReadsAtMostOncePerSecond() async {
        let source = ScriptedSource([self.reading()])
        let monitor = MeetingZoomParticipantMonitor(source: source, queue: self.queue, rosters: self.rosters, pause: self.pause, logger: { _ in })
        await self.poll(monitor, at: 10)
        monitor.request(window: self.window, at: 10.9)
        await self.drain()
        XCTAssertEqual(source.readCount, 1)
    }

    func testSlowReadDoesNotBlockTheCallerAndCannotRestoreNamesAfterStop() async {
        let gate = DispatchSemaphore(value: 0)
        let source = ScriptedSource([self.reading()], gate: gate)
        let log = LogCapture()
        let monitor = MeetingZoomParticipantMonitor(source: source, queue: self.queue, rosters: self.rosters, pause: self.pause, logger: { log.append($0) })
        let observer = MeetingZoomMuteStatusObserver(participants: monitor)
        let started = self.expectation(description: "read started")
        source.onRead { started.fulfill() }

        monitor.request(window: self.window, at: 10)
        await self.fulfillment(of: [started], timeout: 5)
        monitor.request(window: self.window, at: 20)
        observer.invalidate()
        gate.signal()
        await self.drain()

        XCTAssertEqual(source.readCount, 1)
        XCTAssertTrue(monitor.participants.isEmpty)
        XCTAssertTrue(log.lines.isEmpty)
    }

    func testStopHandsOverTheCallRosterWithEveryoneSeen() async throws {
        let guest = MeetingZoomParticipantReading(
            tiles: .read([MeetingZoomParticipantRow(participant: self.person("Имя В", .on))]),
            panel: .absent
        )
        let monitor = self.monitor(ScriptedSource([self.reading(), guest]))
        await self.poll(monitor, at: 10)
        await self.poll(monitor, at: 11)
        monitor.stop()
        monitor.stop()

        let roster = try XCTUnwrap(self.roster())
        XCTAssertEqual(roster.names, ["Имя А", "Имя Б", "Имя В"])
        XCTAssertEqual(roster.largestCount, 2)
        XCTAssertEqual(roster.ownNames, ["Имя А"], "The open panel marks the user")
        XCTAssertNotNil(self.roster(), "A repeated transcription can use it again")
    }

    func testMutingInTheCallIdentifiesTheOnlyTileThatFollows() async throws {
        let monitor = self.monitor(ScriptedSource([
            self.tiles(.on, .on),
            self.tiles(.on, .on),
            self.tiles(.off, .on),
            self.tiles(.off, .on),
        ]))
        await self.poll(monitor, own: .on, at: 10)
        await self.poll(monitor, own: .on, at: 11)
        await self.poll(monitor, own: .off, at: 12)
        await self.poll(monitor, own: .off, at: 13)
        monitor.stop()
        XCTAssertEqual(try XCTUnwrap(self.roster()).ownNames, ["Имя А"])
    }

    func testMutingIdentifiesNobodyWhenTheEvidenceIsAmbiguous() async throws {
        typealias Microphone = MeetingZoomParticipant.Microphone
        let cases: [(String, [MeetingZoomParticipantReading], [Microphone])] = [
            (
                "both tiles changed",
                [self.tiles(.on, .on), self.tiles(.on, .on), self.tiles(.off, .off), self.tiles(.off, .off)],
                [.on, .on, .off, .off]
            ),
            (
                "only the other person muted",
                [self.tiles(.on, .on), self.tiles(.on, .on), self.tiles(.on, .off), self.tiles(.on, .off)],
                [.on, .on, .on, .on]
            ),
            (
                "the user's tile followed later",
                [self.tiles(.on, .on), self.tiles(.on, .on), self.tiles(.on, .off), self.tiles(.off, .off)],
                [.on, .on, .off, .off]
            ),
            (
                "the user's tile changed first",
                [self.tiles(.on, .on), self.tiles(.on, .on), self.tiles(.off, .on), self.tiles(.off, .off), self.tiles(.off, .off)],
                [.on, .on, .on, .off, .off]
            ),
            (
                "own state is unknown",
                [self.tiles(.on, .on), self.tiles(.on, .on), self.tiles(.off, .on), self.tiles(.off, .on)],
                [.unknown, .unknown, .unknown, .unknown]
            ),
        ]
        for (label, readings, own) in cases {
            let rosters = MeetingZoomCallRosterStore()
            let monitor = MeetingZoomParticipantMonitor(
                source: ScriptedSource(readings),
                queue: self.queue,
                rosters: rosters,
                pause: self.pause,
                logger: { _ in }
            )
            for (index, microphone) in own.enumerated() {
                await self.poll(monitor, own: microphone, at: 10 + Double(index))
            }
            monitor.stop()
            XCTAssertEqual(try XCTUnwrap(rosters.roster(from: .distantPast, to: .distantFuture), label).ownNames, [], label)
        }
    }

    func testObserverMapsOnlyKnownCallStates() {
        XCTAssertEqual(MeetingZoomMuteStatusObserver.participantMicrophone(.muted), .off)
        XCTAssertEqual(MeetingZoomMuteStatusObserver.participantMicrophone(.unmuted), .on)
        XCTAssertEqual(MeetingZoomMuteStatusObserver.participantMicrophone(.manuallyMuted), .unknown)
        XCTAssertEqual(MeetingZoomMuteStatusObserver.participantMicrophone(nil), .unknown)
    }

    func testGreenOutlineNamesTheSpeakerWhileEveryMicrophoneIsOn() async throws {
        let capturer = ScriptedCapturer([1, 1, 2, nil])
        let log = LogCapture()
        let monitor = self.callMonitor([self.call(.on, .on, .on)], capturer: capturer, log: log)
        for time in 10...13 { await self.pollCall(monitor, at: Double(time)) }
        monitor.stop()

        let turns = try XCTUnwrap(self.roster()?.timeline(ownNames: ["Имя А"])).turns
        XCTAssertEqual(turns, [
            .init(name: "Имя Б", start: 10, end: 11),
            .init(name: "Имя В", start: 11, end: 12),
        ])
        XCTAssertEqual(log.lines.filter { $0.hasPrefix("zoom_speaker ") }, [
            "zoom_speaker framed=p2 image=true open_microphones=3",
            "zoom_speaker framed=p3 image=true open_microphones=3",
            "zoom_speaker framed=none image=true open_microphones=3",
        ])
        XCTAssertEqual(log.lines.last?.hasPrefix("zoom_speaker_summary samples=4 images=4 framed=3 "), true)
        XCTAssertFalse(log.lines.joined().contains("Имя"))
    }

    func testOnlyOpenMicrophoneNamesTheSpeakerWithoutAnImage() async throws {
        let monitor = self.callMonitor([
            self.call(.on, .on, .off),
            self.call(.on, .on, .off),
            self.call(.on, .off, .on),
            self.call(.on, .on, .on),
            self.call(.on, .on, .unknown),
        ], capturer: ScriptedCapturer(nil))
        for time in 10...14 { await self.pollCall(monitor, at: Double(time)) }
        monitor.stop()

        let turns = try XCTUnwrap(self.roster()?.timeline(ownNames: ["Имя А"])).turns
        XCTAssertEqual(turns, [
            .init(name: "Имя Б", start: 10, end: 11),
            .init(name: "Имя В", start: 11, end: 12),
        ])
    }

    func testOutlineOfTheUserOrOfAMutedPersonIsNotTheOthersTurn() async throws {
        let monitor = self.callMonitor(
            [self.call(.on, .on, .off)],
            capturer: ScriptedCapturer([0, 0, 2])
        )
        for time in 10...12 { await self.pollCall(monitor, at: Double(time)) }
        monitor.stop()
        let turns = try XCTUnwrap(self.roster()?.timeline(ownNames: ["Имя А"])).turns
        XCTAssertEqual(turns, [.init(name: "Имя Б", start: 11, end: 12)], "A muted person's outline is stale")
    }

    func testHiddenPersonAndLongPauseGiveNoTurn() async throws {
        let two = MeetingZoomParticipantReading(
            tiles: .read(Array(self.call(.on, .on, .on).tiles.rows.prefix(2))),
            panel: .absent
        )
        let monitor = self.callMonitor([self.call(.on, .on, .on), two, two], capturer: ScriptedCapturer(nil))
        await self.pollCall(monitor, at: 10)
        await self.pollCall(monitor, at: 11)
        await self.pollCall(monitor, at: 20)
        monitor.stop()
        XCTAssertEqual(self.roster()?.timeline(ownNames: ["Имя А"])?.turns, [])
    }

    func testCallOfTwoTakesNoImage() async {
        for (people, images) in [(2, 0), (3, 1)] {
            let capturer = ScriptedCapturer(nil)
            let rows = Array(self.call(.on, .on, .on).tiles.rows.prefix(people))
            let monitor = self.callMonitor([MeetingZoomParticipantReading(tiles: .read(rows), panel: .absent)], capturer: capturer)
            await self.pollCall(monitor, at: 10)
            XCTAssertEqual(capturer.count, images)
        }
    }

    func testLongPauseBetweenReadsIsNotAnybodysTurn() async throws {
        let monitor = self.callMonitor([self.call(.on, .on, .off)], capturer: ScriptedCapturer([1]))
        for time in [10.0, 11, 20, 21] { await self.pollCall(monitor, at: time) }
        monitor.stop()
        let turns = try XCTUnwrap(self.roster()?.timeline(ownNames: ["Имя А"])).turns
        XCTAssertEqual(turns, [.init(name: "Имя Б", start: 10, end: 11), .init(name: "Имя Б", start: 20, end: 21)])
    }

    func testImageArrivingAfterStopChangesNothing() async throws {
        let capturer = ScriptedCapturer([1, 1, 2], holdsAfter: 2)
        let log = LogCapture()
        let monitor = self.callMonitor([self.call(.on, .on, .on)], capturer: capturer, log: log)
        for time in 10...12 { await self.pollCall(monitor, at: Double(time)) }
        monitor.stop()
        let lines = log.lines
        let roster = self.roster()
        XCTAssertEqual(capturer.count, 3)
        capturer.release()
        await self.drain()
        XCTAssertEqual(log.lines, lines)
        XCTAssertEqual(self.roster(), roster)
        XCTAssertEqual(try XCTUnwrap(roster).moments.map(\.end), [11])
    }

    func testPausedRecordingReadsNoNamesAndTakesNoImage() async throws {
        let source = ScriptedSource([self.call(.on, .on, .on)])
        let capturer = ScriptedCapturer([1])
        let monitor = self.callMonitor(source, capturer: capturer)
        self.pause.setPaused(true, at: 9)
        await self.pollCall(monitor, at: 10)
        XCTAssertEqual(source.readCount, 0)
        XCTAssertEqual(capturer.count, 0)

        self.pause.setPaused(false, at: 11)
        await self.pollCall(monitor, at: 12)
        await self.pollCall(monitor, at: 13)
        monitor.stop()
        XCTAssertEqual(source.readCount, 2)
        XCTAssertEqual(capturer.count, 2)
        XCTAssertEqual(try XCTUnwrap(self.roster()).moments.map(\.start), [12])
    }

    func testReadWaitingForItsTurnDoesNotBeginAfterAPause() async {
        for resumes in [false, true] {
            let source = ScriptedSource([self.reading()])
            let monitor = self.monitor(source)
            self.queue.suspend()
            monitor.request(window: self.window, at: 10)
            self.pause.setPaused(true)
            if resumes { self.pause.setPaused(false) }
            self.queue.resume()
            await self.drain()
            XCTAssertEqual(source.readCount, 0)

            self.pause.setPaused(false)
            await self.poll(monitor, at: 12)
            XCTAssertEqual(source.readCount, 1, "The next read is not blocked")
        }
    }

    func testPauseDuringAReadDropsItsNamesAndTakesNoImage() async throws {
        for resumes in [false, true] {
            let pause = self.pause
            let rosters = MeetingZoomCallRosterStore()
            let guest = MeetingZoomParticipantReading(
                tiles: .read([MeetingZoomParticipantRow(participant: self.person("Имя Г", .on))]),
                panel: .absent
            )
            let source = ScriptedSource([self.call(.on, .on, .on), guest])
            let capturer = ScriptedCapturer([1])
            let log = LogCapture()
            let monitor = self.callMonitor(source, capturer: capturer, log: log, rosters: rosters)
            source.onRead {
                pause.setPaused(true)
                if resumes { pause.setPaused(false) }
            }
            await self.pollCall(monitor, at: 10)
            XCTAssertEqual(source.readCount, 1)
            XCTAssertEqual(capturer.count, 0)
            XCTAssertEqual(monitor.participants, [])
            XCTAssertEqual(log.lines, [])

            source.onRead {}
            pause.setPaused(false)
            await self.pollCall(monitor, at: 12)
            monitor.stop()
            XCTAssertEqual(try XCTUnwrap(rosters.roster(from: .distantPast, to: .distantFuture)).names, ["Имя Г"], "resumed=\(resumes)")
        }
    }

    func testImageTakenBeforeAPauseMarksNobody() async throws {
        for resumes in [false, true] {
            let rosters = MeetingZoomCallRosterStore()
            let capturer = ScriptedCapturer([1, 1, 2], holdsAfter: 2)
            let log = LogCapture()
            let monitor = self.callMonitor(ScriptedSource([self.call(.on, .on, .on)]), capturer: capturer, log: log, rosters: rosters)
            for time in 10...12 { await self.pollCall(monitor, at: Double(time)) }
            let lines = log.lines
            self.pause.setPaused(true, at: 12.1)
            if resumes { self.pause.setPaused(false, at: 12.2) }
            capturer.release()
            await self.drain()
            XCTAssertEqual(log.lines, lines)
            monitor.stop()
            self.pause.setPaused(false)
            let roster = try XCTUnwrap(rosters.roster(from: .distantPast, to: .distantFuture))
            XCTAssertEqual(roster.moments.map(\.end), [11], "resumed=\(resumes)")
        }
    }

    func testShortPauseBreaksTheSpeakersTurn() async throws {
        let monitor = self.callMonitor([self.call(.on, .on, .off)], capturer: ScriptedCapturer([1]))
        for time in 10...13 {
            if time == 12 {
                self.pause.setPaused(true, at: 11.2)
                self.pause.setPaused(false, at: 11.5)
            }
            await self.pollCall(monitor, at: Double(time))
        }
        monitor.stop()
        let roster = try XCTUnwrap(self.roster())
        XCTAssertEqual(roster.moments.map(\.start), [10, 12])
        XCTAssertEqual(roster.moments.map(\.end), [11, 13])
        XCTAssertEqual(roster.resumes, [11.5])
    }

    func testMutingAcrossAPauseIdentifiesNobody() async throws {
        let monitor = self.monitor(ScriptedSource([
            self.tiles(.on, .on),
            self.tiles(.on, .on),
            self.tiles(.off, .on),
            self.tiles(.off, .on),
        ]))
        for (time, own) in [(10.0, MeetingZoomParticipant.Microphone.on), (11, .on), (12, .off), (13, .off)] {
            if time == 12 {
                self.pause.setPaused(true)
                self.pause.setPaused(false)
            }
            await self.poll(monitor, own: own, at: time)
        }
        monitor.stop()
        let roster = try XCTUnwrap(self.roster())
        XCTAssertEqual(roster.names, ["Имя А", "Имя Б"])
        XCTAssertEqual(roster.ownNames, [])
    }

    func testRostersOfOneRecordingAreJoined() throws {
        let start = Date(timeIntervalSince1970: 1000)
        func moment(_ start: TimeInterval, _ name: String) -> MeetingZoomSpeakingMoment {
            MeetingZoomSpeakingMoment(start: start, end: start + 1, framed: name, openMicrophones: nil)
        }
        let first = MeetingZoomCallRoster(
            startedAt: start,
            endedAt: start.addingTimeInterval(5),
            names: ["Имя А", "Имя Б"],
            largestCount: 2,
            ownNames: ["Имя А"],
            sharedNames: ["Имя Б"],
            moments: [moment(10, "Имя Б")],
            resumes: [9]
        )
        let second = MeetingZoomCallRoster(
            startedAt: start.addingTimeInterval(10),
            endedAt: start.addingTimeInterval(15),
            names: ["Имя А", "Имя В"],
            largestCount: 3,
            ownNames: ["Имя Г"],
            sharedNames: ["Имя В"],
            moments: [moment(20, "Имя В")],
            resumes: [19]
        )
        self.rosters.add(second)
        self.rosters.add(first)
        let joined = try XCTUnwrap(self.roster())
        XCTAssertEqual(joined, MeetingZoomCallRoster(
            startedAt: start,
            endedAt: start.addingTimeInterval(15),
            names: ["Имя А", "Имя Б", "Имя В"],
            largestCount: 3,
            ownNames: ["Имя А", "Имя Г"],
            sharedNames: ["Имя Б", "Имя В"],
            moments: [moment(10, "Имя Б"), moment(20, "Имя В")],
            resumes: [9, 19]
        ))
        XCTAssertEqual(joined.timeline(ownNames: [])?.resumes, [9, 19])
        XCTAssertEqual(joined.timeline(ownNames: [])?.dates, DateInterval(start: start, duration: 15))
    }

    func testRecordingOfAZoomCallReadsItsParticipants() {
        let observer = MeetingCommunicationModuleHost.makeMicrophoneDriver(
            application: MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", processID: 42, displayName: "Zoom"),
            onStatus: { _ in },
            handler: { _ in }
        )
        XCTAssertTrue(observer is MeetingMicrophoneMuteMonitor)
        let status = Mirror(reflecting: observer).descendant("renderedStatus") as? MeetingZoomMuteStatusObserver
        XCTAssertNotNil(status)
        XCTAssertTrue(status.map { Mirror(reflecting: $0).descendant("participants") as Any? is MeetingZoomParticipantMonitor } ?? false)
    }

    func testTreeReportsTheFrameOfEachTile() {
        let frame = CGRect(x: 1, y: 2, width: 300, height: 200)
        let tile = Node("AXTabGroup", description: "Имя А, Звук компьютера включен", frame: frame)
        XCTAssertEqual(self.read(Node("AXWindow", children: [tile])).tiles.rows.map(\.frame), [frame])
    }

    func testStopErasesNamesAndRefusesFurtherReads() async {
        let source = ScriptedSource([self.reading()])
        let monitor = MeetingZoomParticipantMonitor(source: source, queue: self.queue, rosters: self.rosters, pause: self.pause, logger: { _ in })
        await self.poll(monitor, at: 10)
        XCTAssertEqual(monitor.participants.count, 2)

        monitor.stop()
        monitor.request(window: self.window, at: 20)
        await self.drain()
        XCTAssertTrue(monitor.participants.isEmpty)
        XCTAssertEqual(source.readCount, 1)
    }

    private func monitor(_ source: ScriptedSource) -> MeetingZoomParticipantMonitor {
        MeetingZoomParticipantMonitor(source: source, queue: self.queue, rosters: self.rosters, pause: self.pause, logger: { _ in })
    }

    private func callMonitor(
        _ readings: [MeetingZoomParticipantReading],
        capturer: ScriptedCapturer,
        log: LogCapture = LogCapture()
    ) -> MeetingZoomParticipantMonitor {
        self.callMonitor(ScriptedSource(readings), capturer: capturer, log: log)
    }

    private func callMonitor(
        _ source: ScriptedSource,
        capturer: ScriptedCapturer,
        log: LogCapture = LogCapture(),
        rosters: MeetingZoomCallRosterStore? = nil
    ) -> MeetingZoomParticipantMonitor {
        MeetingZoomParticipantMonitor(
            source: source,
            queue: self.queue,
            rosters: rosters ?? self.rosters,
            capturer: capturer,
            pause: self.pause,
            logger: { log.append($0) }
        )
    }

    private func pollCall(_ monitor: MeetingZoomParticipantMonitor, at uptime: TimeInterval) async {
        monitor.request(window: self.window, windowID: 7, windowFrame: SyntheticZoomWindow.frame, at: uptime)
        await self.drain()
        await self.drain()
    }

    private func call(_ microphones: MeetingZoomParticipant.Microphone...) -> MeetingZoomParticipantReading {
        let rows = zip(zip(["Имя А", "Имя Б", "Имя В"], microphones), SyntheticZoomWindow.tiles).map { person, frame in
            MeetingZoomParticipantRow(participant: self.person(person.0, person.1), frame: frame)
        }
        return MeetingZoomParticipantReading(tiles: .read(rows), panel: .absent)
    }

    private func roster() -> MeetingZoomCallRoster? {
        self.rosters.roster(from: .distantPast, to: .distantFuture)
    }

    private func tiles(
        _ first: MeetingZoomParticipant.Microphone,
        _ second: MeetingZoomParticipant.Microphone
    ) -> MeetingZoomParticipantReading {
        MeetingZoomParticipantReading(
            tiles: .read([
                MeetingZoomParticipantRow(participant: self.person("Имя А", first)),
                MeetingZoomParticipantRow(participant: self.person("Имя Б", second)),
            ]),
            panel: .absent
        )
    }

    private func poll(
        _ monitor: MeetingZoomParticipantMonitor,
        own: MeetingZoomParticipant.Microphone = .unknown,
        at uptime: TimeInterval
    ) async {
        monitor.request(window: self.window, ownMicrophone: own, at: uptime)
        await self.drain()
    }

    private func drain() async {
        let drained = self.expectation(description: "queue drained")
        self.queue.async { drained.fulfill() }
        await self.fulfillment(of: [drained], timeout: 5)
    }

    private func read(_ window: Node, visits: Int = 480) -> MeetingZoomParticipantReading {
        MeetingZoomParticipantTree(makeReader: { NodeReader(visits: visits) }).read(window: window)
    }

    private func panelRow(_ name: String) -> Node {
        Node("AXCell", children: [
            Node("AXStaticText", value: name),
            Node("AXButton", description: "Звук"),
            Node("AXImage", description: "Значок звука"),
        ])
    }

    private func zoomWindow() -> Node {
        Node("AXWindow", children: [
            Node("AXGroup", description: "Вид галереи (grid view)", children: [
                Node("AXTabGroup", description: "Имя А, Звук компьютера выключен, Video off"),
                Node("AXTabGroup", description: "Имя Б, Звук компьютера включен, Video off", children: [
                    Node("AXButton", description: "Имя Б"),
                ]),
            ]),
            Node("AXButton", description: "Завершить"),
            Node("AXScrollArea", children: [
                Node("AXOutline", description: "Список участников", children: [
                    self.panelRow("Имя А (Организатор, я)"),
                    self.panelRow("Имя Б"),
                ]),
            ]),
        ])
    }

    private func person(
        _ name: String,
        _ microphone: MeetingZoomParticipant.Microphone,
        local: Bool = false
    ) -> MeetingZoomParticipant {
        MeetingZoomParticipant(name: name, isLocalUser: local, microphone: microphone)
    }

    private func reading() -> MeetingZoomParticipantReading {
        MeetingZoomParticipantReading(
            tiles: .read([
                MeetingZoomParticipantRow(participant: self.person("Имя А", .on)),
                MeetingZoomParticipantRow(participant: self.person("Имя Б", .off)),
            ]),
            panel: .read([
                MeetingZoomParticipantRow(participant: self.person("Имя А", .unknown, local: true)),
                MeetingZoomParticipantRow(participant: self.person("Имя Б", .unknown)),
            ])
        )
    }
}

private nonisolated struct Node {
    let role: String
    let description: String?
    let value: String?
    let children: [Node]
    let frame: CGRect?

    init(_ role: String, description: String? = nil, value: String? = nil, children: [Node] = [], frame: CGRect? = nil) {
        self.role = role
        self.description = description
        self.value = value
        self.children = children
        self.frame = frame
    }
}

private nonisolated struct NodeReader: MeetingZoomParticipantTreeReading {
    private struct Exhausted: Error {}
    private var visits: Int

    init(visits: Int) { self.visits = visits }

    mutating func visit() throws {
        guard self.visits > 0 else { throw Exhausted() }
        self.visits -= 1
    }

    func text(_ element: Node, _ attribute: String) throws -> String? {
        if attribute == kAXRoleAttribute as String { return element.role }
        if attribute == kAXDescriptionAttribute as String { return element.description }
        if attribute == kAXValueAttribute as String { return element.value }
        return nil
    }

    func children(_ element: Node) throws -> [Node] { element.children }
    func visibleRows(_: Node) throws -> [Node] { [] }
    func frame(_ element: Node) throws -> CGRect? { element.frame }
}

private final nonisolated class ScriptedSource: MeetingZoomParticipantReadingSource, @unchecked Sendable {
    private let lock = NSLock()
    private let readings: [MeetingZoomParticipantReading]
    private let gate: DispatchSemaphore?
    private var reads = 0
    private var readHandler: (@Sendable () -> Void)?

    init(_ readings: [MeetingZoomParticipantReading], gate: DispatchSemaphore? = nil) {
        self.readings = readings
        self.gate = gate
    }

    var readCount: Int { self.lock.withLock { self.reads } }

    func onRead(_ handler: @escaping @Sendable () -> Void) {
        self.lock.withLock { self.readHandler = handler }
    }

    func read(window _: AXUIElement) -> MeetingZoomParticipantReading {
        let (reading, handler) = self.lock.withLock {
            let reading = self.readings[min(self.reads, self.readings.count - 1)]
            self.reads += 1
            return (reading, self.readHandler)
        }
        handler?()
        self.gate?.wait()
        return reading
    }
}

private final nonisolated class ScriptedCapturer: MeetingZoomWindowCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private let framed: [Int?]?
    private let holdsAfter: Int
    private var captures = 0
    private var held: [@Sendable () -> Void] = []

    init(_ framed: [Int?]?, holdsAfter: Int = .max) {
        self.framed = framed
        self.holdsAfter = holdsAfter
    }

    func release() {
        let held = self.lock.withLock { self.held }
        held.forEach { $0() }
    }

    var count: Int { self.lock.withLock { self.captures } }

    func capture(windowID _: UInt32, frame _: CGRect, completion: @escaping @Sendable (MeetingZoomWindowImage?) -> Void) {
        let index = self.lock.withLock { () -> Int in
            defer { self.captures += 1 }
            return self.captures
        }
        guard let framed = self.framed else { return completion(nil) }
        let image = SyntheticZoomWindow.image(framed: framed[min(index, framed.count - 1)])
        guard index >= self.holdsAfter else { return completion(image) }
        self.lock.withLock { self.held.append { completion(image) } }
    }
}

private final nonisolated class LogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    var lines: [String] { self.lock.withLock { self.values } }
    func append(_ value: String) { self.lock.withLock { self.values.append(value) } }
}
