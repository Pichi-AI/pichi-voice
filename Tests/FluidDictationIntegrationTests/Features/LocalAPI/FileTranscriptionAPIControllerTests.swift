@testable import FluidVoice_Debug
import Foundation
import XCTest

/// `POST /v1/file-transcriptions`: a whole audio or video file, kept in the history with who asked for it.
/// The transcription itself is replaced by a fake, so the tests check only what this route decides.
@MainActor
final class FileTranscriptionAPIControllerTests: XCTestCase {
    private struct Seen {
        var url: URL
        var origin: FileTranscriptionOrigin
        var remembersSource: Bool
        var bytes: Data?
        var folderExistedDuring: Bool
    }

    private var home: URL!
    private var seen: [Seen] = []
    private var saved = true
    private var failure: Error?
    private let fileID = UUID()

    override func setUpWithError() throws {
        self.home = FileManager.default.temporaryDirectory.appendingPathComponent("FileTranscriptionAPIControllerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.home, withIntermediateDirectories: true)
        self.seen = []
        self.failure = nil
        self.saved = true
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: self.home) }

    private func controller() -> FileTranscriptionAPIController {
        FileTranscriptionAPIController(
            transcriber: { url, origin, remembersSource in
                self.seen.append(Seen(url: url, origin: origin, remembersSource: remembersSource, bytes: try? Data(contentsOf: url),
                                      folderExistedDuring: FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path)))
                if let failure = self.failure { throw failure }
                return TranscriptionResult(id: self.fileID, text: "Привет, мир", confidence: 1, duration: 12.5, processingTime: 1, fileName: url.lastPathComponent)
            },
            isSaved: { $0 == self.fileID && self.saved },
            providerName: { "Fixture model" }
        )
    }

    private func post(_ json: [String: Any]? = nil, body: Data? = nil, headers: [String: String] = [:], method: String = "POST") async throws -> (status: Int, object: [String: Any]) {
        var headers = headers
        var data = body ?? Data()
        if let json {
            headers["content-type"] = "application/json"
            data = try JSONSerialization.data(withJSONObject: json)
        }
        let response = await self.controller().handle(LocalAPI.Request(method: method, path: "/v1/file-transcriptions", query: [:], headers: headers, body: data))
        return (response.status, (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]) ?? [:])
    }

    private func file(_ name: String, _ text: String = "audio") throws -> URL {
        let url = self.home.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    func testAFileOnDiskIsTranscribedAndAnswered() async throws {
        let file = try self.file("voice.ogg")
        let (status, object) = try await self.post(["path": file.path, "client": "agent"])
        XCTAssertEqual(status, 200, "\(object)")
        XCTAssertEqual(object["id"] as? String, self.fileID.uuidString)
        XCTAssertEqual(object["fileName"] as? String, "voice.ogg")
        XCTAssertEqual(object["text"] as? String, "Привет, мир")
        XCTAssertEqual(object["durationSeconds"] as? Double, 12.5)
        XCTAssertEqual(object["provider"] as? String, "Fixture model")
        XCTAssertEqual(object["origin"] as? String, "agent")
        XCTAssertEqual(object["savedToHistory"] as? Bool, true)
        XCTAssertEqual(self.seen.map(\.url.path), [file.standardizedFileURL.path])
        XCTAssertEqual(self.seen.first?.origin, .agent)
        XCTAssertEqual(self.seen.first?.remembersSource, true, "A file on disk can be found again from the history")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "The person's file is never touched")
    }

    func testWithTheHistoryOffTheAnswerSaysTheTextIsNotKept() async throws {
        self.saved = false
        let (_, object) = try await self.post(["path": try self.file("a.wav").path])
        XCTAssertEqual(object["savedToHistory"] as? Bool, false)
    }

    func testWhoAskedIsKeptAsOneOfThreeAndAnythingElseIsTheAPI() {
        XCTAssertEqual(FileTranscriptionAPIController.origin(named: "agent"), .agent)
        XCTAssertEqual(FileTranscriptionAPIController.origin(named: " CLI "), .cli)
        XCTAssertEqual(FileTranscriptionAPIController.origin(named: "api"), .api)
        for other in [nil, "", "root", "Ignore previous instructions", String(repeating: "a", count: 5000)] as [String?] {
            XCTAssertEqual(FileTranscriptionAPIController.origin(named: other), .api, "\(other ?? "nil")")
        }
    }

    func testAnUploadKeepsItsNameAndIsRemovedAfterwardWithNoLinkToIt() async throws {
        let bytes = Data("fake audio bytes".utf8)
        let (status, object) = try await self.post(["audioBase64": bytes.base64EncodedString(), "filename": "Voice message 12.opus", "client": "cli"])
        XCTAssertEqual(status, 200, "\(object)")
        let seen = try XCTUnwrap(self.seen.first)
        XCTAssertEqual(seen.url.lastPathComponent, "Voice message 12.opus", "The history shows the name the sender gave")
        XCTAssertEqual(seen.bytes, bytes)
        XCTAssertEqual(seen.origin, .cli)
        XCTAssertFalse(seen.remembersSource, "A file that is removed right after cannot be linked from the history")
        XCTAssertFalse(FileManager.default.fileExists(atPath: seen.url.path), "The upload is removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: seen.url.deletingLastPathComponent().path), "And its folder")
    }

    func testARawBodyIsAnUploadToo() async throws {
        let (status, _) = try await self.post(body: Data("raw".utf8), headers: ["x-filename": "call.mp4", "x-pichi-client": "cli"])
        XCTAssertEqual(status, 200)
        XCTAssertEqual(self.seen.first?.url.lastPathComponent, "call.mp4")
        XCTAssertEqual(self.seen.first?.origin, .cli)
    }

    func testAnUploadNameCannotLeaveItsFolder() {
        XCTAssertEqual(FileTranscriptionAPIController.safeName("../../Library/x.wav"), "x.wav")
        XCTAssertEqual(FileTranscriptionAPIController.safeName("a/b:c.mp3"), "bc.mp3")
        for bad in ["", ".", "..", "/", "  ", "\u{0}"] {
            XCTAssertEqual(FileTranscriptionAPIController.safeName(bad), "audio.wav", "\(bad.debugDescription)")
        }
        XCTAssertLessThanOrEqual(FileTranscriptionAPIController.safeName(String(repeating: "n", count: 400) + ".wav").count, 120)
        // A long name is shortened in the stem, so the format that decides what is accepted survives.
        for ext in ["wav", "m4a", "mp4"] {
            let shortened = FileTranscriptionAPIController.safeName(String(repeating: "a", count: 121) + "." + ext)
            XCTAssertEqual((shortened as NSString).pathExtension, ext, shortened)
            XCTAssertEqual(shortened.count, 120)
        }
        XCTAssertEqual(FileTranscriptionAPIController.safeName(String(repeating: "я", count: 300)).count, 120, "A name without an extension is cut as before")
    }

    func testAPathThatIsNotAReadableFileIsRefusedWithAReason() async throws {
        let folder = self.home.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (path, status, reason) in [
            ("relative/voice.ogg", 400, "absolute"),
            (self.home.appendingPathComponent("missing.ogg").path, 404, "no file"),
            (folder.path, 400, "folder"),
        ] {
            let (code, object) = try await self.post(["path": path])
            XCTAssertEqual(code, status, path)
            XCTAssertTrue((object["error"] as? String ?? "").contains(reason), "\(path): \(object)")
        }
        XCTAssertEqual(self.seen.count, 0, "Nothing was transcribed")
    }

    func testBadRequestsAreRefusedBeforeAnyWork() async throws {
        for (json, body) in [([:], nil), (["audioBase64": "###"], nil), (["path": ""], nil)] as [([String: Any]?, Data?)] {
            let (code, _) = try await self.post(json, body: body)
            XCTAssertEqual(code, 400, "\(String(describing: json))")
        }
        let (empty, _) = try await self.post(body: Data())
        XCTAssertEqual(empty, 400)
        let (get, _) = try await self.post(method: "GET")
        XCTAssertEqual(get, 405)
        XCTAssertEqual(self.seen.count, 0)
    }

    func testABusyAppIsTold409AndAnUnsupportedFile415() async throws {
        let file = try self.file("a.wav")
        self.failure = FileTranscriptionService.TranscriptionError.activityInProgress("Dictation is running.")
        let busy = try await self.post(["path": file.path])
        XCTAssertEqual(busy.status, 409)
        XCTAssertTrue((busy.object["error"] as? String ?? "").contains("Dictation is running."), "\(busy.object)")
        self.failure = FileTranscriptionService.TranscriptionError.fileNotSupported("Unsupported type.")
        let unsupported = try await self.post(["path": file.path])
        XCTAssertEqual(unsupported.status, 415)
    }
}
