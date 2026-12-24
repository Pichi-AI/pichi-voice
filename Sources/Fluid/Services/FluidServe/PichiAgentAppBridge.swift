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

    struct Failure: Error, Equatable {
        var message: String
    }

    static let defaultPort = 47_733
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
                + "Tell the user to open \(self.appName) > Settings > AI Agents and press Turn on next to File transcriptions "
                + "(or switch on Enable Local API under Experiments), then try again.")
        }
        let port = (self.preference(PichiAgentAccess.localAPIPortKey) as? Int).flatMap { (1...65_535).contains($0) ? $0 : nil } ?? Self.defaultPort
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/file-transcriptions") else {
            throw Failure(message: "The address of the local API is not valid.")
        }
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

    private func unreachable(_ error: Error) -> Failure {
        let code = (error as? URLError)?.code
        if code == .cannotConnectToHost || code == .networkConnectionLost || code == .cannotFindHost {
            return Failure(message: "\(self.appName) is not running, or its local API is off or on another port. "
                + "Tell the user to open \(self.appName) and try again.")
        }
        if code == .timedOut {
            return Failure(message: "The transcription took too long. It may still finish in \(self.appName); look in File transcriptions later.")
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
        configuration.timeoutIntervalForRequest = Self.waitLimit
        configuration.timeoutIntervalForResource = Self.waitLimit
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
