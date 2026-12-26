@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: a dictation that kept its sound plays under its text, and the player speaks the language of the interface.
/// The recordings here are silent, so a run makes no sound.
@MainActor
final class HistoryRecordingTests: XCTestCase {
    private let store = TranscriptionHistoryStore.shared
    private var notes: [UUID] = []
    private var previousSelection: UUID?

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        self.previousSelection = self.store.selectedEntryID
    }

    override func tearDown() async throws {
        for id in self.notes { self.store.deleteEntry(id: id) }
        self.store.selectedEntryID = self.previousSelection
    }

    /// A note at the top of History, with a second of silence as its recording.
    private func addNote(model: String? = nil) throws -> TranscriptionHistoryEntry {
        let id = UUID()
        let silence = DictationAudioSnapshot(samples: [Float](repeating: 0, count: 16000), sampleRate: 16000, channels: 1)
        let audio = try DictationAudioHistoryStore.shared.save(snapshot: silence, entryID: id, timestamp: Date(), model: model)
        self.notes.append(id)
        self.store.addEntry(id: id, rawText: "позвони завтра", processedText: "Позвони завтра.", appName: "Notes", windowTitle: "",
                            processingModel: model, audio: audio)
        DictationAudioHistoryStore.shared.completePendingSave(fileName: audio.fileName)
        return try XCTUnwrap(self.store.entries.first { $0.id == id })
    }

    private func says(_ words: String, in host: PichiMeetingUIHost) -> Bool {
        AccessibilityTree.texts(under: host.view).contains(words)
    }

    func testARecordingPlaysUnderItsTextAndStopsAtItsEnd() async throws {
        let entry = try self.addNote(model: "synthetic-cleanup")
        self.store.selectedEntryID = entry.id
        try await PichiInterfaceLanguageOverride.run(.russian) {
            let host = PichiMeetingUIHost(TranscriptionHistoryView().environment(\.locale, Locale(identifier: "ru")), size: NSSize(width: 1000, height: 900))
            defer { host.close() }
            await host.settle(timeout: 5) { self.says("Сохранённое аудио", in: host) || AccessibilityTree.texts(under: host.view).contains { $0.contains("Сохранённое аудио") } }
            await host.press("Аудио")
            let plays = await host.settle(timeout: 5) { self.says("Приостановить запись", in: host) }
            XCTAssertTrue(plays, "\(AccessibilityTree.texts(under: host.view).sorted())")
            XCTAssertTrue(self.says("Закрыть аудиоплеер", in: host))
            XCTAssertTrue(self.says("Позиция воспроизведения", in: host))

            let ended = await host.settle(timeout: 10) { self.says("Воспроизвести запись", in: host) }
            XCTAssertTrue(ended, "The button offers to play again when the recording is over")
            XCTAssertTrue(self.says("0:01", in: host), "The time stays at the end")
            await host.press("Воспроизвести запись")
            await host.settle(timeout: 5) { self.says("Приостановить запись", in: host) }
            await host.press("Приостановить запись")
            let paused = await host.settle(timeout: 5) { self.says("Воспроизвести запись", in: host) }
            XCTAssertTrue(paused)

            await host.press("Закрыть аудиоплеер")
            let closed = await host.settle(timeout: 5) { !self.says("Позиция воспроизведения", in: host) }
            XCTAssertTrue(closed)
        }
    }

    /// The position is a slider to a person who listens to the page too.
    func testThePositionMovesWithinTheRecording() async throws {
        let entry = try self.addNote()
        let playback = HistoryInlineAudioPlayback()
        playback.start(entry: entry)
        let host = PichiMeetingUIHost(HistoryInlineAudioView(playback: playback, onClose: {}), size: NSSize(width: 600, height: 200))
        defer { host.close(); playback.stop() }
        await host.press("Pause recording")
        await host.settle(timeout: 5) { self.says("Play recording", in: host) }
        let slider = try XCTUnwrap(AccessibilityTree.elements(labelled: "Recording position", under: host.view).first)
        for _ in 0..<12 { AccessibilityTree.change(slider, by: 1) }
        await host.settle(timeout: 3) { self.says("0:01", in: host) }
        for _ in 0..<12 { AccessibilityTree.change(slider, by: -1) }
        let isAtStart = await host.settle(timeout: 3) { self.says("0:00", in: host) }
        XCTAssertTrue(isAtStart, "\(AccessibilityTree.texts(under: host.view).sorted())")
        XCTAssertTrue(self.says("Play recording", in: host), "Moving the position does not start the sound")
    }

    /// The sound is a wave, and a click or a drag on it goes to that moment.
    func testTheWaveIsReadAndItsLineIsMovedByThePointer() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let entry = try self.addNote()
        let playback = HistoryInlineAudioPlayback()
        playback.start(entry: entry)
        let host = PichiMeetingUIHost(HistoryInlineAudioView(playback: playback, onClose: {}), size: NSSize(width: 600, height: 200))
        defer { host.close(); playback.stop() }
        await host.press("Pause recording")
        await host.settle(timeout: 5) { playback.wave?.isComplete == true && !playback.isPlaying }
        XCTAssertEqual(try XCTUnwrap(playback.wave).duration, playback.duration)
        XCTAssertTrue(try XCTUnwrap(playback.wave).powers.contains { $0 != nil })

        let slider = try XCTUnwrap(AccessibilityTree.elements(labelled: "Recording position", under: host.view).first, host.dump())
        let place = host.view.convert(host.window.convertFromScreen(AccessibilityTree.frame(of: slider)), from: nil)
        func point(_ part: CGFloat) -> NSPoint {
            host.view.convert(NSPoint(x: place.minX + place.width * part, y: place.midY), to: nil)
        }
        host.click(point(0.75), throughApplication: true)
        await host.settle(timeout: 3) { playback.elapsed > playback.duration * 0.6 }
        XCTAssertEqual(playback.elapsed / playback.duration, 0.75, accuracy: 0.05)
        host.drag(from: point(0.75), to: point(0.25))
        await host.settle(timeout: 3) { playback.elapsed < playback.duration * 0.4 }
        XCTAssertEqual(playback.elapsed / playback.duration, 0.25, accuracy: 0.05)
        XCTAssertFalse(playback.isPlaying, "Moving the line does not start the sound")
        playback.stop()
        XCTAssertNil(playback.wave)
    }

    /// A user switches entries before the previous file lookup returns, then leaves their profile.
    /// Only the replacement recording may reach the player. A retired page cannot start it again.
    func testSwitchingNotesDuringLookupThenLeavingTheProfile() async throws {
        let entry = try self.addNote()
        let playback = HistoryInlineAudioPlayback()
        let host = PichiMeetingUIHost(HistoryInlineAudioView(playback: playback, onClose: {}), size: NSSize(width: 600, height: 200))
        let started = self.expectation(description: "First file lookup began")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); host.close(); playback.stop() }
        playback.start {
            started.fulfill()
            _ = release.wait(timeout: .now() + 10)
            return nil
        }
        await self.fulfillment(of: [started], timeout: 5)
        playback.start(entry: entry)
        release.signal()
        let loaded = await host.settle(timeout: 10) { playback.hasPlayer && playback.wave?.isComplete == true }
        XCTAssertTrue(loaded)
        XCTAssertNil(playback.errorMessage, "The missing file belongs to the previous entry")
        XCTAssertEqual(playback.duration, 1, accuracy: 0.05)
        try await playback.prepareForPrivateProfileTransition()
        playback.start(entry: entry)
        XCTAssertFalse(playback.hasPlayer)
        XCTAssertNil(playback.wave)
        XCTAssertFalse(playback.isPlaying)
        XCTAssertEqual(playback.duration, 0)
        let current = HistoryInlineAudioPlayback()
        defer { current.stop() }
        current.start(entry: entry)
        let ready = await host.settle(timeout: 10) { current.hasPlayer }
        XCTAssertTrue(ready)
        XCTAssertFalse(playback.hasPlayer, "Only the fresh page can load the sound")
    }

    func testAMissingRecordingSaysSo() async throws {
        let entry = try self.addNote()
        XCTAssertGreaterThan(DictationAudioHistoryStore.shared.deleteAudio(fileName: try XCTUnwrap(entry.audio).fileName), 0)
        await PichiInterfaceLanguageOverride.run(.russian) {
            let playback = HistoryInlineAudioPlayback()
            playback.start(entry: entry)
            let host = PichiMeetingUIHost(HistoryInlineAudioView(playback: playback, onClose: {}), size: NSSize(width: 600, height: 200))
            defer { host.close(); playback.stop() }
            let isTold = await host.settle(timeout: 20) { self.says("Не удалось воспроизвести запись. Возможно, она была удалена.", in: host) }
            XCTAssertTrue(isTold, "\(AccessibilityTree.texts(under: host.view).sorted())")
        }
    }
}
