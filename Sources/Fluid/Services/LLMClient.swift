import Foundation

// MARK: - Error Types

nonisolated enum LLMError: Error, LocalizedError, @unchecked Sendable {
    case invalidURL
    case invalidResponse
    case httpError(Int, String)
    case networkError(Error)
    case encodingError
    case timeout(TimeInterval)
    case invalidRequest(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return AppLocalization.text("Invalid URL")
        case .invalidResponse:
            return AppLocalization.text("Invalid response from LLM")
        case let .httpError(code, message):
            return AppLocalization.format("HTTP %@: %@", String(describing: code), String(describing: message.trimmingCharacters(in: .whitespacesAndNewlines)))
        case let .networkError(error):
            return Self.userFacingNetworkMessage(from: error)
        case .encodingError:
            return AppLocalization.text("Failed to encode request")
        case let .timeout(seconds):
            return AppLocalization.format("Request timed out after %@ seconds", String(describing: Int(seconds)))
        case let .invalidRequest(message):
            return message
        }
    }

    private static func userFacingNetworkMessage(from error: Error) -> String {
        guard let urlError = error as? URLError else {
            return AppLocalization.format("Network error: %@", String(describing: error.localizedDescription))
        }

        switch urlError.code {
        case .notConnectedToInternet:
            return AppLocalization.text("Network error: no internet connection.")
        case .timedOut:
            return AppLocalization.text("Network error: request timed out.")
        case .cannotFindHost:
            return AppLocalization.text("Network error: could not find API host.")
        case .cannotConnectToHost:
            return AppLocalization.text("Network error: could not connect to API host.")
        case .networkConnectionLost:
            return AppLocalization.text("Network error: connection dropped during the request.")
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid:
            return AppLocalization.text("Network error: TLS certificate validation failed.")
        default:
            return AppLocalization.format("Network error: %@", String(describing: urlError.localizedDescription))
        }
    }
}

// MARK: - LLMClient

/// Joins the owned session's invalidation notification. Callers separately join
/// their request tasks before cleanup: invalidateAndCancel can notify the delegate
/// immediately and does not guarantee URLProtocol.stopLoading has already run.
/// Each owned session needs its own completion rather than the redirect singleton
/// shared by unrelated transports.
final nonisolated class LLMClientSessionLifetime: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var invalidationRequested = false
    private var invalidated = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var hasInvalidated: Bool { self.lock.withLock { self.invalidated } }

    func invalidateAndWait(for session: URLSession) async {
        // Cleanup deliberately survives caller cancellation and is always joined.
        await withCheckedContinuation { continuation in
            let shouldInvalidate: Bool? = self.lock.withLock {
                if self.invalidated { return nil }
                self.waiters.append(continuation)
                if self.invalidationRequested { return false }
                self.invalidationRequested = true
                return true
            }
            if let shouldInvalidate {
                if shouldInvalidate { session.invalidateAndCancel() }
            } else { continuation.resume() }
        }
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        let pending = self.lock.withLock {
            self.invalidated = true
            let pending = self.waiters
            self.waiters.removeAll()
            return pending
        }
        for continuation in pending { continuation.resume() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        CloudTextProviderTransport.redirectPolicy.urlSession(session, task: task,
            willPerformHTTPRedirection: response, newRequest: request, completionHandler: completionHandler)
    }
}

/// Unified LLM communication layer for all modes (Transcription, Command, Rewrite).
/// Handles HTTP requests, SSE streaming, thinking token extraction, and tool call parsing.
/// Stateless, thread-safe transport. Keeping streaming decode off MainActor prevents
/// provider token bursts from delaying dictation UI and final text delivery.
final nonisolated class LLMClient: @unchecked Sendable {
    static let shared = LLMClient()

    /// Default timeout for LLM requests (30 seconds)
    static let defaultTimeoutSeconds: TimeInterval = 30

    /// Idle refresh applies separately to the client's standard and redirect-safe cloud pools.
    static let idleConnectionLimit: TimeInterval = 45
    private var session: URLSession
    private let localSession: URLSession
    private var cloudSession: URLSession
    private let cloudAuthorization: CloudTextProviderAuthorization
    private let idleConnectionLimit: TimeInterval
    private let sessionLock = NSLock()
    private var activeRequests: [Bool: Int] = [:]
    private var lastRequestEnd: [Bool: Date] = [:]

    /// Learns which models reject `temperature` so later requests stop sending it.
    private let temperatureSupport: ModelTemperatureSupport
    private let ownedSessionDidCreate: (@Sendable (LLMClientSessionLifetime) -> Void)?

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = Self.defaultTimeoutSeconds
        config.timeoutIntervalForResource = Self.defaultTimeoutSeconds * 2 // Allow extra time for resource loading
        self.session = URLSession(configuration: config)
        let localConfig = URLSessionConfiguration.ephemeral
        localConfig.httpShouldSetCookies = false
        localConfig.httpCookieStorage = nil
        localConfig.timeoutIntervalForRequest = OllamaChatAdapter.maximumTimeoutSeconds
        localConfig.timeoutIntervalForResource = OllamaChatAdapter.maximumTimeoutSeconds * 2
        self.localSession = URLSession(configuration: localConfig, delegate: CloudTextProviderTransport.redirectPolicy, delegateQueue: nil)
        // This pool may rotate after idle. Never invalidate a session shared with another service.
        self.cloudSession = URLSession(configuration: CloudTextProviderTransport.session.configuration,
            delegate: CloudTextProviderTransport.redirectPolicy, delegateQueue: nil)
        self.cloudAuthorization = .shared
        self.temperatureSupport = .shared
        self.ownedSessionDidCreate = nil
        self.idleConnectionLimit = Self.idleConnectionLimit
    }

    /// Test seam for deterministic transport fixtures; callers own the session configuration.
    init(session: URLSession, temperatureSupport: ModelTemperatureSupport = .shared,
         idleConnectionLimit: TimeInterval = LLMClient.idleConnectionLimit,
         ownedSessionDidCreate: (@Sendable (LLMClientSessionLifetime) -> Void)? = nil) {
        self.session = session
        self.localSession = session
        self.cloudSession = URLSession(configuration: session.configuration,
            delegate: session.delegate, delegateQueue: session.delegateQueue)
        self.cloudAuthorization = CloudTextProviderAuthorization(session: session)
        self.temperatureSupport = temperatureSupport
        self.ownedSessionDidCreate = ownedSessionDidCreate
        self.idleConnectionLimit = idleConnectionLimit
    }

    // MARK: - Response Types

    struct Response: @unchecked Sendable {
        /// Extracted <think>...</think> content (nil if none)
        let thinking: String?
        /// Main response content with thinking tags stripped
        let content: String
        /// Parsed tool calls for agentic modes (nil if none)
        let toolCalls: [ToolCall]
        /// Non-streaming completion metadata; callers can reject partial text without changing other workflows.
        var isIncomplete = false
    }

    struct ToolCall: @unchecked Sendable {
        let id: String
        let name: String
        let arguments: [String: Any]

        /// Get a string argument by key
        func getString(_ key: String) -> String? {
            return self.arguments[key] as? String
        }

        /// Get an optional string argument, returning nil if empty
        func getOptionalString(_ key: String) -> String? {
            guard let value = arguments[key] as? String, !value.isEmpty else { return nil }
            return value
        }
    }

    /// Collects one streamed tool call from either the Chat Completions or Responses stream.
    private struct ToolCallAccumulator {
        var id: String?
        var callID: String?
        var name: String?
        var arguments: String = ""

        static func toolCalls(from calls: [Int: Self]) -> [ToolCall] {
            calls.keys.sorted().compactMap { calls[$0]?.toolCall() }
        }

        private func toolCall() -> ToolCall? {
            guard let name else { return nil }
            let arguments = self.arguments.isEmpty ? "{}" : self.arguments
            guard let argsData = arguments.data(using: .utf8),
                  let args = try? JSONSerialization.jsonObject(with: argsData) as? [String: Any]
            else {
                DebugLogger.shared.warning(
                    "LLMClient: Dropping streamed tool call \(name) with unparseable arguments (\(self.arguments.count) chars)",
                    source: "LLMClient"
                )
                return nil
            }
            return ToolCall(id: self.callID ?? self.id ?? "call_\(UUID().uuidString.prefix(8))", name: name, arguments: args)
        }
    }

    // MARK: - Configuration

    struct Config: @unchecked Sendable {
        let messages: [[String: Any]]
        let model: String
        let baseURL: String
        let apiKey: String
        let streaming: Bool
        let tools: [[String: Any]]
        var temperature: Double?

        /// Optional token limit (max_tokens or max_completion_tokens depending on model)
        var maxTokens: Int?

        /// Immutable, nonsecret connection metadata captured by the calling mode.
        var providerOptions: [String: String] = [:]

        /// Extra request-body parameters from the existing model/user settings.
        var extraParameters: [String: Any]

        /// Optional dictation pipeline correlation for bounded latency diagnostics.
        let benchmarkID: String?

        // Retry configuration
        var maxRetries: Int = 3
        var retryDelayMs: Int = 200

        /// Timeout configuration (nil = use default)
        var timeoutSeconds: TimeInterval?

        // Optional real-time callbacks (for streaming UI updates)
        var onThinkingStart: (@Sendable () -> Void)?
        var onThinkingChunk: (@Sendable (String) -> Void)?
        var onThinkingEnd: (@Sendable () -> Void)?
        var onContentChunk: (@Sendable (String) -> Void)?
        var onToolCallStart: (@Sendable (String) -> Void)?

        init(
            messages: [[String: Any]],
            model: String,
            baseURL: String,
            apiKey: String,
            streaming: Bool = true,
            tools: [[String: Any]] = [],
            temperature: Double? = nil,
            maxTokens: Int? = nil,
            extraParameters: [String: Any] = [:],
            benchmarkID: String? = nil
        ) {
            self.messages = messages
            self.model = model
            self.baseURL = baseURL
            self.apiKey = apiKey
            self.streaming = streaming
            self.tools = tools
            self.temperature = temperature
            self.maxTokens = maxTokens
            self.extraParameters = extraParameters
            self.benchmarkID = benchmarkID
        }
    }

    // MARK: - Main Entry Point

    /// Make an LLM API call with the given configuration.
    /// Supports both streaming and non-streaming modes.
    /// Handles thinking token extraction, tool call parsing, and retries.
    @concurrent func call(_ config: Config) async throws -> Response {
        let temperatureSupport = self.temperatureSupport.boundForOperation()
        self.benchmark(config, "call_enter")
        try Task.checkCancellation()
        var request: URLRequest
        if OllamaChatAdapter.supports(config.baseURL) {
            request = try await self.preparedLocalRequest(config)
        } else { request = try buildRequest(config) }
        if let provider = CloudTextProvider.descriptor(forEndpoint: config.baseURL) {
            let headers = try await self.cloudAuthorization.headers(for: provider, credential: config.apiKey, options: config.providerOptions)
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        }
        try Task.checkCancellation()
        self.benchmark(config, "request_built bodyBytes=\(request.httpBody?.count ?? 0)")

        // Apply timeout to the request itself
        let timeout = OllamaChatAdapter.supports(config.baseURL)
            ? try OllamaChatAdapter.timeout(config) : config.timeoutSeconds ?? Self.defaultTimeoutSeconds
        request.timeoutInterval = timeout

        // A request timeout alone measures inactivity, so a stream of tokens can
        // outlive it. Native local calls also own a resource-bounded session.
        // Copy the existing configuration to preserve isolated fixture transports
        // and headers; invalidate only after inference has returned or cancelled.
        let boundedLocalSession = OllamaChatAdapter.supports(config.baseURL)
            ? try self.makeBoundedLocalSession(config) : nil
        let usesCloudPool = CloudTextProvider.descriptor(forEndpoint: request.url?.absoluteString ?? "") != nil
        let transport = boundedLocalSession?.session ?? self.acquireSession(cloud: usesCloudPool)
        defer { if boundedLocalSession == nil { self.releaseSession(cloud: usesCloudPool) } }
        do {
            let response = try await self.executeWithRetry(request: request, config: config, session: transport)
            if let boundedLocalSession {
                await boundedLocalSession.lifetime.invalidateAndWait(for: boundedLocalSession.session)
                try Task.checkCancellation()
            }
            self.benchmark(config, "call_return")
            return response
        } catch let failure as HTTPRejection where config.temperature != nil && failure.reason == .temperatureRejected {
            if let boundedLocalSession {
                await boundedLocalSession.lifetime.invalidateAndWait(for: boundedLocalSession.session)
            }
            try Task.checkCancellation()
            // Models keep dropping `temperature` (Opus 4.7+, Haiku 5.5, gpt-5...). The 400 arrives
            // before any streamed output, so retrying once without it cannot duplicate text.
            DebugLogger.shared.warning(
                "LLMClient: \(config.model) rejected temperature; retrying without it",
                source: "LLMClient"
            )
            temperatureSupport.record([config.model: false], baseURL: config.baseURL)
            var retryConfig = config
            retryConfig.temperature = nil
            return try await self.call(retryConfig)
        } catch {
            if let boundedLocalSession {
                await boundedLocalSession.lifetime.invalidateAndWait(for: boundedLocalSession.session)
            }
            self.benchmark(config, "call_fail")
            // Internal protocol classification never escapes to presentation.
            throw (error as? HTTPRejection)?.outwardError ?? error
        }
    }

    private func preparedLocalRequest(_ config: Config) async throws -> URLRequest {
        let owned = try self.makeBoundedLocalSession(config, timeoutCap: 5)
        do {
            let request = try await OllamaChatAdapter.preparedRequest(config, load: { try await owned.session.data(for: $0) })
            await owned.lifetime.invalidateAndWait(for: owned.session)
            try Task.checkCancellation()
            return request
        } catch {
            await owned.lifetime.invalidateAndWait(for: owned.session)
            throw error
        }
    }

    /// Execute request with retry logic (extracted for timeout wrapper)
    private func executeWithRetry(request: URLRequest, config: Config, session: URLSession) async throws -> Response {
        var lastError: Error?
        var request = request
        for attempt in 1...config.maxRetries {
            do {
                self.benchmark(config, "attempt_start attempt=\(attempt)")
                if config.streaming {
                    if self.isResponsesRequest(request) {
                        return try await self.processResponsesStreaming(request: request, config: config, session: session)
                    }
                    return try await self.processStreaming(request: request, config: config, session: session)
                } else {
                    return try await self.processNonStreaming(request: request, config: config, session: session)
                }
            } catch LLMError.httpError(401, _) where CloudTextProvider.descriptor(forEndpoint: config.baseURL) != nil {
                guard let provider = CloudTextProvider.descriptor(forEndpoint: config.baseURL), case .oauth = provider.authorization else {
                    throw CloudTextProviderError.http(401)
                }
                let headers = try await self.cloudAuthorization.headers(for: provider, credential: config.apiKey, options: config.providerOptions,
                                                                       rejecting: request.value(forHTTPHeaderField: "Authorization"))
                for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
                try Task.checkCancellation()
                // One authentication retry is independent of transient transport retries.
                if config.streaming { return try await self.processStreaming(request: request, config: config, session: session) }
                return try await self.processNonStreaming(request: request, config: config, session: session)
            } catch let error as URLError where self.isRetryableError(error) {
                lastError = LLMError.networkError(error)
                DebugLogger.shared.warning("LLMClient: Retry \(attempt)/\(config.maxRetries) due to \(error.code.rawValue)", source: "LLMClient")
                if attempt < config.maxRetries {
                    // Exponential backoff
                    let delayNs = UInt64(config.retryDelayMs * 1_000_000 * attempt)
                    try await Task.sleep(nanoseconds: delayNs)
                    continue
                }
            } catch let error as URLError {
                throw LLMError.networkError(error)
            } catch {
                throw error // Non-retryable error
            }
        }

        throw lastError ?? LLMError.networkError(
            NSError(domain: "LLMClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Request failed after retries"])
        )
    }

    /// Refresh only an idle owned pool. Concurrent calls keep their immutable session,
    /// and recreation preserves the delegate that rejects credential-bearing redirects.
    private func acquireSession(cloud: Bool) -> URLSession {
        self.sessionLock.withLock {
            let current = cloud ? self.cloudSession : self.session
            var selected = current
            if self.activeRequests[cloud, default: 0] == 0,
               let lastEnd = self.lastRequestEnd[cloud],
               Date().timeIntervalSince(lastEnd) > self.idleConnectionLimit {
                selected = URLSession(configuration: current.configuration,
                    delegate: current.delegate, delegateQueue: current.delegateQueue)
                if cloud { self.cloudSession = selected } else { self.session = selected }
                current.finishTasksAndInvalidate()
            }
            self.activeRequests[cloud, default: 0] += 1
            return selected
        }
    }

    private func releaseSession(cloud: Bool) {
        self.sessionLock.withLock {
            self.activeRequests[cloud, default: 0] -= 1
            self.lastRequestEnd[cloud] = Date()
        }
    }

    // MARK: - Request Building

    func buildRequest(_ config: Config) throws -> URLRequest {
        if OllamaChatAdapter.supports(config.baseURL) { return try OllamaChatAdapter.request(config) }
        // Build endpoint URL
        let baseURL = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseURL.isEmpty else {
            DebugLogger.shared.error("LLMClient: Missing base URL; refusing to fall back to OpenAI", source: "LLMClient")
            throw LLMError.invalidURL
        }

        let useResponsesAPI = Self.shouldUseResponsesAPI(baseURL: baseURL, model: config.model)
        let endpoint = Self.endpoint(for: baseURL, useResponsesAPI: useResponsesAPI)

        guard let url = URL(string: endpoint) else {
            throw LLMError.invalidURL
        }

        let body = useResponsesAPI ? self.buildResponsesBody(config) : self.buildChatCompletionsBody(config)

        // Serialize to JSON
        guard let jsonData = try? JSONSerialization.data(withJSONObject: body, options: []) else {
            throw LLMError.encodingError
        }

        // Build URLRequest
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")

        // Send Authorization whenever a key exists; some localhost endpoints still require auth.
        if let provider = CloudTextProvider.descriptor(forEndpoint: baseURL) {
            try CloudTextProvider.validateCredential(config.apiKey)
            let options = try provider.normalizedOptions(config.providerOptions)
            try provider.validateModel(config.model, options: options)
            if !provider.supportsTools, !config.tools.isEmpty {
                throw LLMError.invalidRequest(AppLocalization.text("This provider supports text enhancement and summaries. Use a provider with tool support for command mode."))
            }
            if let header = provider.projectHeader { request.setValue(options["project"], forHTTPHeaderField: header) }
            if case let .apiKey(scheme) = provider.authorization, !config.apiKey.isEmpty {
                request.setValue("\(scheme) \(config.apiKey)", forHTTPHeaderField: "Authorization")
            }
        } else if !config.apiKey.isEmpty {
            request.addValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        }

        request.httpBody = jsonData

        DebugLogger.shared.debug(
            "LLMClient: Request ready url=\(endpoint) messages=\(config.messages.count) "
                + "model=\(config.model) streaming=\(config.streaming) bodyBytes=\(jsonData.count)",
            source: "LLMClient"
        )

        return request
    }

    private static func appendingPath(_ path: String, to baseURL: String) -> String {
        baseURL.hasSuffix("/") ? "\(baseURL)\(path)" : "\(baseURL)/\(path)"
    }

    static func endpoint(for baseURL: String, useResponsesAPI: Bool) -> String {
        if useResponsesAPI {
            if baseURL.contains("/responses") {
                return baseURL
            }
            if baseURL.contains("/chat/completions") {
                return baseURL.replacingOccurrences(of: "/chat/completions", with: "/responses")
            }
            return self.appendingPath("responses", to: baseURL)
        }

        if baseURL.contains("/chat/completions") ||
            baseURL.contains("/api/chat") ||
            baseURL.contains("/api/generate")
        {
            return baseURL
        }
        return self.appendingPath("chat/completions", to: baseURL)
    }

    static func shouldUseResponsesAPI(baseURL: String, model: String) -> Bool {
        if baseURL.contains("/responses") {
            return true
        }

        guard let url = URL(string: baseURL),
              url.host?.lowercased() == "api.openai.com"
        else { return false }

        let modelLower = model.lowercased()
        return modelLower.hasPrefix("gpt-6") ||
            modelLower.hasPrefix("gpt-5") ||
            modelLower.hasPrefix("o1") ||
            modelLower.hasPrefix("o3") ||
            modelLower.hasPrefix("o4")
    }

    private func isResponsesRequest(_ request: URLRequest) -> Bool {
        request.url?.path.contains("/responses") == true
    }

    func buildChatCompletionsBody(_ config: Config) -> [String: Any] {
        var body: [String: Any] = [
            "model": config.model,
            "messages": config.messages,
        ]

        // Add temperature if provided (reasoning models like o1/o3/gpt-5 don't support it)
        if let temp = config.temperature {
            body["temperature"] = temp
        }

        // Add tools if provided
        if !config.tools.isEmpty {
            body["tools"] = config.tools
            body["tool_choice"] = "auto"
        }

        // Always send stream explicitly — providers like Ollama treat an absent key as true
        body["stream"] = config.streaming

        // Layer 1: Model-specific parameters (e.g., enable_thinking for Nemotron)
        let modelExtras = ThinkingParserFactory.getExtraParameters(for: config.model)
        for (key, value) in modelExtras {
            body[key] = value
        }

        // Layer 2: User-provided extra parameters (e.g., reasoning_effort from settings)
        for (key, value) in config.extraParameters {
            body[key] = value
        }

        if let provider = CloudTextProvider.descriptor(forEndpoint: config.baseURL),
           let format = body["response_format"] as? [String: Any] {
            body["response_format"] = provider.responseFormat(format)
        }

        // Final Layer: Common parameters with model-specific keys
        if let tokens = config.maxTokens {
            if Self.usesReasoningCompletionTokenParameter(config.model) {
                body["max_completion_tokens"] = tokens
            } else {
                body["max_tokens"] = tokens
            }
        }

        return body
    }

    private static func usesReasoningCompletionTokenParameter(_ model: String) -> Bool {
        var modelLower = model.lowercased()
        if let slash = modelLower.firstIndex(of: "/") {
            modelLower = String(modelLower[modelLower.index(after: slash)...])
        }
        return modelLower.hasPrefix("gpt-6") ||
            modelLower.hasPrefix("gpt-5") ||
            modelLower.contains("gpt-5.") ||
            modelLower.hasPrefix("o1") ||
            modelLower.hasPrefix("o3") ||
            modelLower.hasPrefix("o4") ||
            modelLower.contains("gpt-oss") ||
            (modelLower.contains("deepseek") && modelLower.contains("reasoner"))
    }

    func buildResponsesBody(_ config: Config) -> [String: Any] {
        var body: [String: Any] = [
            "model": config.model,
            "input": self.responsesInput(from: config.messages),
            "store": false,
        ]

        // Always send stream explicitly — providers like Ollama treat an absent key as true
        body["stream"] = config.streaming

        if !config.tools.isEmpty {
            body["tools"] = self.responsesTools(from: config.tools)
            body["tool_choice"] = "auto"
        }

        if let tokens = config.maxTokens {
            body["max_output_tokens"] = tokens
        }

        if let temp = config.temperature {
            body["temperature"] = temp
        }

        for (key, value) in ThinkingParserFactory.getExtraParameters(for: config.model) {
            self.addResponsesExtraParameter(name: key, value: value, to: &body)
        }

        for (key, value) in config.extraParameters {
            self.addResponsesExtraParameter(name: key, value: value, to: &body)
        }

        return body
    }

    private func addResponsesExtraParameter(name: String, value: Any, to body: inout [String: Any]) {
        if name == "reasoning_effort" {
            body["reasoning"] = ["effort": value]
        } else {
            body[name] = value
        }
    }

    private func responsesTools(from chatTools: [[String: Any]]) -> [[String: Any]] {
        var tools: [[String: Any]] = []

        for chatTool in chatTools {
            guard chatTool["type"] as? String == "function",
                  let function = chatTool["function"] as? [String: Any],
                  let name = function["name"] as? String,
                  let parameters = function["parameters"] as? [String: Any]
            else { continue }

            var tool: [String: Any] = [
                "type": "function",
                "name": name,
                "parameters": parameters,
                "strict": false,
            ]
            if let description = function["description"] as? String {
                tool["description"] = description
            }
            tools.append(tool)
        }

        return tools
    }

    private func responsesInput(from messages: [[String: Any]]) -> [[String: Any]] {
        var input: [[String: Any]] = []

        for message in messages {
            let role = message["role"] as? String ?? "user"

            if role == "tool" {
                input.append([
                    "type": "function_call_output",
                    "call_id": message["tool_call_id"] as? String ?? "call_unknown",
                    "output": message["content"] as? String ?? "",
                ])
                continue
            }

            if let content = message["content"] as? String, !content.isEmpty {
                input.append([
                    "role": role,
                    "content": content,
                ])
            } else if let parts = message["content"] as? [[String: Any]], !parts.isEmpty {
                input.append([
                    "role": role,
                    "content": parts.map(self.responsesContentPart),
                ])
            }

            guard let toolCalls = message["tool_calls"] as? [[String: Any]] else { continue }
            for toolCall in toolCalls {
                guard let function = toolCall["function"] as? [String: Any],
                      let name = function["name"] as? String
                else { continue }

                input.append([
                    "type": "function_call",
                    "call_id": toolCall["id"] as? String ?? "call_\(UUID().uuidString.prefix(8))",
                    "name": name,
                    "arguments": function["arguments"] as? String ?? "{}",
                ])
            }
        }

        return input
    }

    /// Chat Completions content parts use different type names in the Responses API.
    private func responsesContentPart(_ part: [String: Any]) -> [String: Any] {
        switch part["type"] as? String {
        case "text":
            return ["type": "input_text", "text": part["text"] as? String ?? ""]
        case "image_url":
            let url = (part["image_url"] as? [String: Any])?["url"] as? String ?? ""
            return ["type": "input_image", "image_url": url]
        default:
            return part
        }
    }

    /// Native calls have a finite total response lifetime, including streams that
    /// keep emitting. Session ownership remains with the calling operation.
    func makeBoundedLocalSession(_ config: Config, timeoutCap: TimeInterval? = nil) throws -> (session: URLSession, lifetime: LLMClientSessionLifetime) {
        guard OllamaChatAdapter.supports(config.baseURL) else { throw LLMError.invalidURL }
        guard let configuration = self.localSession.configuration.copy() as? URLSessionConfiguration else { throw LLMError.invalidResponse }
        let requested = try OllamaChatAdapter.timeout(config)
        let cap = timeoutCap ?? requested
        guard cap.isFinite, cap > 0 else { throw LLMError.invalidRequest(AppLocalization.text("Invalid local model timeout.")) }
        let timeout = min(requested, cap)
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        let lifetime = LLMClientSessionLifetime()
        let session = URLSession(configuration: configuration, delegate: lifetime, delegateQueue: nil)
        self.ownedSessionDidCreate?(lifetime)
        return (session, lifetime)
    }

    // Retain only a stable wire reason after inspecting a bounded error. The
    // registered-provider body remains redacted in every public error and log.
    private enum HTTPRejectionReason { case temperatureRejected }
    private struct HTTPRejection: Error {
        let reason: HTTPRejectionReason
        let outwardError: LLMError
    }
    private static let maximumHTTPErrorBytes = 64 * 1024

    private func boundedHTTPErrorBody(_ bytes: URLSession.AsyncBytes) async throws -> (data: Data, complete: Bool) {
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < Self.maximumHTTPErrorBytes else { return (data, false) }
            data.append(byte)
        }
        return (data, true)
    }

    private func httpFailure(status: Int, body: (data: Data, complete: Bool), request: URLRequest) -> Error {
        let outward = LLMError.httpError(status, self.safeHTTPErrorBody(body.data, request: request))
        if status == 400, body.complete, Self.temperatureWasRejected(in: body.data) {
            return HTTPRejection(reason: .temperatureRejected, outwardError: outward)
        }
        // The outward error hides a registered cloud reply, so Command Mode cannot read an image
        // rejection in it. Recognize one in the raw reply and carry only that fact.
        if body.complete, CloudTextProvider.descriptor(forEndpoint: request.url?.absoluteString ?? "") != nil,
           ModelImageRejection.isRejection(status: status, rawReply: String(decoding: body.data, as: UTF8.self)),
           ModelImageRejection.sendsImage(Self.sentMessages(request)) {
            return ModelImageRejection(status: status, outwardError: outward)
        }
        return outward
    }

    private static func sentMessages(_ request: URLRequest) -> [[String: Any]]? {
        guard let body = request.httpBody,
              let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return root["messages"] as? [[String: Any]]
    }

    private static func temperatureWasRejected(in data: Data) -> Bool {
        guard data.count <= self.maximumHTTPErrorBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        let fields = root["error"] as? [String: Any] ?? root
        let parameter = fields["param"] as? String
        if let parameter, !parameter.isEmpty, parameter != "temperature" { return false }
        let codes = [fields["code"] as? String, fields["type"] as? String].compactMap { $0?.lowercased() }
        // A value/range rejection is not evidence of an unsupported parameter.
        if codes.contains(where: { ["invalid_value", "unsupported_value", "out_of_range", "invalid_parameter_value"].contains($0) }) {
            return false
        }
        if parameter == "temperature", codes.contains("unsupported_parameter") { return true }
        guard let message = (root["error"] as? String) ?? fields["message"] as? String else { return false }
        let wireMessage = message.lowercased()
        guard wireMessage.range(of: #"\btemperature\b"#, options: .regularExpression) != nil else { return false }
        return ["unsupported", "not supported", "does not support", "deprecated", "not allowed", "not permitted"]
            .contains { wireMessage.contains($0) }
    }

    private func safeHTTPErrorBody(_ data: Data, request: URLRequest) -> String {
        if CloudTextProvider.descriptor(forEndpoint: request.url?.absoluteString ?? "") != nil { return AppLocalization.text("Cloud provider request failed.") }
        return String(data: data, encoding: .utf8) ?? "Unknown error"
    }

    // MARK: - Non-Streaming Response

    private func processNonStreaming(request: URLRequest, config: Config, session: URLSession) async throws -> Response {
        DebugLogger.shared.debug("LLMClient: Making non-streaming request to \(request.url?.absoluteString ?? "unknown")", source: "LLMClient")

        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            let body = try await self.boundedHTTPErrorBody(bytes)
            let errText = self.safeHTTPErrorBody(body.data, request: request)
            DebugLogger.shared.error("LLMClient: HTTP error \(http.statusCode): \(errText.prefix(200))", source: "LLMClient")
            throw self.httpFailure(status: http.statusCode, body: body, request: request)
        }
        // Successful replies retain the same complete Data and parsing contract.
        var data = Data()
        for try await byte in bytes { try Task.checkCancellation(); data.append(byte) }
        try Task.checkCancellation()
        self.benchmark(config, "response_data bytes=\(data.count)")

        DebugLogger.shared.debug("LLMClient: Non-streaming response received (\(data.count) bytes)", source: "LLMClient")

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.invalidResponse
        }

        var parsed: Response
        if OllamaChatAdapter.supports(config.baseURL) {
            self.benchmark(config, "native_timing \(OllamaChatAdapter.timingDiagnostics(json))")
            parsed = self.parseMessageResponse(try OllamaChatAdapter.message(json, completed: true))
        } else if self.isResponsesRequest(request) {
            parsed = try self.parseResponsesResponse(json)
            let status = json["status"] as? String
            let output = json["output"] as? [[String: Any]] ?? []
            parsed.isIncomplete = (status != nil && status != "completed") ||
                json["incomplete_details"] is [String: Any] ||
                output.contains { $0["status"] as? String == "incomplete" }
        } else {
            guard let choices = json["choices"] as? [[String: Any]],
                  let choice = choices.first,
                  let message = choice["message"] as? [String: Any]
            else { throw LLMError.invalidResponse }
            parsed = self.parseMessageResponse(message)
            // Only truncation counts; compatible servers use varied names for a normal stop.
            if let reason = choice["finish_reason"] as? String {
                parsed.isIncomplete = ["length", "max_tokens", "content_filter"].contains(reason.lowercased())
            }
        }
        self.benchmark(config, "response_decoded")
        return parsed
    }

    private func processResponsesStreaming(request: URLRequest, config: Config, session: URLSession) async throws -> Response {
        DebugLogger.shared.debug("LLMClient: Starting Responses streaming request to \(request.url?.absoluteString ?? "unknown")", source: "LLMClient")

        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        self.benchmark(config, "response_headers")

        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            let body = try await self.boundedHTTPErrorBody(bytes)
            throw self.httpFailure(status: http.statusCode, body: body, request: request)
        }

        var contentBuffer: [String] = []
        var toolCallsByIndex: [Int: ToolCallAccumulator] = [:]
        var didLogFirstContent = false

        for try await rawLine in bytes.lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { continue }

            var jsonString = String(line.dropFirst(5))
            if jsonString.hasPrefix(" ") {
                jsonString = String(jsonString.dropFirst(1))
            }
            if jsonString.trimmingCharacters(in: .whitespaces) == "[DONE]" {
                continue
            }

            guard let jsonData = jsonString.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                  let type = event["type"] as? String
            else {
                continue
            }

            switch type {
            case "response.output_text.delta":
                if let delta = event["delta"] as? String {
                    if !didLogFirstContent, !delta.isEmpty {
                        didLogFirstContent = true
                        self.benchmark(config, "first_content")
                    }
                    contentBuffer.append(delta)
                    config.onContentChunk?(delta)
                }
            case "response.output_item.added", "response.output_item.done":
                guard let item = event["item"] as? [String: Any],
                      item["type"] as? String == "function_call"
                else { continue }
                let index = event["output_index"] as? Int ?? 0
                var call = toolCallsByIndex[index] ?? ToolCallAccumulator()
                call.id = item["id"] as? String ?? call.id
                call.callID = item["call_id"] as? String ?? call.callID
                call.name = item["name"] as? String ?? call.name
                if let arguments = item["arguments"] as? String, !arguments.isEmpty {
                    call.arguments = arguments
                }
                toolCallsByIndex[index] = call
                if let name = call.name {
                    config.onToolCallStart?(name)
                }
            case "response.function_call_arguments.delta":
                let index = event["output_index"] as? Int ?? 0
                toolCallsByIndex[index, default: ToolCallAccumulator()].arguments += event["delta"] as? String ?? ""
            case "response.function_call_arguments.done":
                let index = event["output_index"] as? Int ?? 0
                var call = toolCallsByIndex[index] ?? ToolCallAccumulator()
                call.id = event["item_id"] as? String ?? call.id
                call.callID = event["call_id"] as? String ?? call.callID
                call.name = event["name"] as? String ?? call.name
                call.arguments = event["arguments"] as? String ?? call.arguments
                if let item = event["item"] as? [String: Any] {
                    call.id = item["id"] as? String ?? call.id
                    call.callID = item["call_id"] as? String ?? call.callID
                    call.name = item["name"] as? String ?? call.name
                    call.arguments = item["arguments"] as? String ?? call.arguments
                }
                toolCallsByIndex[index] = call
            case "error", "response.failed":
                // As in a chat stream, a failure after HTTP 200 is not a shorter answer. A failed response also
                // repeats the instructions and the text so far, so only its error may reach the message and the log.
                let failure = type == "error" ? event : (event["response"] as? [String: Any])?["error"] as? [String: Any] ?? [:]
                let body = (try? JSONSerialization.data(withJSONObject: failure)) ?? Data()
                throw LLMError.httpError(502, self.safeHTTPErrorBody(Data(body.prefix(Self.maximumHTTPErrorBytes)), request: request))
            default:
                continue
            }
        }

        let toolCalls = ToolCallAccumulator.toolCalls(from: toolCallsByIndex)

        let parsed = Response(
            thinking: nil,
            content: contentBuffer.joined().trimmingCharacters(in: .whitespacesAndNewlines),
            toolCalls: toolCalls
        )
        self.benchmark(config, "response_decoded")
        return parsed
    }

    private func processStreaming(request: URLRequest, config: Config, session: URLSession) async throws -> Response {
        DebugLogger.shared.debug("LLMClient: Starting streaming request to \(request.url?.absoluteString ?? "unknown")", source: "LLMClient")

        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        self.benchmark(config, "response_headers")

        // Check for HTTP errors
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            let body = try await self.boundedHTTPErrorBody(bytes)
            throw self.httpFailure(status: http.statusCode, body: body, request: request)
        }

        // Create the appropriate parser for this model
        var parser = ThinkingParserFactory.createParser(for: config.model)

        // Streaming state
        var state = ThinkingParserState.initial
        var thinkingBuffer: [String] = []
        var contentBuffer: [String] = []
        var tagDetectionBuffer = ""
        var usesSeparateReasoningFields = false
        var didLogFirstContent = false

        // Tool call accumulation, keyed by the stream's `index` so parallel calls stay separate
        var toolCallsByIndex: [Int: ToolCallAccumulator] = [:]
        let nativeOllama = OllamaChatAdapter.supports(config.baseURL)
        var nativeCompleted = false
        var nativeToolCalls: [ToolCall] = []

        // Process SSE lines
        for try await rawLine in bytes.lines {
            try Task.checkCancellation()
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if !nativeOllama, !line.hasPrefix("data:") { continue }
            var jsonString = nativeOllama ? line : String(line.dropFirst(5))
            if jsonString.hasPrefix(" ") { jsonString = String(jsonString.dropFirst(1)) }

            if jsonString.trimmingCharacters(in: .whitespaces) == "[DONE]" {
                continue
            }

            guard let jsonData = jsonString.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
            else {
                if nativeOllama { throw LLMError.invalidResponse }
                continue
            }
            let delta: [String: Any]
            if nativeOllama {
                guard !nativeCompleted else { throw LLMError.invalidResponse }
                nativeCompleted = json["done"] as? Bool == true
                if nativeCompleted {
                    self.benchmark(config, "native_timing \(OllamaChatAdapter.timingDiagnostics(json))")
                }
                delta = try OllamaChatAdapter.message(json, completed: nativeCompleted)
                let calls = self.parseMessageResponse(delta).toolCalls
                for call in calls { config.onToolCallStart?(call.name) }
                nativeToolCalls += calls
            } else {
                // An error frame after HTTP 200 (rate limit, overload) is a failure, not an empty reply.
                if let failure = json["error"], !(failure is NSNull) {
                    let code = ((failure as? [String: Any])?["code"] as? Int).flatMap { (400...599).contains($0) ? $0 : nil } ?? 502
                    throw LLMError.httpError(code, self.safeHTTPErrorBody(Data(jsonData.prefix(Self.maximumHTTPErrorBytes)), request: request))
                }
                guard let choices = json["choices"] as? [[String: Any]],
                      let value = choices.first?["delta"] as? [String: Any] else { continue }
                delta = value
            }

            // Preserve bounded raw diagnostics without re-serializing every token.
            if CloudTextProvider.descriptor(forEndpoint: config.baseURL) == nil,
               thinkingBuffer.count + contentBuffer.count < 8 || delta["tool_calls"] != nil {
                let rawDelta = jsonString
                DebugLogger.shared.logLazy(level: .debug, source: "LLMClient") {
                    "LLMClient: Full Delta: \(rawDelta)"
                }
            }

            // Handle separate reasoning fields (OpenAI 'reasoning', 'reasoning_content', DeepSeek, etc.)
            let reasoningField = delta["reasoning_content"] as? String ??
                delta["reasoning"] as? String ??
                delta["thought"] as? String ??
                delta["thinking"] as? String

            if let reasoning = reasoningField {
                usesSeparateReasoningFields = true
                if state == .initial {
                    state = .inThinking
                    config.onThinkingStart?()
                }
                thinkingBuffer.append(reasoning)
                config.onThinkingChunk?(reasoning)
            }

            // Handle content with potential <think> tags
            if let content = delta["content"] as? String {
                if usesSeparateReasoningFields {
                    if state == .inThinking {
                        state = .inContent
                        config.onThinkingEnd?()
                    }
                    if !didLogFirstContent, !content.isEmpty {
                        didLogFirstContent = true
                        self.benchmark(config, "first_content")
                    }
                    contentBuffer.append(content)
                    config.onContentChunk?(content)
                } else {
                    // If we were in thinking mode via a separate field (not tag-based),
                    // receiving "content" usually means the thinking phase is over.
                    if state == .inThinking && reasoningField == nil && tagDetectionBuffer.isEmpty {
                        // This is a subtle heuristic: if we were thinking, didn't just get a reasoning field chunk,
                        // and have no partial tags buffered, we should check if this content chunk
                        // is the start of the final answer.
                        // For safety with tag-based parsers, we let the parser decide unless it's a known separate-field model.
                    }

                    // Debug: Log first few chunks and any chunk containing think tags
                    let containsThinkTag = content.contains("<think") || content.contains("</think") || content.contains("<thinking") || content.contains("</thinking")
                    if thinkingBuffer.count + contentBuffer.count < 8 || containsThinkTag {
                        let escaped = content.replacingOccurrences(of: "\n", with: "\\n")
                        let marker = containsThinkTag ? " [HAS THINK TAG!]" : ""
                        DebugLogger.shared.debug("LLMClient: Chunk '\(escaped)'\(marker)", source: "LLMClient")
                    }

                    let previousState = state
                    let (newState, thinkChunk, contentChunk) = parser.processChunk(
                        content,
                        currentState: state,
                        tagBuffer: &tagDetectionBuffer
                    )

                    // Handle state transitions for callbacks
                    if previousState != .inThinking && newState == .inThinking {
                        DebugLogger.shared.debug("LLMClient: State transition → inThinking", source: "LLMClient")
                        config.onThinkingStart?()
                    }
                    if previousState == .inThinking && newState == .inContent {
                        DebugLogger.shared.debug("LLMClient: State transition → inContent", source: "LLMClient")
                        config.onThinkingEnd?()
                    }
                    state = newState

                    // Accumulate and callback
                    if !thinkChunk.isEmpty {
                        thinkingBuffer.append(thinkChunk)
                        config.onThinkingChunk?(thinkChunk)
                    }
                    if !contentChunk.isEmpty {
                        if !didLogFirstContent {
                            didLogFirstContent = true
                            self.benchmark(config, "first_content")
                        }
                        contentBuffer.append(contentChunk)
                        config.onContentChunk?(contentChunk)
                    }
                }
            }

            // Handle tool calls (streamed in parts)
            if !nativeOllama, let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                for tc in toolCalls {
                    let index: Int
                    if let streamIndex = tc["index"] as? Int {
                        index = streamIndex
                    } else if let id = tc["id"] as? String {
                        // Without `index`, the id identifies the call; an unseen id starts a new one.
                        index = toolCallsByIndex.first(where: { $0.value.id == id })?.key
                            ?? (toolCallsByIndex.keys.max() ?? -1) + 1
                    } else {
                        index = toolCallsByIndex.keys.max() ?? 0
                    }
                    if let id = tc["id"] as? String {
                        toolCallsByIndex[index, default: ToolCallAccumulator()].id = id
                    }
                    guard let function = tc["function"] as? [String: Any] else { continue }
                    if let name = function["name"] as? String, !name.isEmpty, toolCallsByIndex[index]?.name == nil {
                        toolCallsByIndex[index, default: ToolCallAccumulator()].name = name
                        config.onToolCallStart?(name)
                    }
                    // Append in place; copying the accumulator out would copy the whole string per chunk.
                    if let args = function["arguments"] as? String {
                        toolCallsByIndex[index, default: ToolCallAccumulator()].arguments += args
                    }
                }
            }
        }
        try Task.checkCancellation()
        if nativeOllama, !nativeCompleted { throw LLMError.invalidResponse }

        // Finalize - flush any remaining content in tagDetectionBuffer
        if !tagDetectionBuffer.isEmpty {
            // Anything left in the buffer should go to the appropriate place
            if state == .inThinking {
                thinkingBuffer.append(tagDetectionBuffer)
                config.onThinkingChunk?(tagDetectionBuffer)
                DebugLogger.shared.debug("LLMClient: Flushing remaining tagBuffer to thinking (\(tagDetectionBuffer.count) chars)", source: "LLMClient")
            } else {
                contentBuffer.append(tagDetectionBuffer)
                config.onContentChunk?(tagDetectionBuffer)
                DebugLogger.shared.debug("LLMClient: Flushing remaining tagBuffer to content (\(tagDetectionBuffer.count) chars)", source: "LLMClient")
            }
        }

        // Use parser's finalize to get final clean thinking and content
        let (thinkingText, contentText) = parser.finalize(thinkingBuffer: thinkingBuffer, contentBuffer: contentBuffer, finalState: state)

        DebugLogger.shared.debug("LLMClient: Streaming complete. Thinking: \(thinkingText.count) chars, Content: \(contentText.count) chars", source: "LLMClient")

        let parsedToolCalls = nativeToolCalls + ToolCallAccumulator.toolCalls(from: toolCallsByIndex)
        if !parsedToolCalls.isEmpty {
            DebugLogger.shared.debug("LLMClient: Parsed \(parsedToolCalls.count) tool call(s)", source: "LLMClient")
        }

        DebugLogger.shared.debug(
            "LLMClient: Returning response. Content length: \(contentText.count), Has thinking: \(thinkingText.isEmpty ? "No" : "Yes (\(thinkingText.count) chars)")",
            source: "LLMClient"
        )

        let parsed = Response(
            thinking: thinkingText.isEmpty ? nil : thinkingText,
            content: contentText,
            toolCalls: parsedToolCalls
        )
        self.benchmark(config, "response_decoded")
        return parsed
    }

    // MARK: - Parse Non-Streaming Message

    private func parseResponsesResponse(_ json: [String: Any]) throws -> Response {
        guard let output = json["output"] as? [[String: Any]] else {
            throw LLMError.invalidResponse
        }

        var contentParts: [String] = []
        var parsedToolCalls: [ToolCall] = []

        for item in output {
            switch item["type"] as? String {
            case "message":
                guard let content = item["content"] as? [[String: Any]] else { continue }
                for part in content {
                    if part["type"] as? String == "output_text",
                       let text = part["text"] as? String
                    {
                        contentParts.append(text)
                    }
                }
            case "function_call":
                guard let name = item["name"] as? String,
                      let argsString = item["arguments"] as? String,
                      let argsData = argsString.data(using: .utf8),
                      let args = try? JSONSerialization.jsonObject(with: argsData) as? [String: Any]
                else { continue }

                parsedToolCalls.append(
                    ToolCall(
                        id: item["call_id"] as? String ?? item["id"] as? String ?? "call_\(UUID().uuidString.prefix(8))",
                        name: name,
                        arguments: args
                    )
                )
            default:
                continue
            }
        }

        let rawContent = contentParts.joined()
        let (thinking, cleanedContent) = self.stripThinkingTags(rawContent)

        return Response(
            thinking: thinking.isEmpty ? nil : thinking,
            content: cleanedContent.isEmpty ? rawContent.trimmingCharacters(in: .whitespacesAndNewlines) : cleanedContent,
            toolCalls: parsedToolCalls
        )
    }

    private func parseMessageResponse(_ message: [String: Any]) -> Response {
        // Extract content
        let rawContent = message["content"] as? String ?? ""

        // Check for tool calls
        var parsedToolCalls: [ToolCall] = []
        if let toolCalls = message["tool_calls"] as? [[String: Any]] {
            parsedToolCalls = toolCalls.compactMap { tc -> ToolCall? in
                guard let function = tc["function"] as? [String: Any],
                      let name = function["name"] as? String,
                      let argsString = function["arguments"] as? String,
                      let argsData = argsString.data(using: .utf8),
                      let args = try? JSONSerialization.jsonObject(with: argsData) as? [String: Any]
                else {
                    return nil
                }
                let id = tc["id"] as? String ?? "call_\(UUID().uuidString.prefix(8))"
                return ToolCall(id: id, name: name, arguments: args)
            }
            // Empty tool calls are fine, no action needed
        }

        // Strip thinking tags and extract thinking content
        let (thinking, cleanedContent) = self.stripThinkingTags(rawContent)

        // Also check for multiple reasoning field variants
        let reasoningContent = message["reasoning_content"] as? String ??
            message["reasoning"] as? String ??
            message["thought"] as? String ??
            message["thinking"] as? String

        let finalThinking = [thinking, reasoningContent].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")

        return Response(
            thinking: finalThinking.isEmpty ? nil : finalThinking,
            content: cleanedContent.isEmpty ? rawContent : cleanedContent,
            toolCalls: parsedToolCalls
        )
    }

    // MARK: - Thinking Token Extraction

    /// Pattern matches both <think>...</think> and <thinking>...</thinking> including multiline
    private static let thinkingTagPattern = #"<think(?:ing)?>([\s\S]*?)</think(?:ing)?>"#

    /// Pattern for orphan closing tags with content before them (no opening tag)
    private static let orphanThinkingPattern = #"^([\s\S]*?)</think(?:ing)?>"#

    /// Strips thinking tags from text and returns (thinking, cleanedContent)
    func stripThinkingTags(_ text: String) -> (thinking: String, content: String) {
        var workingText = text
        var thinking = ""

        // Models that emit a proper <think>…</think> block may still leak a stray
        // </think> later in their answer. Detect up front whether an opening tag was
        // ever present so the orphan pass below is only applied to the no-opening-tag
        // case it is meant for (e.g. Nemotron's "thoughts</think>response").
        let hasOpeningThinkTag = text.range(of: "<think>") != nil
            || text.range(of: "<thinking>") != nil

        // First, handle proper <think>...</think> pairs
        if let regex = try? NSRegularExpression(pattern: Self.thinkingTagPattern, options: []) {
            let range = NSRange(workingText.startIndex..., in: workingText)
            let matches = regex.matches(in: workingText, options: [], range: range)

            for match in matches {
                if let thinkRange = Range(match.range(at: 1), in: workingText) {
                    thinking += String(workingText[thinkRange])
                }
            }

            workingText = regex.stringByReplacingMatches(in: workingText, options: [], range: range, withTemplate: "")
        }

        // Second, handle orphan closing tags (content before </think> without opening tag)
        // This handles cases like "We have a request...</think>Hello!" (Nemotron-style output
        // that begins with thinking and uses </think> as the separator, with no opening tag).
        // Skip this when an opening tag was present: there the thinking section was already
        // removed above, so any remaining </think> is stray markup and is stripped below
        // rather than reclassifying the preceding answer text as thinking (which dropped the
        // text between the real close and the stray close from the visible response).
        if !hasOpeningThinkTag,
           let orphanRegex = try? NSRegularExpression(pattern: Self.orphanThinkingPattern, options: [])
        {
            let range = NSRange(workingText.startIndex..., in: workingText)
            let matches = orphanRegex.matches(in: workingText, options: [], range: range)

            for match in matches {
                if let thinkRange = Range(match.range(at: 1), in: workingText) {
                    thinking += String(workingText[thinkRange])
                }
            }

            workingText = orphanRegex.stringByReplacingMatches(in: workingText, options: [], range: range, withTemplate: "")
        }

        // Also remove any stray </think> or </thinking> tags that might remain
        workingText = workingText.replacingOccurrences(of: "</think>", with: "")
        workingText = workingText.replacingOccurrences(of: "</thinking>", with: "")
        workingText = workingText.replacingOccurrences(of: "<think>", with: "")
        workingText = workingText.replacingOccurrences(of: "<thinking>", with: "")

        let cleaned = workingText.trimmingCharacters(in: .whitespacesAndNewlines)

        return (thinking, cleaned)
    }

    // MARK: - Helper Methods

    /// Check if an error is retryable (transient network issues)
    private func isRetryableError(_ error: URLError) -> Bool {
        switch error.code {
        case .notConnectedToInternet,
             .timedOut,
             .networkConnectionLost,
             .cannotFindHost,
             .cannotConnectToHost,
             .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    /// Check if a URL is a local/private endpoint
    private func isLocalEndpoint(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString),
              let host = url.host else { return false }

        let hostLower = host.lowercased()

        // Localhost
        if hostLower == "localhost" || hostLower == "127.0.0.1" {
            return true
        }

        // 127.x.x.x
        if hostLower.hasPrefix("127.") {
            return true
        }

        // 10.x.x.x (Private Class A)
        if hostLower.hasPrefix("10.") {
            return true
        }

        // 192.168.x.x (Private Class C)
        if hostLower.hasPrefix("192.168.") {
            return true
        }

        // 172.16.x.x - 172.31.x.x (Private Class B)
        if hostLower.hasPrefix("172.") {
            let components = hostLower.split(separator: ".")
            if components.count >= 2,
               let secondOctet = Int(components[1]),
               secondOctet >= 16 && secondOctet <= 31
            {
                return true
            }
        }

        return false
    }

    // MARK: - Logging Helpers

    private func benchmark(_ config: Config, _ message: @autoclosure () -> String) {
        guard DebugLogger.diagnosticsEnabled, let id = config.benchmarkID else { return }
        DebugLogger.shared.benchmark(
            "LLM_BENCH",
            message: "id=\(id) \(message())",
            source: "LLMBenchmark"
        )
    }
}
