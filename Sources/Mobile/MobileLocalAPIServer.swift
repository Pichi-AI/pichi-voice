import Foundation
import Network

extension MobileLocalAPI {
    struct Request {
        let method: String
        let path: String
        let query: [String: String]
        /// Header names are lowercased.
        let headers: [String: String]
    }

    struct Response {
        let status: Int
        let headers: [String: String]
        let body: Data
        /// Server-Sent Events: the headers go out first, then every chunk as it arrives. The
        /// connection closes when the stream finishes, so such an answer has no length.
        let stream: AsyncStream<Data>?

        init(status: Int, headers: [String: String], body: Data = Data(), stream: AsyncStream<Data>? = nil) {
            self.status = status
            self.headers = headers
            self.body = body
            self.stream = stream
        }

        /// The status line and headers as sent.
        var head: Data {
            var fields = headers
            if stream == nil { fields["Content-Length"] = "\(body.count)" }
            fields["Cache-Control"] = "no-store"
            fields["Connection"] = "close"
            let lines = fields.map { "\($0.key): \($0.value)\r\n" }.sorted().joined()
            return Data("HTTP/1.1 \(status) \(reason)\r\n\(lines)\r\n".utf8)
        }

        private var reason: String {
            switch status {
            case 200: "OK"
            case 400: "Bad Request"
            case 401: "Unauthorized"
            case 403: "Forbidden"
            case 404: "Not Found"
            case 405: "Method Not Allowed"
            case 409: "Conflict"
            case 413: "Payload Too Large"
            default: "Service Unavailable"
            }
        }
    }

    /// What callers may make the server hold before their request is checked.
    nonisolated struct Limits: Sendable {
        var requestBytes: Int
        var connections: Int
        /// A connection that has not sent its complete request by then is closed.
        var requestTime: Duration
    }

    enum ParsedRequest {
        case incomplete
        case request(Request)
        case failure(Response)
    }

    static func parse(_ received: Data, limit: Int) -> ParsedRequest {
        let tooLarge = ParsedRequest.failure(failure("request_too_large", "Request too large.", status: 413))
        let malformed = ParsedRequest.failure(failure("bad_request", "Malformed request.", status: 400))
        guard received.count <= limit else { return tooLarge }
        guard let end = received.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
        guard let text = String(data: received[..<end.lowerBound], encoding: .utf8) else { return malformed }
        let lines = text.components(separatedBy: "\r\n")
        let requestLine = lines[0].split(separator: " ", maxSplits: 2).map(String.init)
        guard requestLine.count >= 2 else { return malformed }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let name = line[..<separator].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
        }
        // No route reads a body. It is received all the same, so that the refusal reaches a caller
        // that is still sending.
        guard let length = Int(headers["content-length"] ?? "0"), length >= 0 else { return malformed }
        guard length <= limit, end.upperBound + length <= limit else { return tooLarge }
        guard received.count >= end.upperBound + length else { return .incomplete }

        let target = requestLine[1]
        guard let components = URLComponents(string: target.hasPrefix("http") ? target : "http://127.0.0.1" + target) else {
            return malformed
        }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return .request(Request(method: requestLine[0].uppercased(), path: components.path, query: query, headers: headers))
    }

    /// A loopback peer does not prove a local app: a web page whose host name resolves to
    /// 127.0.0.1 connects from loopback too. So the Host header must name this server, and
    /// requests with Origin, which browsers and web views send, are refused.
    static func rejection(of request: Request, port: UInt16) -> Response? {
        if request.headers["origin"] != nil {
            return failure("forbidden", "Browser requests are not allowed.", status: 403)
        }
        let hosts = ["127.0.0.1", "localhost", "[::1]"].map { "\($0):\(port)" }
        guard let host = request.headers["host"]?.lowercased(), hosts.contains(host) else {
            return failure("forbidden", "Host not allowed.", status: 403)
        }
        return nil
    }
}

@MainActor
protocol MobileLocalAPIRouting: AnyObject {
    func route(_ request: MobileLocalAPI.Request) async -> MobileLocalAPI.Response
}

/// The HTTP server of the iPhone and iPad app: one request per connection, on 127.0.0.1 only.
/// It is separate from the macOS `LocalAPIServer`, whose routes take audio uploads and which
/// FluidVoice maintains. This one runs only during a recording, streams events, takes the next
/// port when one is busy, and bounds what an unknown caller can hold.
@MainActor
final class MobileLocalAPIServer {
    private let router: any MobileLocalAPIRouting
    private let limits: MobileLocalAPI.Limits
    private let queue = DispatchQueue(label: "ai.pichi.mobile-local-api", qos: .utility)
    private var listener: NWListener?
    private var listenerGeneration: UUID?
    /// Listeners that were cancelled and still hold their port. The next start waits for them, so
    /// that a restarted server gets the port its clients know.
    private var closingListeners: Set<UUID> = []
    private var isWaitingForPort = false
    private var connections: [ObjectIdentifier: MobileLocalAPIConnection] = [:]
    /// Ports of the current start, in order, and the one being bound.
    private var ports: [UInt16] = []
    private var portIndex = 0
    private var readyWaiters: [CheckedContinuation<UInt16?, Never>] = []
    /// Set while the server accepts connections.
    private(set) var boundPort: UInt16?
    /// Called when a listener that was serving failed; `start` may be called again.
    var onListenerLost: (() -> Void)?

    init(router: any MobileLocalAPIRouting, limits: MobileLocalAPI.Limits = MobileLocalAPI.limits) {
        self.router = router
        self.limits = limits
    }

    /// Takes the first of `ports` that no other listener holds.
    func start(ports: [UInt16]) {
        guard listener == nil, !isWaitingForPort else { return }
        self.ports = ports
        if closingListeners.isEmpty { listen(portIndex: 0) } else { isWaitingForPort = true }
    }

    /// The bound port once the server accepts connections; nil when it stopped or every port failed.
    func waitUntilReady() async -> UInt16? {
        if let boundPort { return boundPort }
        guard listener != nil || isWaitingForPort else { return nil }
        return await withCheckedContinuation { readyWaiters.append($0) }
    }

    /// Ends every connection at once. The handle joins the routes that were still answering.
    @discardableResult
    func stop() -> Task<Void, Never> {
        isWaitingForPort = false
        retireListener()
        boundPort = nil
        resolveWaiters(nil)
        let closing = Array(connections.values)
        for connection in closing { connection.close() }
        return Task { @MainActor in
            for connection in closing { await connection.waitForPendingWork() }
        }
    }

    private func retireListener() {
        if let listener, let listenerGeneration {
            closingListeners.insert(listenerGeneration)
            listener.cancel()
        }
        listener = nil
        listenerGeneration = nil
    }

    /// Only 127.0.0.1, the address that clients use, so the port is neither reachable nor visible from the network. Bound to every
    /// loopback address instead, the server could lose its clients: another app may bind 127.0.0.1 itself afterwards, and the more
    /// exact address wins, so that app would get the requests with their tokens.
    nonisolated static func listenerParameters(port: NWEndpoint.Port) -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        return parameters
    }

    private func listen(portIndex index: Int) {
        do {
            guard index < ports.count, let port = NWEndpoint.Port(rawValue: ports[index]) else {
                resolveWaiters(nil)
                return
            }
            let listener = try NWListener(using: Self.listenerParameters(port: port))
            let generation = UUID()
            listener.newConnectionHandler = { [weak self] connection in
                guard Self.isLoopback(connection.endpoint) else { return connection.cancel() }
                Task { @MainActor [weak self] in
                    guard let self else { return connection.cancel() }
                    self.accept(connection, generation: generation)
                }
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in self?.handle(state, generation: generation) }
            }
            portIndex = index
            self.listener = listener
            listenerGeneration = generation
            listener.start(queue: queue)
        } catch {
            DebugLogger.shared.error("Local API failed to start: \(error.localizedDescription)", source: "MobileLocalAPI")
            resolveWaiters(nil)
        }
    }

    private func handle(_ state: NWListener.State, generation: UUID) {
        if case .cancelled = state, closingListeners.remove(generation) != nil {
            guard isWaitingForPort, closingListeners.isEmpty else { return }
            isWaitingForPort = false
            return listen(portIndex: 0)
        }
        guard listenerGeneration == generation else { return }
        switch state {
        case .ready:
            let port = ports[portIndex]
            DebugLogger.shared.info("Local API listening on http://127.0.0.1:\(port)", source: "MobileLocalAPI")
            boundPort = port
            resolveWaiters(port)
        case .failed(.posix(.EADDRINUSE)) where boundPort == nil && portIndex + 1 < ports.count:
            // This listener never accepted a connection, so only it is retired.
            retireListener()
            listen(portIndex: portIndex + 1)
        case let .failed(error):
            DebugLogger.shared.error("Local API listener failed: \(error.localizedDescription)", source: "MobileLocalAPI")
            let wasServing = boundPort != nil
            stop()
            if wasServing { onListenerLost?() }
        case .cancelled:
            // Its port is free already, so nothing is left to wait for.
            listener = nil
            stop()
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection, generation: UUID) {
        guard listenerGeneration == generation else { return connection.cancel() }
        if connections.count >= limits.connections {
            // The caller that has asked for nothing for the longest time makes room.
            guard let idle = connections.values.filter(\.isWaitingForRequest).min(by: { $0.openedAt < $1.openedAt }) else {
                return connection.cancel()
            }
            idle.close()
        }
        let handler = MobileLocalAPIConnection(connection: connection, router: router, port: ports[portIndex], limits: limits)
        keep(handler)
        handler.start(on: queue)
    }

    private func keep(_ handler: MobileLocalAPIConnection) {
        let id = ObjectIdentifier(handler)
        handler.onClose = { [weak self] in self?.connections[id] = nil }
        connections[id] = handler
    }

    private func resolveWaiters(_ port: UInt16?) {
        let waiters = readyWaiters
        readyWaiters = []
        for waiter in waiters { waiter.resume(returning: port) }
    }

    private nonisolated static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        return switch host {
        case let .name(name, _): name.caseInsensitiveCompare("localhost") == .orderedSame
        case let .ipv4(address): address.isLoopback
        case let .ipv6(address): address.isLoopback
        @unknown default: false
        }
    }

    #if DEBUG
    var connectionCountForTesting: Int { connections.count }
    func keepForTesting(_ handler: MobileLocalAPIConnection) { keep(handler) }
    func listenForTesting(ports: [UInt16]) -> UUID {
        self.ports = ports
        let generation = UUID()
        listenerGeneration = generation
        return generation
    }
    func handleForTesting(_ state: NWListener.State, generation: UUID) { handle(state, generation: generation) }
    #endif
}

/// One connection: receives one request, sends one answer, whole or as a stream, and closes.
@MainActor
final class MobileLocalAPIConnection {
    typealias ReceiveCompletion = @Sendable (Data?, Bool, NWError?) -> Void
    typealias SendCompletion = @Sendable (NWError?) -> Void

    private let connection: NWConnection
    private let router: any MobileLocalAPIRouting
    private let port: UInt16
    private let limits: MobileLocalAPI.Limits
    private var received = Data()
    private var isClosed = false
    let openedAt = ContinuousClock.now
    private(set) var isWaitingForRequest = true
    private var requestDeadline: Task<Void, Never>?
    private var routeTask: Task<Void, Never>?
    /// Sends a stream chunk by chunk, each after the previous one was handed to the network, so a
    /// slow client bounds the memory held for it.
    private var streamTask: Task<Void, Never>?
    var onClose: (() -> Void)?

    init(connection: NWConnection, router: any MobileLocalAPIRouting, port: UInt16, limits: MobileLocalAPI.Limits) {
        self.connection = connection
        self.router = router
        self.port = port
        self.limits = limits
    }

    func start(on queue: DispatchQueue) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: Task { @MainActor [weak self] in self?.close() }
            default: break
            }
        }
        connection.start(queue: queue)
        beginRequest()
    }

    private func beginRequest() {
        requestDeadline = Task { @MainActor [weak self, limits] in
            try? await Task.sleep(for: limits.requestTime)
            guard !Task.isCancelled else { return }
            self?.close()
        }
        receive()
    }

    private func receive() {
        receiveBytes { [weak self] data, ended, error in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosed else { return }
                guard error == nil else { return self.close() }
                if let data { self.received.append(data) }
                switch MobileLocalAPI.parse(self.received, limit: self.limits.requestBytes) {
                case .incomplete where !ended:
                    self.receive()
                case .incomplete where self.received.isEmpty:
                    self.close()
                case .incomplete:
                    self.answer(MobileLocalAPI.failure("bad_request", "Malformed request.", status: 400))
                case let .failure(response):
                    self.answer(response)
                case let .request(request):
                    self.serve(request, ended: ended)
                }
            }
        }
    }

    private func serve(_ request: MobileLocalAPI.Request, ended: Bool) {
        isWaitingForRequest = false
        if let rejection = MobileLocalAPI.rejection(of: request, port: port) { return answer(rejection) }
        requestDeadline?.cancel()
        routeTask = Task { @MainActor in
            defer {
                routeTask = nil
                reportCloseIfDone()
            }
            guard !Task.isCancelled else { return }
            let response = await router.route(request)
            guard !Task.isCancelled else { return }
            answer(response)
        }
        if !ended { watchForLoss() }
    }

    /// Notices a caller that went away while a route waits or streams. The end of the caller's
    /// sending direction alone does not count: it can still read. Further bytes are ignored.
    private func watchForLoss() {
        receiveBytes { [weak self] _, ended, error in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosed else { return }
                if error != nil { self.close() } else if !ended { self.watchForLoss() }
            }
        }
    }

    private func answer(_ response: MobileLocalAPI.Response) {
        isWaitingForRequest = false
        guard !isClosed else { return }
        requestDeadline?.cancel()
        guard let stream = response.stream else {
            return sendBytes(response.head + response.body) { [weak self] _ in
                Task { @MainActor [weak self] in self?.close() }
            }
        }
        // Cancelling this task ends the iteration, which ends the producer's stream.
        streamTask = Task { @MainActor in
            defer {
                streamTask = nil
                close()
                reportCloseIfDone()
            }
            guard await send(response.head) else { return }
            for await chunk in stream {
                guard !Task.isCancelled, await send(chunk) else { return }
            }
        }
    }

    private func send(_ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            sendBytes(data) { continuation.resume(returning: $0 == nil) }
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        requestDeadline?.cancel()
        cancelConnection()
        routeTask?.cancel()
        streamTask?.cancel()
        reportCloseIfDone()
    }

    func waitForPendingWork() async {
        await routeTask?.value
        await streamTask?.value
    }

    private func reportCloseIfDone() {
        guard isClosed, routeTask == nil, streamTask == nil else { return }
        let report = onClose
        onClose = nil
        report?()
    }

    private func receiveBytes(_ completion: @escaping ReceiveCompletion) {
        #if DEBUG
        if let receiveForTesting { return receiveForTesting(completion) }
        #endif
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, ended, error in
            completion(data, ended, error)
        }
    }

    private func sendBytes(_ data: Data, completion: @escaping SendCompletion) {
        #if DEBUG
        if let sendForTesting { return sendForTesting(data, completion) }
        #endif
        connection.send(content: data, completion: .contentProcessed(completion))
    }

    private func cancelConnection() {
        #if DEBUG
        if let cancelForTesting { return cancelForTesting() }
        #endif
        connection.cancel()
    }

    #if DEBUG
    var receiveForTesting: ((@escaping ReceiveCompletion) -> Void)?
    var sendForTesting: ((Data, @escaping SendCompletion) -> Void)?
    var cancelForTesting: (() -> Void)?
    func startForTesting() { beginRequest() }
    #endif
}
