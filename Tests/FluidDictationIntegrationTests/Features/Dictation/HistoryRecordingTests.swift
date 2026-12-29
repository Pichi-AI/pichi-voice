import AppKit
import Combine
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: a dictation that kept its sound plays under its text, and the player speaks the language of the interface.
/// The recordings here are silent, so a run makes no sound.
@MainActor
final class HistoryRecordingTests: XCTestCase {
    // Only the page and playback tests need the host's profile. XCTest can construct
    // the cases long before they run, while a different profile owns the stores.
    private lazy var store: TranscriptionHistoryStore = {
        let store = TranscriptionHistoryStore.shared
        let previousSelection = store.selectedEntryID
        self.addTeardownBlock { @MainActor [self] in
            for id in self.notes { store.deleteEntry(id: id) }
            store.selectedEntryID = previousSelection
        }
        return store
    }()
    private var notes: [UUID] = []

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
    }

    /// A note at the top of History, with silence as its recording.
    private func addNote(model: String? = nil, seconds: Int = 1) throws -> TranscriptionHistoryEntry {
        let note = try self.addNote(to: self.store, audioStore: .shared, model: model, seconds: seconds)
        self.notes.append(note.id)
        return note
    }

    private func addNote(to store: TranscriptionHistoryStore, audioStore: DictationAudioHistoryStore,
                         model: String? = nil, seconds: Int = 1) throws -> TranscriptionHistoryEntry {
        let id = UUID()
        let silence = DictationAudioSnapshot(samples: [Float](repeating: 0, count: seconds * 16_000), sampleRate: 16000, channels: 1)
        let audio = try audioStore.save(snapshot: silence, entryID: id, timestamp: Date(), model: model)
        defer { audioStore.completePendingSave(fileName: audio.fileName) }
        store.addEntry(id: id, rawText: "позвони завтра", processedText: "Позвони завтра.", appName: "Notes", windowTitle: "", processingModel: model, audio: audio)
        return try XCTUnwrap(store.entries.first { $0.id == id })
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
            let plays = await host.settle(timeout: 5) { self.says("Приостановить воспроизведение", in: host) }
            XCTAssertTrue(plays, "\(AccessibilityTree.texts(under: host.view).sorted())")
            XCTAssertTrue(self.says("Закрыть аудиоплеер", in: host))
            XCTAssertTrue(self.says("Позиция воспроизведения", in: host))

            let ended = await host.settle(timeout: 10) { self.says("Воспроизвести запись", in: host) }
            XCTAssertTrue(ended, "The button offers to play again when the recording is over")
            XCTAssertTrue(self.says("0:01", in: host), "The time stays at the end")
            await host.press("Воспроизвести запись")
            await host.settle(timeout: 5) { self.says("Приостановить воспроизведение", in: host) }
            await host.press("Приостановить воспроизведение")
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
        await host.press("Pause playback")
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
        await host.press("Pause playback")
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

    /// A word was clicked and editing paused its recording while the file was still being found.
    /// Opening another recording must forget both the word and the pause, even if the old file turns up.
    func testChangingRecordingDuringLookupStartsOnlyTheNewRecordingFromTheBeginning() async throws {
        let first = try self.addNote(seconds: 4), next = try self.addNote(seconds: 6)
        let file = try XCTUnwrap(DictationAudioHistoryStore.shared.audioFileURL(for: first))
        let playback = HistoryInlineAudioPlayback()
        addTeardownBlock { @MainActor in try await playback.prepareForPrivateProfileTransition() }
        let host = PichiMeetingUIHost(HistoryInlineAudioView(playback: playback, onClose: { playback.stop() }),
                                      size: NSSize(width: 600, height: 200))
        defer { host.close() }

        // Observe the moment sound starts, independently of how far the player advances before the next draw.
        var starts: [Double] = []
        let observation = playback.$isPlaying.sink { if $0 { starts.append(playback.elapsed) } }
        defer { observation.cancel() }
        let looking = self.expectation(description: "The first recording is being located")
        let release = DispatchSemaphore(value: 0)
        playback.start {
            looking.fulfill()
            guard release.wait(timeout: .now() + 30) == .success else {
                XCTFail("The recording was not replaced while the lookup was pending")
                return nil
            }
            return file
        }
        playback.play(from: 2, isApproximate: true)
        XCTAssertTrue(playback.setPaused(true))
        await self.fulfillment(of: [looking], timeout: 5)
        XCTAssertTrue(playback.isApproximate)
        XCTAssertFalse(playback.hasPlayer)

        playback.start(entry: next)
        release.signal()
        let ready = await host.settle(timeout: 5) { playback.wave?.isComplete == true && host.playerSays("Recording position") }
        XCTAssertTrue(ready, host.dump())
        XCTAssertEqual(starts, [0])
        XCTAssertEqual(playback.duration, 6, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(playback.wave).duration, playback.duration)
        XCTAssertFalse(host.playerSays("Approximate place"))
        XCTAssertNil(playback.errorMessage)
    }

    /// Even when the same note is accessible again, only a new history page may play it.
    func testOnlyFreshHistoryCanReplayTheNoteAfterProfileTransitionCleanup() async throws {
        let entry = try self.addNote(seconds: 4)
        self.store.selectedEntryID = entry.id
        func player(for page: HistoryPrivateProjection) -> PichiMeetingUIHost {
            let view = HistoryInlineAudioView(playback: page.playback) { page.audioEntryID = nil }
            return PichiMeetingUIHost(view, size: NSSize(width: 600, height: 200))
        }

        let old = HistoryPrivateProjection()
        old.openAudio(entry)
        let host = player(for: old)
        defer { host.close() }
        old.playback.play(from: 2, isApproximate: true)
        XCTAssertTrue(old.playback.setPaused(true))
        let ready = await host.settle(timeout: 5) { old.playback.wave?.isComplete == true && host.playerSays("Approximate place") }
        XCTAssertTrue(ready, host.dump())
        XCTAssertTrue(old.playback.setPaused(false))
        XCTAssertTrue(old.playback.isPlaying)

        // Retire just these two participants, leaving the test host's profile and other windows alone.
        try await old.prepareForPrivateProfileTransition()
        XCTAssertNil(self.store.selectedEntryID)
        XCTAssertNil(old.audioEntryID)
        XCTAssertFalse(old.playback.hasPlayer)
        XCTAssertFalse(old.playback.isPlaying)
        XCTAssertNil(old.playback.wave)
        XCTAssertEqual(old.playback.elapsed, 0)
        XCTAssertFalse(old.playback.isApproximate)
        try await old.playback.prepareForPrivateProfileTransition()

        let fresh = HistoryPrivateProjection()
        addTeardownBlock { @MainActor in try await fresh.playback.prepareForPrivateProfileTransition() }
        fresh.openAudio(entry)
        XCTAssertTrue(fresh.playback.setPaused(true))
        old.openAudio(entry)
        XCTAssertNil(old.audioEntryID)
        old.playback.start(entry: entry)
        XCTAssertFalse(old.playback.setPaused(true), "A stale control cannot start another load")
        let newHost = player(for: fresh)
        defer { newHost.close() }
        let reopened = await newHost.settle(timeout: 5) { fresh.playback.wave?.isComplete == true && newHost.playerSays("Play recording") }
        XCTAssertTrue(reopened, newHost.dump())
        XCTAssertEqual(fresh.audioEntryID, entry.id)
        XCTAssertEqual(newHost.playerSecond, 0)
        XCTAssertFalse(newHost.playerSays("Approximate place"))
        XCTAssertTrue(fresh.playback.setPaused(false))
        XCTAssertTrue(fresh.playback.isPlaying)
        XCTAssertFalse(old.playback.hasPlayer)
    }

    /// Even an accidental confirmation must only be able to clear this test's SQLite file and WAVs.
    private func makeIsolatedHistory() async throws -> (TranscriptionHistoryStore, DictationAudioHistoryStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HistoryRecordingTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        self.addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let writer = TranscriptionHistoryWriter(defaults: InMemoryTranscriptHistoryDefaults(), url: root.appendingPathComponent("history.sqlite3"))
        let audio = DictationAudioHistoryStore(rootDirectory: root)
        let store = TranscriptionHistoryStore(writer: writer, audioStore: audio, audioBudgetBytes: { 1_000_000 }, weekendsDontBreakStreak: { false })
        self.addTeardownBlock { @MainActor in
            await store.finishPendingWrites()
            await store.waitForTodaySummary()
            XCTAssertNil(store.persistenceError)
        }
        try await store.waitUntilLoaded()
        XCTAssertTrue(store.entries.isEmpty)
        return (store, audio)
    }

    /// Host the actual History footer action without binding the whole page to the shared history.
    private func openClearAll(in store: TranscriptionHistoryStore) async throws -> (PichiMeetingUIHost, NSButton) {
        let host = PichiMeetingUIHost(HistoryClearButton(label: Text("Clear All"), history: store), size: NSSize(width: 700, height: 240))
        let watchdog = PichiModalWatchdog()
        self.addTeardownBlock { @MainActor in
            host.close()
            watchdog.stop()
        }
        await host.press(AppLocalization.text("Clear All"))
        var cancel: NSButton?
        await host.settle(timeout: 5) {
            guard let sheet = host.window.attachedSheet, PichiMeetingUIHost.actionButton(in: sheet) != nil else { return false }
            cancel = PichiMeetingUIHost.alertButtons(in: sheet).first { $0.keyEquivalent == "\u{1b}" && $0.isEnabled }
            return cancel != nil
        }
        return (host, try XCTUnwrap(cancel, "Expected the Clear All confirmation on the History window"))
    }

    func testCancellingClearAllHistoryKeepsPinnedDictationAndItsRecording() async throws {
        let (store, audio) = try await self.makeIsolatedHistory()
        let note = try self.addNote(to: store, audioStore: audio)
        store.toggleStar(id: note.id)
        store.selectedEntryID = note.id
        let (host, cancel) = try await self.openClearAll(in: store)
        cancel.performClick(nil)
        await host.settle(timeout: 5) { host.window.attachedSheet == nil }
        XCTAssertNil(host.window.attachedSheet)
        XCTAssertTrue(store.entries.contains { $0.id == note.id && $0.isStarred && $0.audio == note.audio })
        XCTAssertTrue(audio.audioFileExists(for: note))
    }

    func testNewRecordingDismissesClearAllWithoutTouchingEitherAudioFile() async throws {
        let (store, audio) = try await self.makeIsolatedHistory()
        let first = try self.addNote(to: store, audioStore: audio)
        let (host, _) = try await self.openClearAll(in: store)

        let second = try self.addNote(to: store, audioStore: audio)
        await host.settle(timeout: 5) { host.window.attachedSheet == nil }
        XCTAssertNil(host.window.attachedSheet)
        for row in [first, second] {
            XCTAssertTrue(store.entries.contains(row))
            XCTAssertTrue(audio.audioFileExists(for: row))
        }
    }

    func testAudioDeletionRequiresConfirmationForTheOriginalRowEvenBeforeTheScanCompletes() async throws {
        let first = try self.addNote()
        let second = try self.addNote()
        let page = HistoryPrivateProjection()
        let audio = DictationAudioHistoryStore.shared
        XCTAssertTrue(page.availableAudioFiles.isEmpty)
        page.requestDeletion(of: first.id)
        let cancelled = try XCTUnwrap(page.pendingDeletion)
        XCTAssertTrue(audio.audioFileExists(for: first))
        page.cancelDeletion()
        XCTAssertNil(page.pendingDeletion)

        page.requestDeletion(of: first.id)
        let confirmed = try XCTUnwrap(page.pendingDeletion)
        self.store.selectedEntryID = second.id
        page.confirmDeletion(cancelled)
        XCTAssertTrue(self.store.entries.contains { $0.id == first.id })
        XCTAssertTrue(audio.audioFileExists(for: first))
        XCTAssertEqual(page.pendingDeletion?.entryID, first.id)

        page.audioEntryID = first.id
        page.confirmDeletion(confirmed)
        XCTAssertNil(page.audioEntryID)
        XCTAssertNil(page.pendingDeletion)
        XCTAssertFalse(self.store.entries.contains { $0.id == first.id })
        XCTAssertFalse(audio.audioFileExists(for: first))
        XCTAssertTrue(audio.audioFileExists(for: second))
        XCTAssertEqual(self.store.selectedEntryID, second.id)
        await self.store.finishPendingWrites()
    }

    func testHistoryConcealmentInvalidatesAnOpenAudioDeletion() async throws {
        let note = try self.addNote()
        let page = HistoryPrivateProjection()
        page.requestDeletion(of: note.id)
        let request = try XCTUnwrap(page.pendingDeletion)
        try await page.prepareForPrivateProfileTransition()
        XCTAssertNil(page.pendingDeletion)
        page.confirmDeletion(request)
        XCTAssertTrue(self.store.entries.contains { $0.id == note.id })
        XCTAssertTrue(DictationAudioHistoryStore.shared.audioFileExists(for: note))
    }

    func testTextWithoutAudioNeedsConfirmationOnlyWhileTheRowCanStillReceiveAudio() async throws {
        let page = HistoryPrivateProjection()
        let note = UUID()
        self.notes.append(note)
        let write = try self.store.admitRecordingWrite(entryID: note)
        self.store.addEntry(id: note, rawText: "text", processedText: "text", appName: "Test", windowTitle: "", admission: write)
        page.requestDeletion(of: note)
        let target = page.pendingDeletion?.entryID
        page.cancelDeletion()
        try await write.finish()
        XCTAssertEqual(target, note)
        XCTAssertTrue(self.store.entries.contains { $0.id == note })
        page.requestDeletion(of: note)
        XCTAssertNil(page.pendingDeletion)
        XCTAssertFalse(self.store.entries.contains { $0.id == note })
        await self.store.finishPendingWrites()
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
