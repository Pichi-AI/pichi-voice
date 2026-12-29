import Foundation

/// How the agent helper asks the running application to transcribe a file: one request to the local API on
/// this Mac. The helper loads no speech model itself; the application owns the model, the history and the
/// right to say it is busy. What may be asked is decided by the same switch as the file transcriptions.
nonisolated struct PichiAgentAppBridge {
    struct Reply: Decodable, Equatable {
        var id: UUID
        var fileName: String
        var text: String
        var durationSeconds: Double
        /// False while saving the history is off: the text is then only in this answer.
        var savedToHistory: Bool
    }

    /// What `GET /v1/meetings/live` says about the call recording now. Only the fields an agent needs.
    struct LiveReply: Decodable, Equatable {
        struct Availability: Decodable, Equatable {
            /// `available`, `degraded` or `unavailable`.
            var state: String
            var reason: String?
        }

        struct Utterance: Decodable, Equatable {
            var id: UUID
            /// `you` is the user's microphone, `them` is the sound the call plays on this Mac.
            var speaker: String
            var text: String
            var start: Double
            var end: Double
        }

        /// The unfinished words of a turn that is being spoken. They can still change or disappear.
        struct Partial: Decodable, Equatable {
            var id: UUID
            var speaker: String
            var text: String
            var start: Double
        }

        /// Nil while no call is recording.
        var sessionID: UUID?
        var revision: UInt64
        var availability: Availability
        var utterances: [Utterance]
        var partials: [Partial]
    }

    /// What a request for the live text came back with: nothing new since the revision the caller already has, or the text.
    enum LiveAnswer: Equatable {
        case unchanged
        case reading(LiveReply)
    }

    struct Failure: Error, Equatable {
        var message: String
    }

    static let defaultPort = 47_733
    /// The live text is answered from memory, so a slow answer means the application is stuck.
    static let liveWaitLimit: TimeInterval = 15
    /// A long recording takes minutes, and the answer comes only at the end.
    static let waitLimit: TimeInterval = 4 * 60 * 60

    /// A value from the application's saved settings, never from this process's arguments.
    var preference: (_ key: String) -> Any?
    var appName: String
    /// Sends a request and returns what came back. The one place that touches the network, so tests stand in for it.
    var send: (_ request: URLRequest) throws -> (status: Int, body: Data)

    init(preference: @escaping (String) -> Any?, appName: String, send: ((URLRequest) throws -> (status: Int, body: Data))? = nil) {
        self.preference = preference
        self.appName = appName
        self.send = send ?? Self.systemSend
    }

    func transcribe(path: String) throws -> Reply {
        guard self.preference(PichiAgentAccess.localAPIEnabledKey) as? Bool == true else {
            throw Failure(message: "Transcribing files needs the local API of \(self.appName), and it is off. "
                + "Tell the user to open \(self.appName) > Settings > AI Agents and press Turn on next to File transcriptions, "
                + "then try again.")
        }
        let url = try self.address(path: "/v1/file-transcriptions")
        var request = URLRequest(url: url, timeoutInterval: Self.waitLimit)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["path": path, "client": "agent"])
        let answer: (status: Int, body: Data)
        do { answer = try self.send(request) } catch { throw self.unreachable(error) }
        guard answer.status == 200 else { throw Failure(message: self.problem(status: answer.status, body: answer.body)) }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: answer.body) else {
            throw Failure(message: "\(self.appName) answered in a way this version does not understand. Update the plugin and the application.")
        }
        return reply
    }

    /// Asks for the text of the call that is recording now. `session` and `since` are what the caller saw last: while
    /// nothing changed the application answers that there is nothing new, and no text is carried over.
    func liveMeeting(session: UUID?, since: UInt64?) throws -> LiveAnswer {
        guard self.preference(PichiAgentAccess.localAPIEnabledKey) as? Bool == true else {
            throw Failure(message: "The text of a call that is recording needs the local API of \(self.appName), and it is off. "
                + "Tell the user to open \(self.appName) > Settings > AI Agents and press Turn on next to Meetings, "
                + "then try again.")
        }
        var query: [String] = []
        if let session, let since { query = ["session=\(session.uuidString)", "since=\(since)"] }
        let url = try self.address(path: "/v1/meetings/live" + (query.isEmpty ? "" : "?" + query.joined(separator: "&")))
        var request = URLRequest(url: url, timeoutInterval: Self.liveWaitLimit)
        request.httpMethod = "GET"
        let answer: (status: Int, body: Data)
        do { answer = try self.send(request) } catch { throw self.unreachable(error, live: true) }
        switch answer.status {
        case 304:
            return .unchanged
        case 200:
            guard let reply = try? JSONDecoder().decode(LiveReply.self, from: answer.body) else {
                throw Failure(message: "\(self.appName) answered in a way this version does not understand. Update the plugin and the application.")
            }
            return .reading(reply)
        case 404:
            throw Failure(message: "This version of \(self.appName) cannot give the text of a call that is recording. Tell the user to update the application.")
        case 503:
            throw Failure(message: "\(self.appName) is switching its profile. Try again in a moment.")
        default:
            throw Failure(message: "\(self.appName) could not give the text of the call (status \(answer.status)).")
        }
    }

    private func address(path: String) throws -> URL {
        let port = (self.preference(PichiAgentAccess.localAPIPortKey) as? Int).flatMap { (1...65_535).contains($0) ? $0 : nil } ?? Self.defaultPort
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            throw Failure(message: "The address of the local API is not valid.")
        }
        return url
    }

    private func unreachable(_ error: Error, live: Bool = false) -> Failure {
        let code = (error as? URLError)?.code
        if code == .cannotConnectToHost || code == .networkConnectionLost || code == .cannotFindHost {
            return Failure(message: "\(self.appName) is not running, or its local API is off or on another port. "
                + "Tell the user to open \(self.appName) and try again.")
        }
        if code == .timedOut {
            return live
                ? Failure(message: "\(self.appName) did not answer in time with the text of the call. It may be busy; try again in a moment.")
                : Failure(message: "The transcription took too long. It may still finish in \(self.appName); look in File transcriptions later.")
        }
        return Failure(message: "The request to \(self.appName) did not go through: \(error.localizedDescription). "
            + "If this agent runs in a sandbox, it needs permission to reach this Mac's local network.")
    }

    private func problem(status: Int, body: Data) -> String {
        let reason = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? String
        switch status {
        case 409:
            return "\(self.appName) is busy with another transcription or a recording. Wait a moment and try again. "
                + (reason.map { "(\($0))" } ?? "")
        case 503:
            return "\(self.appName) is switching its profile. Try again in a moment."
        default:
            return reason ?? "\(self.appName) could not transcribe the file (status \(status))."
        }
    }

    /// Blocks the helper's only thread of work until the answer comes. An agent waits for one tool at a time.
    private static func systemSend(_ request: URLRequest) throws -> (status: Int, body: Data) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = request.timeoutInterval
        configuration.timeoutIntervalForResource = request.timeoutInterval
        configuration.waitsForConnectivity = false
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        final class Box: @unchecked Sendable { var outcome: Result<(Int, Data), Error> = .failure(URLError(.unknown)) }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { data, response, error in
            if let error { box.outcome = .failure(error) }
            else if let http = response as? HTTPURLResponse { box.outcome = .success((http.statusCode, data ?? Data())) }
            done.signal()
        }.resume()
        done.wait()
        let (status, body) = try box.outcome.get()
        return (status, body)
    }
}
