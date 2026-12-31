import Foundation

/// One private recording and separate grants to named workspace members. Nothing here admits
/// history into the automatic text outbox or asks for analysis.
nonisolated enum RecordingShare {
    enum Failure: Error { case access, changed, invalid, tooLarge, quota, unavailable, alreadySaved, privacy, needsModel }
    enum Media: String, Codable { case audio, video }

    struct Recipient: Decodable, Identifiable, Equatable {
        let id: Int
        let fullName: String?
        let email: String
        var label: String {
            guard let name = fullName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                return email.isEmpty ? "#\(id)" : email
            }
            if email.isEmpty { return "\(name) (#\(id))" }
            return "\(name) (\(email))"
        }
    }

    struct Scope {
        let origin: URL
        let owner: Int
        let workspace: Int
        let sessionID: UUID

        func recipients(_ data: Data) throws -> [Recipient] {
            let members = try JSONDecoder().decode([Recipient].self, from: data).filter { $0.id != owner }
            guard Set(members.map(\.id)).count == members.count, members.allSatisfy({
                $0.id > 0 && $0.label.utf8.count <= 1024 &&
                    $0.label.rangeOfCharacter(from: .controlCharacters) == nil
            }) else { throw Failure.invalid }
            return members
        }

        func validate(_ receipt: Receipt, resource: RecordingShareRequest.Resource) throws {
            let folder = resource == .recording ? "saved" : "shared"
            guard receipt.ownerId == owner, receipt.workspaceId == workspace,
                  resource.accepts(receipt.id), receipt.path == "/\(folder)/recordings/\(receipt.id)",
                  receipt.sessionID == sessionID,
                  receipt.content.isValid, receipt.media?.kind == receipt.content.media,
                  receipt.media.map({ $0.size > 0 && $0.size <= 500 * 1_048_576 }) ?? true,
                  receipt.transcript == nil || (receipt.hasTranscript && receipt.transcript?.sessionID == sessionID)
            else { throw Failure.invalid }
        }

        func link(_ receipt: Receipt, for recording: Receipt, now: Date) throws -> Link {
            try validate(receipt, resource: .grant)
            guard receipt.recordingId == recording.id, receipt.content.allowed(by: recording.content),
                  let recipient = receipt.recipientId, recipient > 0, recipient != owner,
                  let raw = receipt.expiresAt,
                  let expiry = (try? Date(raw, strategy: .iso8601.time(includingFractionalSeconds: true)))
                    ?? (try? Date(raw, strategy: .iso8601)), expiry > now
            else { throw Failure.invalid }
            let url = origin.appendingPathComponent("shared/recordings/" + receipt.id)
            return Link(id: receipt.id, recipient: recipient, expiry: expiry, content: receipt.content, url: url)
        }
    }

    struct Link: Identifiable, Equatable {
        let id: String
        let recipient: Int
        let expiry: Date
        let content: Content
        let url: URL
    }

    struct Receipt: Decodable, Identifiable {
        struct SoundOrMovie: Decodable { let kind: Media; let size: Int }
        struct Text: Decodable { let sessionID: UUID }
        let id: String
        let path: String
        let ownerId: Int
        let workspaceId: Int
        let recordingId: String?
        let recipientId: Int?
        let expiresAt: String?
        let title: String?
        let media: SoundOrMovie?
        let hasTranscript: Bool
        let hasAudio: Bool
        let hasVideo: Bool
        let transcript: Text?
        let sessionID: UUID?
        var content: Content { .init(transcript: hasTranscript, audio: hasAudio, video: hasVideo) }
    }

    struct Content: Equatable {
        var transcript = false
        var audio = false
        var video = false
        var media: Media? { video ? .video : audio ? .audio : nil }
        var isValid: Bool { (transcript || audio) && (!video || audio) }
        func allowed(by options: Content) -> Bool {
            isValid && (!transcript || options.transcript) && (!audio || options.audio) && (!video || options.video)
        }
    }

    struct Grant {
        let id = UUID()
        let recording: String
        let recipient: Recipient
        let expires: Date
        let content: Content
        var request: RecordingShareRequest {
            .grant(
                id: id,
                recording: recording,
                recipient: recipient.id,
                expires: expires,
                transcript: content.transcript,
                audio: content.audio,
                video: content.video
            )
        }
    }

    /// Only an export lives here. Keep the file until preview, transfer and
    /// any explicit retry have retired. Text alone never needs a file.
    final class Files: Sendable {
        let directory: URL
        init(in root: URL = FileManager.default.temporaryDirectory) throws {
            let folder = root.appendingPathComponent("meeting-share-" + UUID().uuidString, isDirectory: true)
            var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
            #if os(iOS)
            attributes[.protectionKey] = FileProtectionType.complete
            #endif
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: attributes)
            directory = folder
        }
        func remove() { try? FileManager.default.removeItem(at: directory) }
        deinit { remove() }
    }

    struct Export {
        let revision: Date
        let transcript: Data?
        let files: Files?
        let mediaURL: URL?
        var earlyVideoEnd: Double? = nil
        /// Only for a locally transformed source. Never serialized.
        var sourceFingerprint: String?
    }

    struct Preview {
        let id: UUID
        let selection: Content
        let export: Export
        let mediaBytes: Int
        let totalBytes: Int
        let text: String?
        let request: RecordingShareRequest

        func verified(_ response: Data, scope: Scope) throws -> Receipt {
            let receipt = try JSONDecoder().decode(Receipt.self, from: response)
            try scope.validate(receipt, resource: .recording)
            guard receipt.content == selection, receipt.recipientId == nil, receipt.recordingId == nil,
                  receipt.transcript?.sessionID == (selection.transcript ? scope.sessionID : nil),
                  (receipt.media?.size ?? 0) == mediaBytes
            else { throw Failure.invalid }
            return receipt
        }

        @concurrent static func make(scope: Scope, selection: Content, export: Export, id: UUID = UUID()) async throws -> Preview {
            try Task.checkCancellation()
            guard id != scope.sessionID, selection.isValid, selection.transcript == (export.transcript != nil),
                  selection.audio == (export.mediaURL != nil) else { throw Failure.invalid }
            var manifest: [String: Any] = [
                "requestId": id.uuidString.lowercased(), "sessionID": scope.sessionID.uuidString,
                "ownerId": scope.owner, "workspaceId": scope.workspace,
                "consent": ["transcript": selection.transcript, "audio": selection.audio, "video": selection.video]
            ]
            var text: String?
            if let data = export.transcript {
                _ = try PichiProtectedPublicationPayload.validate(data)
                let transcript = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                guard transcript?["sessionID"] as? String == scope.sessionID.uuidString else { throw Failure.invalid }
                manifest["transcript"] = transcript
                let speakers = (transcript?["speakers"] as? [[String: Any]])?.compactMap { $0["displayName"] as? String } ?? []
                let lines = (transcript?["segments"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []
                text = ([transcript?["title"] as? String ?? "", speakers.joined(separator: ", ")] + lines).joined(separator: "\n")
            }
            let boundary = UUID(), separator = "--" + boundary.uuidString
            var header = Data("\(separator)\r\nContent-Disposition: form-data; name=\"manifest\"\r\n\r\n".utf8)
            header.append(try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys, .withoutEscapingSlashes]))
            let tail = Data("\r\n\(separator)--\r\n".utf8)
            let body: RecordingShareRequest.Body
            var size = 0
            if let media = selection.media {
                guard let files = export.files, let url = export.mediaURL, url.deletingLastPathComponent().standardizedFileURL == files.directory.standardizedFileURL,
                      let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                      attributes[.type] as? FileAttributeType == .typeRegular,
                      let length = attributes[.size] as? Int, length > 0 else { throw Failure.invalid }
                guard length <= 500 * 1_048_576 else { throw Failure.tooLarge }
                let name = media == .audio ? "audio.m4a" : "video.mp4"
                header.append(Data("\r\n\(separator)\r\nContent-Disposition: form-data; name=\"media\"; filename=\"\(name)\"\r\nContent-Type: \(media.rawValue)/mp4\r\n\r\n".utf8))
                let target = files.directory.appendingPathComponent("multipart")
                try header.write(to: target, options: .withoutOverwriting)
                let input = try FileHandle(forReadingFrom: url)
                defer { try? input.close() }
                let output = try FileHandle(forWritingTo: target)
                defer { try? output.close() }
                try output.seekToEnd()
                while let block = try input.read(upToCount: 256 * 1024), !block.isEmpty {
                    try Task.checkCancellation()
                    size += block.count
                    guard size <= length else { throw Failure.changed }
                    try output.write(contentsOf: block)
                }
                guard size == length else { throw Failure.changed }
                try output.write(contentsOf: tail)
                body = .multipartFile(target, bytes: header.count + size + tail.count)
            } else {
                body = .text(header + tail)
            }
            try Task.checkCancellation()
            return Preview(
                id: id,
                selection: selection,
                export: export,
                mediaBytes: size,
                totalBytes: header.count + size + tail.count,
                text: text,
                request: .save(boundary: boundary, body: body)
            )
        }
    }
}
