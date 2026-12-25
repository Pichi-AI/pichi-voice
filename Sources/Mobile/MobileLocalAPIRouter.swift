import Foundation

/// What the routes need from the app: access checks and the recordings seen.
@MainActor
protocol MobileLocalAPIRouteHost: AnyObject {
    var sessions: MobileLocalAPISessionHub { get }
    var activeSessionID: UUID? { get }
    var servingPort: UInt16? { get }
    /// The app and the recording that a key belongs to, as long as the app may read it.
    func reader(withKey key: String) -> (app: MobileLocalAPI.Grant.ID, log: MobileLocalAPISessionLog)?
    func liveElapsed(for sessionID: UUID) -> TimeInterval?
    /// Nil unless `app` started this recording and asked Pichi to end it when the app goes silent.
    func keepAliveSeconds(of sessionID: UUID, for app: MobileLocalAPI.Grant.ID) -> Int?
    /// The app's sign that it is still there: the countdown starts over. Nil as above.
    func keepAlive(_ sessionID: UUID, by app: MobileLocalAPI.Grant.ID) -> Int?
    /// The app has the whole text of an ended recording: its key works no more.
    func received(_ sessionID: UUID, by app: MobileLocalAPI.Grant.ID)
}

/// The iPhone and iPad routes. They deliver the transcript of the one recording that the caller's key belongs to,
/// and take two signs from the app which started it: that it is still there, and that it has the whole text.
/// Starting and stopping go through links.
@MainActor
final class MobileLocalAPIRouter: MobileLocalAPIRouting {
    private weak var host: (any MobileLocalAPIRouteHost)?
    private let heartbeat: Duration

    init(host: any MobileLocalAPIRouteHost, heartbeat: Duration = MobileLocalAPI.heartbeat) {
        self.host = host
        self.heartbeat = heartbeat
    }

    struct StatusBody: Encodable {
        let api: Int
        let platform: String
        let version: String
        let build: String
        let recording: Bool
        let activeSessionID: UUID?
        let externalID: String?
        let keepAliveSeconds: Int?
        let port: UInt16?

        enum CodingKeys: String, CodingKey {
            case api, platform, version, build, recording, activeSessionID = "active_session_id",
                 externalID = "external_id", keepAliveSeconds = "keepalive_s", port
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(api, forKey: .api)
            try container.encode(platform, forKey: .platform)
            try container.encode(version, forKey: .version)
            try container.encode(build, forKey: .build)
            try container.encode(recording, forKey: .recording)
            // Always present so clients can rely on the keys; null when nothing records.
            try container.encode(activeSessionID, forKey: .activeSessionID)
            try container.encode(externalID, forKey: .externalID)
            try container.encode(keepAliveSeconds, forKey: .keepAliveSeconds)
            try container.encode(port, forKey: .port)
        }
    }

    private struct KeepAliveBody: Encodable {
        let sessionID: UUID
        let state: String
        let keepAliveSeconds: Int
        enum CodingKeys: String, CodingKey { case sessionID = "session_id", state, keepAliveSeconds = "keepalive_s" }
    }

    private struct ReceivedBody: Encodable {
        let sessionID: UUID
        let state: String
        enum CodingKeys: String, CodingKey { case sessionID = "session_id", state }
    }

    func route(_ request: MobileLocalAPI.Request) async -> MobileLocalAPI.Response {
        guard let host else { return MobileLocalAPI.failure("unavailable", "Pichi Voice is not ready.", status: 503) }
        let parts = request.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "v1" else {
            return MobileLocalAPI.failure("not_found", "Not found.", status: 404)
        }
        guard let key = Self.bearerToken(request), let (reader, own) = host.reader(withKey: key) else {
            return MobileLocalAPI.failure("unauthorized", "The session_token of a recording is required.", status: 401)
        }

        guard let route = Route(Array(parts.dropFirst())) else { return notFound() }
        guard request.method == route.method else {
            return MobileLocalAPI.failure("method_not_allowed", "Method not allowed.", status: 405)
        }

        switch route {
        case .status:
            return status(own, host: host, reader: reader)
        case let .transcript(id):
            guard let log = resolve(id, own: own) else { return notFound() }
            return await transcript(log, request: request, host: host, reader: reader)
        case let .events(id):
            guard let log = resolve(id, own: own) else { return notFound() }
            let after = Self.lastEventID(request) ?? request.query["after"].flatMap { UInt64($0) } ?? 0
            let stream = MobileLocalAPIEventStream(hub: host.sessions, log: log, after: after, heartbeat: heartbeat)
            return MobileLocalAPI.Response(status: 200, headers: [
                "Content-Type": "text/event-stream; charset=utf-8",
                "X-Content-Type-Options": "nosniff",
                "X-Accel-Buffering": "no",
            ], stream: stream.asyncStream)
        case let .keepAlive(id):
            guard let log = resolve(id, own: own), !log.state.isEnded, !log.isFinishing else { return notFound() }
            guard let seconds = host.keepAlive(log.id, by: reader) else {
                return MobileLocalAPI.failure("keepalive_off", "This app did not start the recording with keepalive_s.", status: 409)
            }
            return MobileLocalAPI.json(MobileLocalAPI.encode(KeepAliveBody(
                sessionID: log.id, state: log.state.rawValue, keepAliveSeconds: seconds)))
        case let .received(id):
            guard let log = resolve(id, own: own) else { return notFound() }
            guard log.state.isEnded, log.isComplete, let after = request.query["after"].flatMap({ UInt64($0) }), after == log.lastSeq else {
                return MobileLocalAPI.failure("not_all_received", "The text is not complete yet, or `after` is not its last number.", status: 409)
            }
            host.received(log.id, by: reader)
            return MobileLocalAPI.json(MobileLocalAPI.encode(ReceivedBody(sessionID: log.id, state: log.state.rawValue)))
        }
    }

    enum Route: Equatable {
        case status, transcript(String), events(String), keepAlive(String), received(String)

        /// Only the signs from the app change anything here.
        var method: String {
            switch self {
            case .keepAlive, .received: return "POST"
            case .status, .transcript, .events: return "GET"
            }
        }

        init?(_ segments: [String]) {
            if segments == ["status"] {
                self = .status
            } else if segments.count == 3, segments[0] == "sessions", segments[2] == "transcript" {
                self = .transcript(segments[1])
            } else if segments.count == 3, segments[0] == "sessions", segments[2] == "events" {
                self = .events(segments[1])
            } else if segments.count == 3, segments[0] == "sessions", segments[2] == "keepalive" {
                self = .keepAlive(segments[1])
            } else if segments.count == 3, segments[0] == "sessions", segments[2] == "received" {
                self = .received(segments[1])
            } else {
                return nil
            }
        }
    }

    private func status(_ own: MobileLocalAPISessionLog, host: any MobileLocalAPIRouteHost,
                        reader: MobileLocalAPI.Grant.ID) -> MobileLocalAPI.Response {
        let info = Bundle.main.infoDictionary
        // Another recording that runs by now is not this caller's business.
        let active = own.id == host.activeSessionID && !own.state.isEnded ? own : nil
        return MobileLocalAPI.json(MobileLocalAPI.encode(StatusBody(api: MobileLocalAPI.apiVersion, platform: "ios",
            version: info?["CFBundleShortVersionString"] as? String ?? "",
            build: info?["CFBundleVersion"] as? String ?? "",
            recording: active?.state == .recording,
            activeSessionID: active?.id, externalID: active?.externalID(for: reader),
            keepAliveSeconds: active.flatMap { host.keepAliveSeconds(of: $0.id, for: reader) },
            port: host.servingPort)))
    }

    /// A key opens its own recording only, by its id or as `current`.
    private func resolve(_ raw: String, own: MobileLocalAPISessionLog) -> MobileLocalAPISessionLog? {
        raw == "current" || UUID(uuidString: raw) == own.id ? own : nil
    }

    private func transcript(_ log: MobileLocalAPISessionLog, request: MobileLocalAPI.Request,
                            host: any MobileLocalAPIRouteHost, reader: MobileLocalAPI.Grant.ID) async -> MobileLocalAPI.Response {
        MeetingLiveTextAudience.shared.isReading()
        let after = request.query["after"].flatMap { UInt64($0) } ?? 0
        // Long poll: without new final text, wait for any change up to `wait` seconds.
        if let wait = request.query["wait"].flatMap(Int.init), wait > 0, log.lastSeq <= after, !log.state.isEnded {
            let seconds = min(wait, MobileLocalAPI.longPollLimitSeconds)
            _ = await host.sessions.waitForChange(since: host.sessions.version, timeout: .seconds(seconds))
        }
        guard host.sessions.contains(log) else { return notFound() }
        let duration = MobileLocalAPI.seconds(log.duration(liveElapsed: host.liveElapsed(for: log.id)))
        var body = Data("{\"complete\":\(log.isComplete),\"degraded\":\(log.isDegraded),\"duration_s\":\(duration),\"external_id\":".utf8)
        body.append(log.externalID(for: reader).map { MobileLocalAPI.encode($0) } ?? Data("null".utf8))
        body.append(Data(",\"next_after\":\(log.lastSeq),\"partial\":".utf8))
        if let partial = log.partial {
            body.append(MobileLocalAPI.encode(MobileLocalAPISessionLog.PartialBody(
                id: partial.id, rev: partial.rev, text: partial.text)))
        } else {
            body.append(Data("null".utf8))
        }
        body.append(Data(",\"session_id\":\"\(log.id.uuidString)\",\"state\":\"\(log.state.rawValue)\",\"utterances\":[".utf8))
        body.append(Data(log.utterancePayloads(after: after).joined(separator: Data(",".utf8))))
        body.append(Data("]}".utf8))
        return MobileLocalAPI.json(body)
    }

    private func notFound() -> MobileLocalAPI.Response {
        MobileLocalAPI.failure("not_found", "Not found.", status: 404)
    }

    static func bearerToken(_ request: MobileLocalAPI.Request) -> String? {
        guard let header = request.headers["authorization"] else { return nil }
        let parts = header.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0].caseInsensitiveCompare("Bearer") == .orderedSame,
              MobileLocalAPI.isWellFormedToken(parts[1]) else { return nil }
        return parts[1]
    }

    static func lastEventID(_ request: MobileLocalAPI.Request) -> UInt64? {
        request.headers["last-event-id"].flatMap { UInt64($0.trimmingCharacters(in: .whitespaces)) }
    }
}
