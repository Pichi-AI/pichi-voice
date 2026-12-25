import Foundation

/// `POST /v1/file-transcriptions`: transcribes a whole audio or video file the way the Files page does,
/// keeps the result in the file history and says who asked, so the history shows which files an agent,
/// a script or another program had transcribed.
///
/// `/v1/transcribe` stays what it was: it returns text for one piece of audio and keeps nothing,
/// which is what a script needs when it cuts a long recording into chunks itself.
@MainActor
final class FileTranscriptionAPIController: LocalAPIRouteHandler {
    struct JSONRequest: Decodable {
        let path: String?
        let audioBase64: String?
        let filename: String?
        /// `agent`, `cli` or `api`. Anything else counts as `api`.
        let client: String?
    }

    struct Reply: Encodable, Equatable {
        let id: UUID
        let fileName: String
        let text: String
        let durationSeconds: Double
        let provider: String
        let origin: String
        /// False when the history is off, so the text exists only in this answer and until the app quits.
        let savedToHistory: Bool
    }

    struct Failure: LocalizedError {
        let message: String
        let status: Int
        var errorDescription: String? { self.message }
    }

    typealias Transcriber = @MainActor (URL, FileTranscriptionOrigin, Bool) async throws -> TranscriptionResult
    typealias HistoryCheck = @MainActor (UUID) -> Bool

    private let transcriber: Transcriber
    private let isSaved: HistoryCheck
    private let providerName: @MainActor () -> String

    init(
        transcriber: @escaping Transcriber = { url, origin, remembersSource in
            try await AppServices.shared.fileTranscriptionService.transcribeFile(url, origin: origin, remembersSource: remembersSource)
        },
        isSaved: @escaping HistoryCheck = { id in
            FileTranscriptionHistoryStore.shared.entries.first { $0.id == id }.map { !$0.isSessionOnly } ?? false
        },
        providerName: @escaping @MainActor () -> String = { SettingsStore.shared.selectedSpeechModel.displayName }
    ) {
        self.transcriber = transcriber
        self.isSaved = isSaved
        self.providerName = providerName
    }

    func handle(_ request: LocalAPI.Request) async -> LocalAPI.Response {
        guard request.method == "POST" else { return LocalAPI.error("Method not allowed.", status: 405) }
        guard request.path == "/v1/file-transcriptions" else { return LocalAPI.error("Route not found.", status: 404) }
        do {
            return LocalAPI.json(try await self.transcribe(request))
        } catch let failure as Failure {
            return LocalAPI.error(failure.message, status: failure.status)
        } catch let error as FileTranscriptionService.TranscriptionError {
            return LocalAPI.error(error.localizedDescription, status: Self.status(of: error))
        } catch is CancellationError {
            return LocalAPI.error("The transcription was cancelled.", status: 409)
        } catch {
            return LocalAPI.error(error.localizedDescription, status: 400)
        }
    }

    private static func status(of error: FileTranscriptionService.TranscriptionError) -> Int {
        switch error {
        case .activityInProgress: 409
        case .fileNotSupported: 415
        case .modelLoadFailed, .audioConversionFailed, .transcriptionFailed: 400
        }
    }

    private func transcribe(_ request: LocalAPI.Request) async throws -> Reply {
        let isJSON = request.headers["content-type"]?.lowercased().contains("application/json") == true
        let payload: JSONRequest?
        if isJSON {
            do { payload = try LocalAPI.decoder.decode(JSONRequest.self, from: request.body) }
            catch { throw Failure(message: "Invalid JSON payload.", status: 400) }
        } else {
            payload = nil
        }
        let origin = Self.origin(named: payload?.client ?? request.headers["x-pichi-client"])

        if let path = payload?.path, !path.isEmpty {
            let url = try Self.existingFile(atPath: path)
            return try await self.reply(for: url, origin: origin, remembersSource: true)
        }

        let data: Data
        let name: String
        if let payload {
            guard let base64 = payload.audioBase64, let decoded = Data(base64Encoded: base64) else {
                throw Failure(message: "Missing path or audioBase64.", status: 400)
            }
            data = decoded
            name = payload.filename ?? "audio.wav"
        } else {
            guard !request.body.isEmpty else { throw Failure(message: "Missing audio body.", status: 400) }
            data = request.body
            name = request.headers["x-filename"] ?? "audio.wav"
        }
        let file: URL
        do { file = try await Self.stage(data, named: name) } catch {
            throw Failure(message: "The uploaded audio could not be stored for transcription.", status: 500)
        }
        // The file is removed right after, so the history must not point back at it.
        do {
            let reply = try await self.reply(for: file, origin: origin, remembersSource: false)
            await Self.discard(file)
            return reply
        } catch {
            await Self.discard(file)
            throw error
        }
    }

    /// Writes an upload to its own temporary folder. A large body is written off the main actor.
    private nonisolated static func stage(_ data: Data, named name: String) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fluidvoice-api-\(UUID().uuidString)", isDirectory: true)
            let file = folder.appendingPathComponent(Self.safeName(name), isDirectory: false)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
            return file
        }.value
    }

    private nonisolated static func discard(_ file: URL) async {
        await Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }.value
    }

    private func reply(for file: URL, origin: FileTranscriptionOrigin, remembersSource: Bool) async throws -> Reply {
        let result = try await self.transcriber(file, origin, remembersSource)
        return Reply(
            id: result.id,
            fileName: result.fileName,
            text: result.text,
            durationSeconds: result.duration,
            provider: self.providerName(),
            origin: origin.rawValue,
            savedToHistory: self.isSaved(result.id)
        )
    }

    // MARK: - Input

    static func origin(named name: String?) -> FileTranscriptionOrigin {
        name.flatMap { FileTranscriptionOrigin(rawValue: $0.trimmingCharacters(in: .whitespaces).lowercased()) } ?? .api
    }

    /// An absolute path to an existing file. A folder, a missing file or a relative path is refused with a reason.
    static func existingFile(atPath path: String) throws -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            throw Failure(message: "The path must be absolute, such as /Users/name/Movies/call.mp4.", status: 400)
        }
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw Failure(message: "There is no file at that path.", status: 404)
        }
        guard !isDirectory.boolValue else { throw Failure(message: "That path is a folder, not a file.", status: 400) }
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw Failure(message: "The file cannot be read. Pichi Voice may not be allowed to open that folder.", status: 403)
        }
        return url
    }

    /// The name of an uploaded file, kept for the history but never able to leave the temporary folder.
    nonisolated static func safeName(_ name: String) -> String {
        let last = (name as NSString).lastPathComponent
        let cleaned = String(last.unicodeScalars.filter { $0.value >= 32 && $0 != "/" && $0 != ":" }.map(Character.init))
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { return "audio.wav" }
        let limit = 120
        guard cleaned.count > limit else { return cleaned }
        // A long name is shortened in the stem: the extension decides which formats are accepted.
        let ext = (cleaned as NSString).pathExtension
        guard !ext.isEmpty, ext.count < 16 else { return String(cleaned.prefix(limit)) }
        let stem = (cleaned as NSString).deletingPathExtension
        return String(stem.prefix(limit - ext.count - 1)) + "." + ext
    }
}
