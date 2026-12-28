import CoreFoundation
import Foundation

/// Direct typed batch ingestion avoids SDK autocapture, session replay and
/// automatic device/person properties. Redirects never receive a batch/token.
nonisolated enum AnalyticsUploadTransport {
    private static let approvedPropertyKeys: Set<String> = {
        var keys: Set<String> = [
            "distinct_id", "platform", "$os", "app_version", "ram_gb", "chip", "schema_version",
            "activity_date", "summary_date", "usage_date", "dictation_count", "command_count", "edit_count", "meeting_count",
            "live_meeting_count",
            "role", "mode", "provider", "model", "use_count", "flow_id", "origin", "step", "outcome",
            "duration_bucket", "attempt_count_bucket", "start_method", "failure_stage", "download_id", "source", "duration_seconds",
            "latency_date", "delivery_path", "request_count", "request_total_ms", "request_average_ms", "request_min_ms", "request_max_ms",
            "ready_count", "ready_total_ms", "ready_average_ms", "ready_min_ms", "ready_max_ms",
            "toggle_stop_to_dispatch_count", "toggle_stop_to_dispatch_total_ms", "toggle_stop_to_dispatch_average_ms",
            "toggle_stop_to_dispatch_min_ms", "toggle_stop_to_dispatch_max_ms",
            "performance_date", "measured_app_version", "measured_os_version", "histogram_schema_version",
            "year_review_available", "year_review_plays", "year_review_plays_home", "year_review_plays_stats",
            "year_review_plays_notification", "year_review_plays_popup", "year_review_finishes", "year_review_closed_on",
            "year_review_share_opens", "year_review_shared_slides",
        ]
        for prefix in ["asr", "fluid_intelligence", "pico_tps", "mini_tps"] {
            for suffix in ["sample_count", "p50_bucket", "p95_bucket"] { keys.insert("\(prefix)_\(suffix)") }
        }
        return keys
    }()
    /// The only event that carries free text: the message a person wrote and chose to send.
    static let feedbackPropertyKeys: Set<String> = [
        "distinct_id", "platform", "$os", "app_version", "feedback_category", "feedback_text",
    ]
    /// PostHog API survey fields of a Feedback form message and of the in-app surveys.
    static let surveyPropertyKeys: Set<String> = [
        "$survey_id", "$survey_response", "$survey_response_1", "$survey_response_2", "$survey_submission_id", "$survey_completed",
    ]
    static let redirectPolicy = RedirectRefusal()
    static let session = Self.makeSession()

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration, delegate: self.redirectPolicy, delegateQueue: nil)
    }

    static func request(items: [AnalyticsOutboxItem], config: AnalyticsConfig) throws -> URLRequest {
        try self.batchRequest(items: items, config: config).request
    }

    /// The request together with the number of rows it carries, so `send` can skip an
    /// empty batch without parsing the body it just built.
    private static func batchRequest(items: [AnalyticsOutboxItem],
                                     config: AnalyticsConfig) throws -> (request: URLRequest, deliverable: Int) {
        guard let url = config.batchURL else { throw URLError(.badURL) }
        // A malformed row or an event that is no longer approved can never be delivered.
        // It is left out rather than failing the batch, so it cannot hold back valid rows;
        // acknowledging the batch then removes it from the outbox.
        let batch = items.compactMap { item -> Any? in
            guard let stored = try? item.eventForUpload(),
                  let name = stored["event"] as? String, let eventType = AnalyticsEvent(rawValue: name),
                  let storedProperties = stored["properties"] as? [String: Any]
            else { return nil }
            var properties: [String: Any]
            if eventType.isTechnicalReport {
                guard let reviewed = eventType.technicalProperties(storedProperties),
                      let uuid = stored["uuid"] as? String, uuid == item.id, UUID(uuidString: uuid) != nil,
                      let timestamp = stored["timestamp"] as? String, timestamp.count == 20,
                      ISO8601DateFormatter().date(from: timestamp) != nil else { return nil }
                properties = reviewed
            } else if eventType.isInstallationEvent {
                guard let id = storedProperties["distinct_id"] as? String, UUID(uuidString: id) != nil,
                      let guest = storedProperties["is_guest"] as? NSNumber,
                      CFGetTypeID(guest) == CFBooleanGetTypeID()
                else { return nil }
                properties = storedProperties.filter {
                    ["distinct_id", "is_guest", "platform", "$os", "app_version", "schema_version"].contains($0.key)
                }
            } else if eventType == .feedbackSubmitted {
                properties = storedProperties.filter { self.feedbackPropertyKeys.contains($0.key) }
            } else if eventType == .surveySent {
                let keys = self.feedbackPropertyKeys.union(self.surveyPropertyKeys)
                properties = storedProperties.filter { keys.contains($0.key) }
            } else {
                properties = storedProperties.filter { self.approvedPropertyKeys.contains($0.key) }
            }
            // Also sanitize older outbox payloads created before this policy.
            properties.removeValue(forKey: "$set")
            properties["$process_person_profile"] = false
            properties["$geoip_disable"] = true
            properties["$ip"] = ""
            properties["app_bundle_id"] = Bundle.main.bundleIdentifier ?? "unknown"
            properties["app_product"] = "desktop_voice"
            if let provider = properties["provider"] as? String, let model = properties["model"] as? String {
                let descriptor = AnalyticsModelDescriptor(provider: provider, model: model)
                properties["provider"] = descriptor.provider
                properties["model"] = descriptor.model
            }
            var event: [String: Any] = ["event": name, "properties": properties]
            for key in ["uuid", "timestamp"] { event[key] = stored[key] }
            return event
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["api_key": config.postHogApiKey, "batch": batch])
        return (request, batch.count)
    }

    /// `isStillAllowed` is asked last, so a report switched off meanwhile sends nothing.
    static func send(
        items: [AnalyticsOutboxItem],
        config: AnalyticsConfig,
        session: URLSession = Self.session,
        isStillAllowed: @Sendable () -> Bool = { true }
    ) async throws -> Int {
        let (request, deliverable) = try self.batchRequest(items: items, config: config)
        // Nothing deliverable: report the batch handled without a request, so the outbox
        // drops those rows instead of retrying them forever.
        guard deliverable > 0 else { return 204 }
        try Task.checkCancellation()
        guard isStillAllowed() else { throw CancellationError() }
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return http.statusCode
    }
}
