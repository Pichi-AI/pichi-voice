@testable import FluidVoice_Debug
import Foundation
import SQLite3
import XCTest

final class AnalyticsDatabaseTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        self.temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FluidVoiceAnalyticsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.temporaryDirectory)
    }

    func testBetaPerformanceCollectionUsesInstalledVersion() {
        XCTAssertTrue(AnalyticsBuildPolicy.automaticallyCollectsDictationPerformance(appVersion: "1.6.10-beta.1"))
        XCTAssertTrue(AnalyticsBuildPolicy.automaticallyCollectsDictationPerformance(appVersion: "2.0-BETA"))
        XCTAssertFalse(AnalyticsBuildPolicy.automaticallyCollectsDictationPerformance(appVersion: "1.6.10"))
        XCTAssertFalse(AnalyticsBuildPolicy.automaticallyCollectsDictationPerformance(appVersion: "unknown"))
    }

    func testDictationSummaryIsOneStableLineAndNamesSlowestStage() {
        let line = DictationPerformanceLogSummary.line(
            asrMilliseconds: 52,
            aiMilliseconds: 150,
            readyMilliseconds: 225,
            outcome: "success"
        )

        XCTAssertEqual(
            line,
            "DICTATION_SUMMARY asrMs=52 aiMs=150 appOverheadMs=23 readyMs=225 " +
                "slowest=ai outcome=success"
        )
        XCTAssertFalse(line.contains("\n"))
    }

    func testBetaPerformanceIsAggregatedIntoOneDailyDistribution() throws {
        let database = try self.makeDatabase()
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600)
        let secondDay = firstDay.addingTimeInterval(24 * 60 * 60)

        try database.recordDictationPerformance(
            asrMilliseconds: 20,
            fluidIntelligenceMilliseconds: 100,
            measuredAppVersion: "1.6.10-beta.1",
            at: firstDay
        )
        try database.recordDictationPerformance(
            asrMilliseconds: 60,
            fluidIntelligenceMilliseconds: 900,
            measuredAppVersion: "1.6.10-beta.1",
            at: firstDay.addingTimeInterval(60)
        )
        try database.recordDictationPerformance(
            asrMilliseconds: 1600,
            fluidIntelligenceMilliseconds: nil,
            measuredAppVersion: "1.6.10-beta.1",
            at: firstDay.addingTimeInterval(120)
        )
        try database.finalizeDays(before: secondDay)

        let events = try self.events(in: database).filter {
            $0.name == AnalyticsEvent.dictationPerformanceDailySummary.rawValue
        }
        let summary = try XCTUnwrap(events.first)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(summary.properties["measured_app_version"] as? String, "1.6.10-beta.1")
        XCTAssertEqual(summary.properties["measured_os_version"] as? String, "macOS 15.6.1")
        XCTAssertEqual(summary.properties["asr_sample_count"] as? Int, 3)
        XCTAssertEqual(summary.properties["asr_p50_bucket"] as? String, "75")
        XCTAssertEqual(summary.properties["asr_p95_bucket"] as? String, "2000")
        XCTAssertEqual(summary.properties["fluid_intelligence_sample_count"] as? Int, 2)
        XCTAssertEqual(summary.properties["fluid_intelligence_p50_bucket"] as? String, "100")
        XCTAssertEqual(summary.properties["fluid_intelligence_p95_bucket"] as? String, "1000")
        XCTAssertNil(summary.properties["asr_average_ms"])
        XCTAssertNil(summary.properties["asr_max_ms"])
        XCTAssertNil(summary.properties["fluid_intelligence_average_ms"])
        XCTAssertNil(summary.properties["fluid_intelligence_max_ms"])
        XCTAssertNil(summary.properties["os_version"])
        XCTAssertNil(summary.properties["transcript"])
        XCTAssertNil(summary.properties["window_title"])
    }

    func testBetaPerformanceAggregatesTPSByFluidModelWithoutRawDictationData() throws {
        let database = try self.makeDatabase()
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600)
        let secondDay = firstDay.addingTimeInterval(24 * 60 * 60)

        for tps in [145.0, 201.0, 254.0] {
            try database.recordDictationPerformance(
                fluidModel: .mini,
                tokensPerSecond: tps,
                measuredAppVersion: "1.6.10-beta.7",
                at: firstDay
            )
        }
        try database.recordDictationPerformance(
            fluidModel: .pico,
            tokensPerSecond: 317,
            measuredAppVersion: "1.6.10-beta.7",
            at: firstDay
        )
        try database.finalizeDays(before: secondDay)

        let summary = try XCTUnwrap(
            try self.events(in: database).first {
                $0.name == AnalyticsEvent.dictationPerformanceDailySummary.rawValue
            }
        )
        XCTAssertEqual(summary.properties["histogram_schema_version"] as? Int, 2)
        XCTAssertEqual(summary.properties["mini_tps_sample_count"] as? Int, 3)
        XCTAssertEqual(summary.properties["mini_tps_p50_bucket"] as? String, "300")
        XCTAssertEqual(summary.properties["mini_tps_p95_bucket"] as? String, "300")
        XCTAssertEqual(summary.properties["pico_tps_sample_count"] as? Int, 1)
        XCTAssertEqual(summary.properties["pico_tps_p50_bucket"] as? String, "500")
        XCTAssertNil(summary.properties["transcript"])
        XCTAssertNil(summary.properties["output_tokens"])
        XCTAssertNil(summary.properties["generation_seconds"])
    }

    func testBetaPerformanceRejectsUnknownModelsAndInvalidTPS() throws {
        XCTAssertNil(AnalyticsFluidIntelligenceModel(modelID: "custom-model"))

        let database = try self.makeDatabase()
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600)
        let secondDay = firstDay.addingTimeInterval(24 * 60 * 60)
        try database.recordDictationPerformance(
            fluidModel: .mini,
            tokensPerSecond: .nan,
            measuredAppVersion: "1.6.10-beta.7",
            at: firstDay
        )
        try database.finalizeDays(before: secondDay)

        XCTAssertTrue(try self.events(in: database).isEmpty)
    }

    func testDetailedOptOutPreservesAutomaticBetaPerformanceSummary() throws {
        let database = try self.makeDatabase()
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600)
        let secondDay = firstDay.addingTimeInterval(24 * 60 * 60)

        try database.recordDictationPerformance(
            asrMilliseconds: 75,
            fluidIntelligenceMilliseconds: 200,
            measuredAppVersion: "1.6.10-beta.1",
            at: firstDay
        )
        try database.purgeDetailedAnalytics()
        try database.finalizeDays(before: secondDay)

        let names = try self.events(in: database).map(\.name)
        XCTAssertEqual(names, [AnalyticsEvent.dictationPerformanceDailySummary.rawValue])
    }

    func testDetailedOptOutClearsInsertionAggregatesWithoutRemovingBetaPerformance() throws {
        let database = try self.makeDatabase()
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600)
        let secondDay = firstDay.addingTimeInterval(24 * 60 * 60)

        // Keep both an already queued summary and an unfinished day's aggregates.
        for day in [firstDay, secondDay] {
            try database.recordDictationPerformance(
                asrMilliseconds: 75,
                fluidIntelligenceMilliseconds: 200,
                measuredAppVersion: "1.6.10-beta.1",
                at: day
            )
            try database.recordInsertionLatency(
                path: .clipboard,
                outcome: .dispatched,
                requestMilliseconds: 80,
                readyMilliseconds: 90,
                toggleStopMilliseconds: 100,
                at: day
            )
        }

        try database.purgeDetailedAnalytics()

        let remainingNames = try self.events(in: database).map(\.name)
        XCTAssertEqual(remainingNames, [AnalyticsEvent.dictationPerformanceDailySummary.rawValue])

        // A same-day opt-in must not resurrect either insertion or toggle-stop samples.
        try database.recordInsertionLatency(
            path: .clipboard,
            outcome: .dispatched,
            requestMilliseconds: 5,
            readyMilliseconds: nil,
            at: secondDay.addingTimeInterval(60)
        )
        try database.finalizeDays(before: secondDay.addingTimeInterval(24 * 60 * 60))

        let events = try self.events(in: database)
        let betaSummaries = events.filter { $0.name == AnalyticsEvent.dictationPerformanceDailySummary.rawValue }
        XCTAssertEqual(betaSummaries.count, 2)
        XCTAssertTrue(betaSummaries.allSatisfy { $0.properties["asr_sample_count"] as? Int == 1 })
        let insertionSummaries = events.filter { $0.name == AnalyticsEvent.insertionLatencyDailySummary.rawValue }
        XCTAssertEqual(insertionSummaries.count, 1)
        let insertion = try XCTUnwrap(insertionSummaries.first)
        XCTAssertEqual(insertion.properties["request_count"] as? Int, 1)
        XCTAssertEqual(insertion.properties["request_total_ms"] as? Int, 5)
        XCTAssertEqual(insertion.properties["ready_count"] as? Int, 0)
        XCTAssertNil(insertion.properties["toggle_stop_to_dispatch_count"])
        XCTAssertNil(insertion.properties["toggle_stop_to_dispatch_total_ms"])
    }

    func testPerformanceSummaryKeepsOSVersionFromMeasurementTime() throws {
        let databaseURL = self.temporaryDirectory.appendingPathComponent("analytics-os.sqlite3")
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600)
        let secondDay = firstDay.addingTimeInterval(24 * 60 * 60)

        do {
            let database = try self.makeDatabase(
                url: databaseURL,
                systemConfiguration: AnalyticsSystemConfiguration(
                    ramGB: 24,
                    chip: "Apple M3 Pro",
                    osVersion: "macOS 15.6.1"
                )
            )
            try database.recordDictationPerformance(
                asrMilliseconds: 75,
                fluidIntelligenceMilliseconds: 200,
                measuredAppVersion: "1.6.10-beta.1",
                at: firstDay
            )
        }

        let upgraded = try self.makeDatabase(
            url: databaseURL,
            systemConfiguration: AnalyticsSystemConfiguration(
                ramGB: 24,
                chip: "Apple M3 Pro",
                osVersion: "macOS 16.0"
            )
        )
        try upgraded.finalizeDays(before: secondDay)
        let summary = try XCTUnwrap(
            try self.events(in: upgraded).first {
                $0.name == AnalyticsEvent.dictationPerformanceDailySummary.rawValue
            }
        )
        XCTAssertEqual(summary.properties["measured_os_version"] as? String, "macOS 15.6.1")
    }

    func testActivityIsDeduplicatedAndUsageIsAggregatedByDay() throws {
        let database = try self.makeDatabase()
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 UTC
        let secondDay = firstDay.addingTimeInterval(24 * 60 * 60)
        let descriptor = AnalyticsModelDescriptor(provider: "Fluid Audio", model: "Parakeet TDT")

        try database.recordActivity(.app, at: firstDay)
        try database.recordActivity(.app, at: firstDay.addingTimeInterval(60))
        try database.recordUsage(mode: .dictation, transcriptionModel: descriptor, aiModel: nil, at: firstDay)
        try database.recordUsage(mode: .dictation, transcriptionModel: descriptor, aiModel: nil, at: firstDay)
        try database.finalizeDays(before: secondDay)

        let events = try self.events(in: database)
        XCTAssertEqual(events.filter { $0.name == AnalyticsEvent.activeUser.rawValue }.count, 1)

        let usage = try XCTUnwrap(events.first { $0.name == AnalyticsEvent.usageDailySummary.rawValue })
        XCTAssertEqual(usage.properties["dictation_count"] as? Int, 2)
        XCTAssertEqual(usage.properties["command_count"] as? Int, 0)
        XCTAssertEqual(usage.properties["ram_gb"] as? Int, 24)
        XCTAssertEqual(usage.properties["chip"] as? String, "Apple M3 Pro")

        XCTAssertNil(usage.properties["$set"])
        XCTAssertEqual(usage.properties["$process_person_profile"] as? Bool, false)
        XCTAssertEqual(usage.properties["$geoip_disable"] as? Bool, true)
        XCTAssertEqual(usage.properties["$ip"] as? String, "")

        let model = try XCTUnwrap(events.first { $0.name == AnalyticsEvent.modelUsageDailySummary.rawValue })
        XCTAssertEqual(model.properties["provider"] as? String, "fluid_audio")
        XCTAssertEqual(model.properties["model"] as? String, "parakeet_tdt")
        XCTAssertEqual(model.properties["use_count"] as? Int, 2)
    }

    func testLiveMeetingCounterMigratesOldUsageAndSurvivesUploadSanitization() throws {
        let url = self.temporaryDirectory.appendingPathComponent("legacy-analytics.sqlite3")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        let legacy = try XCTUnwrap(connection)
        let status = sqlite3_exec(legacy, """
            CREATE TABLE daily_usage (
                day TEXT PRIMARY KEY, dictation_count INTEGER NOT NULL DEFAULT 0,
                command_count INTEGER NOT NULL DEFAULT 0, edit_count INTEGER NOT NULL DEFAULT 0,
                meeting_count INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO daily_usage (day, dictation_count, meeting_count) VALUES ('2025-01-01', 3, 7);
            """, nil, nil, nil)
        sqlite3_close(legacy)
        XCTAssertEqual(status, SQLITE_OK)

        let day = Date(timeIntervalSince1970: 1_735_689_600)
        let followingDay = day.addingTimeInterval(86_400)
        let database = try self.makeDatabase(url: url)
        try database.recordUsage(mode: .liveMeeting, transcriptionModel: nil, aiModel: nil, at: day)
        try database.recordUsage(mode: .liveMeeting, transcriptionModel: nil, aiModel: nil, at: day)
        XCTAssertTrue(try self.events(in: database, at: day).isEmpty)

        // Reopening the migrated database must preserve both counters.
        let reopened = try self.makeDatabase(url: url)
        try reopened.finalizeDays(before: followingDay)
        let items = try reopened.readyOutbox(limit: 100, at: followingDay)
        XCTAssertEqual(items.count, 1)
        let request = try AnalyticsUploadTransport.request(
            items: items, config: AnalyticsConfig(postHogApiKey: "phc_fixture", postHogHost: "https://example.com")
        )
        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let batch = try XCTUnwrap(json["batch"] as? [[String: Any]])
        let event = try XCTUnwrap(batch.first)
        XCTAssertEqual(event["event"] as? String, AnalyticsEvent.usageDailySummary.rawValue)
        let properties = try XCTUnwrap(event["properties"] as? [String: Any])
        XCTAssertEqual(properties["usage_date"] as? String, "2025-01-01")
        XCTAssertEqual(properties["dictation_count"] as? Int, 3)
        XCTAssertEqual(properties["meeting_count"] as? Int, 7)
        XCTAssertEqual(properties["live_meeting_count"] as? Int, 2)
    }

    func testDetailedOptOutRemovesBothQueuedAndUnfinalizedLiveMeetingCounts() throws {
        let database = try self.makeDatabase()
        let day = Date(timeIntervalSince1970: 1_735_689_600)
        let followingDay = day.addingTimeInterval(86_400)
        try database.recordUsage(mode: .liveMeeting, transcriptionModel: nil, aiModel: nil, at: day)
        try database.recordUsage(mode: .liveMeeting, transcriptionModel: nil, aiModel: nil, at: followingDay)
        XCTAssertEqual(try self.events(in: database, at: followingDay).map(\.name),
                       [AnalyticsEvent.usageDailySummary.rawValue])

        try database.purgeDetailedAnalytics()
        try database.finalizeDays(before: followingDay.addingTimeInterval(86_400))
        XCTAssertTrue(try self.events(in: database).allSatisfy { $0.name == AnalyticsEvent.activeUser.rawValue })
        XCTAssertEqual(try self.events(in: database).count, 2)
    }

    func testInsertionLatencyIsAggregatedUntilTheDayIsFinalized() throws {
        let database = try self.makeDatabase()
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 UTC
        let secondDay = firstDay.addingTimeInterval(24 * 60 * 60)

        try database.recordInsertionLatency(
            path: .direct,
            outcome: .dispatched,
            requestMilliseconds: 10,
            readyMilliseconds: 40,
            at: firstDay
        )
        try database.recordInsertionLatency(
            path: .direct,
            outcome: .dispatched,
            requestMilliseconds: 20,
            readyMilliseconds: nil,
            at: firstDay.addingTimeInterval(60)
        )
        try database.recordInsertionLatency(
            path: .direct,
            outcome: .dispatched,
            requestMilliseconds: 35,
            readyMilliseconds: 70,
            at: firstDay.addingTimeInterval(120)
        )

        XCTAssertTrue(try self.events(in: database).isEmpty)

        try database.finalizeDays(before: secondDay)
        let summary = try XCTUnwrap(
            try self.events(in: database).first {
                $0.name == AnalyticsEvent.insertionLatencyDailySummary.rawValue
            }
        )
        XCTAssertEqual(summary.properties["latency_date"] as? String, "2025-01-01")
        XCTAssertEqual(summary.properties["delivery_path"] as? String, "direct")
        XCTAssertEqual(summary.properties["outcome"] as? String, "dispatched")
        XCTAssertEqual(summary.properties["request_count"] as? Int, 3)
        XCTAssertEqual(summary.properties["request_total_ms"] as? Int, 65)
        XCTAssertEqual(summary.properties["request_average_ms"] as? Double, 21.7)
        XCTAssertEqual(summary.properties["request_min_ms"] as? Int, 10)
        XCTAssertEqual(summary.properties["request_max_ms"] as? Int, 35)
        XCTAssertEqual(summary.properties["ready_count"] as? Int, 2)
        XCTAssertEqual(summary.properties["ready_total_ms"] as? Int, 110)
        XCTAssertEqual(summary.properties["ready_average_ms"] as? Double, 55)
        XCTAssertEqual(summary.properties["ready_min_ms"] as? Int, 40)
        XCTAssertEqual(summary.properties["ready_max_ms"] as? Int, 70)

        try database.finalizeDays(before: secondDay.addingTimeInterval(60))
        let summaries = try self.events(in: database).filter {
            $0.name == AnalyticsEvent.insertionLatencyDailySummary.rawValue
        }
        XCTAssertEqual(summaries.count, 1)
    }

    func testInsertionLatencySeparatesPathsAndOutcomes() throws {
        let database = try self.makeDatabase()
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600)
        let secondDay = firstDay.addingTimeInterval(24 * 60 * 60)

        try database.recordInsertionLatency(
            path: .clipboard,
            outcome: .dispatched,
            requestMilliseconds: 5,
            readyMilliseconds: nil,
            at: firstDay
        )
        try database.recordInsertionLatency(
            path: .clipboardFallback,
            outcome: .pasteCommandFailed,
            requestMilliseconds: 12,
            readyMilliseconds: nil,
            at: firstDay
        )
        try database.recordInsertionLatency(
            path: .notAttempted,
            outcome: .accessibilityNotTrusted,
            requestMilliseconds: -4,
            readyMilliseconds: nil,
            at: firstDay
        )
        try database.finalizeDays(before: secondDay)

        let summaries = try self.events(in: database).filter {
            $0.name == AnalyticsEvent.insertionLatencyDailySummary.rawValue
        }
        XCTAssertEqual(summaries.count, 3)
        XCTAssertTrue(summaries.contains {
            $0.properties["delivery_path"] as? String == "clipboard" &&
                $0.properties["outcome"] as? String == "dispatched"
        })
        XCTAssertTrue(summaries.contains {
            $0.properties["delivery_path"] as? String == "clipboard_fallback" &&
                $0.properties["outcome"] as? String == "paste_command_failed"
        })
        let rejected = try XCTUnwrap(summaries.first {
            $0.properties["delivery_path"] as? String == "not_attempted"
        })
        XCTAssertEqual(rejected.properties["request_min_ms"] as? Int, 0)
        XCTAssertEqual(rejected.properties["ready_count"] as? Int, 0)
        XCTAssertNil(rejected.properties["ready_total_ms"])
        XCTAssertNil(rejected.properties["ready_average_ms"])
        XCTAssertNil(rejected.properties["ready_min_ms"])
        XCTAssertNil(rejected.properties["ready_max_ms"])
    }

    func testClipboardToggleLatencyAggregatesOnlySuccessfulClipboardDispatches() throws {
        let database = try self.makeDatabase()
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600)
        let secondDay = firstDay.addingTimeInterval(24 * 60 * 60)

        try database.recordInsertionLatency(
            path: .clipboard,
            outcome: .dispatched,
            requestMilliseconds: 4,
            readyMilliseconds: 12,
            toggleStopMilliseconds: 100,
            at: firstDay
        )
        try database.recordInsertionLatency(
            path: .clipboard,
            outcome: .dispatched,
            requestMilliseconds: 5,
            readyMilliseconds: 15,
            toggleStopMilliseconds: 250,
            at: firstDay
        )
        try database.recordInsertionLatency(
            path: .clipboardFallback,
            outcome: .dispatched,
            requestMilliseconds: 7,
            readyMilliseconds: 18,
            toggleStopMilliseconds: 400,
            at: firstDay
        )
        try database.recordInsertionLatency(
            path: .direct,
            outcome: .dispatched,
            requestMilliseconds: 3,
            readyMilliseconds: 10,
            toggleStopMilliseconds: 500,
            at: firstDay
        )
        try database.recordInsertionLatency(
            path: .clipboard,
            outcome: .pasteCommandFailed,
            requestMilliseconds: 6,
            readyMilliseconds: 20,
            toggleStopMilliseconds: 600,
            at: firstDay
        )

        XCTAssertTrue(try self.events(in: database).isEmpty)
        try database.finalizeDays(before: secondDay)

        let summaries = try self.events(in: database).filter {
            $0.name == AnalyticsEvent.insertionLatencyDailySummary.rawValue &&
                $0.properties["outcome"] as? String == "dispatched" &&
                $0.properties["toggle_stop_to_dispatch_count"] != nil
        }
        XCTAssertEqual(summaries.count, 2)
        let clipboard = try XCTUnwrap(summaries.first {
            $0.properties["delivery_path"] as? String == "clipboard"
        })
        XCTAssertEqual(clipboard.properties["outcome"] as? String, "dispatched")
        XCTAssertEqual(clipboard.properties["toggle_stop_to_dispatch_count"] as? Int, 2)
        XCTAssertEqual(clipboard.properties["toggle_stop_to_dispatch_total_ms"] as? Int, 350)
        XCTAssertEqual(clipboard.properties["toggle_stop_to_dispatch_average_ms"] as? Double, 175)
        XCTAssertEqual(clipboard.properties["toggle_stop_to_dispatch_min_ms"] as? Int, 100)
        XCTAssertEqual(clipboard.properties["toggle_stop_to_dispatch_max_ms"] as? Int, 250)

        let fallback = try XCTUnwrap(summaries.first {
            $0.properties["delivery_path"] as? String == "clipboard_fallback"
        })
        XCTAssertEqual(fallback.properties["toggle_stop_to_dispatch_count"] as? Int, 1)
        XCTAssertEqual(fallback.properties["toggle_stop_to_dispatch_average_ms"] as? Double, 400)

        let failedClipboard = try XCTUnwrap(try self.events(in: database).first {
            $0.name == AnalyticsEvent.insertionLatencyDailySummary.rawValue &&
                $0.properties["delivery_path"] as? String == "clipboard" &&
                $0.properties["outcome"] as? String == "paste_command_failed"
        })
        XCTAssertNil(failedClipboard.properties["toggle_stop_to_dispatch_count"])
    }

    func testInsertionLatencySurvivesReopeningAndIsPurgedOnOptOut() throws {
        let databaseURL = self.temporaryDirectory.appendingPathComponent("analytics.sqlite3")
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600)
        let secondDay = firstDay.addingTimeInterval(24 * 60 * 60)

        do {
            let database = try self.makeDatabase(url: databaseURL)
            try database.recordInsertionLatency(
                path: .clipboard,
                outcome: .dispatched,
                requestMilliseconds: 8,
                readyMilliseconds: 18,
                toggleStopMilliseconds: 28,
                at: firstDay
            )
        }

        do {
            let reopened = try self.makeDatabase(url: databaseURL)
            try reopened.finalizeDays(before: secondDay)
            let summaries = try self.events(in: reopened).filter {
                $0.name == AnalyticsEvent.insertionLatencyDailySummary.rawValue
            }
            XCTAssertEqual(summaries.count, 1)
            XCTAssertEqual(summaries.first?.properties["toggle_stop_to_dispatch_count"] as? Int, 1)
            XCTAssertEqual(summaries.first?.properties["toggle_stop_to_dispatch_average_ms"] as? Double, 28)
        }

        let reopened = try self.makeDatabase(url: databaseURL)
        try reopened.recordInsertionLatency(
            path: .clipboard,
            outcome: .dispatched,
            requestMilliseconds: 4,
            readyMilliseconds: nil,
            toggleStopMilliseconds: 12,
            at: secondDay
        )
        try reopened.purgeAll()
        XCTAssertTrue(try self.events(in: reopened).isEmpty)
        try reopened.finalizeDays(before: secondDay.addingTimeInterval(24 * 60 * 60))
        XCTAssertTrue(try self.events(in: reopened).isEmpty)
    }

    func testAcknowledgementPurgesOutboxAndTruncatesWAL() throws {
        let databaseURL = self.temporaryDirectory.appendingPathComponent("analytics.sqlite3")
        let database = try self.makeDatabase(url: databaseURL)
        let flushDate = Date()
        try database.recordActivity(.app, at: flushDate.addingTimeInterval(-8 * 24 * 60 * 60))
        let items = try database.readyOutbox(limit: 50, at: flushDate)
        XCTAssertEqual(items.count, 1)

        try database.acknowledgeUploaded(ids: items.map(\.id), at: flushDate)

        XCTAssertTrue(try database.readyOutbox(limit: 50, at: flushDate).isEmpty)
        let walURL = URL(fileURLWithPath: databaseURL.path + "-wal")
        if FileManager.default.fileExists(atPath: walURL.path) {
            let attributes = try FileManager.default.attributesOfItem(atPath: walURL.path)
            XCTAssertEqual(attributes[.size] as? UInt64, 0)
        }
    }

    func testDailyActivityWaitsForWeekEndWhileDetailedEventsRemainReady() throws {
        let database = try self.makeDatabase()
        let monday = Date(timeIntervalSince1970: 1_736_121_600) // 2025-01-06 UTC
        let nextMonday = monday.addingTimeInterval(7 * 24 * 60 * 60)

        try database.recordOnboardingStarted(origin: .firstRun, at: monday)
        for dayOffset in 1..<7 {
            try database.recordActivity(.app, at: monday.addingTimeInterval(Double(dayOffset * 24 * 60 * 60)))
        }

        let duringWeek = try self.events(in: database, at: nextMonday.addingTimeInterval(-1))
        XCTAssertEqual(duringWeek.map(\.name), [AnalyticsEvent.onboardingStarted.rawValue])

        let afterWeek = try self.events(in: database, at: nextMonday)
        XCTAssertEqual(afterWeek.filter { $0.name == AnalyticsEvent.activeUser.rawValue }.count, 7)
        XCTAssertEqual(afterWeek.filter { $0.name == AnalyticsEvent.onboardingStarted.rawValue }.count, 1)
    }

    func testInterruptedDownloadIsRecoveredWithoutDuration() throws {
        let databaseURL = self.temporaryDirectory.appendingPathComponent("analytics.sqlite3")
        let id = UUID().uuidString.lowercased()
        let descriptor = AnalyticsModelDescriptor(provider: "whisper", model: "large")

        do {
            let database = try self.makeDatabase(url: databaseURL)
            try database.recordModelDownloadStarted(
                id: id,
                descriptor: descriptor,
                source: .settings,
                at: Date(timeIntervalSince1970: 100)
            )
        }

        let recovered = try self.makeDatabase(url: databaseURL)
        try recovered.recoverInterruptedModelDownloads(at: Date(timeIntervalSince1970: 200))
        let finish = try XCTUnwrap(
            try self.events(in: recovered).first { $0.name == AnalyticsEvent.modelDownloadFinished.rawValue }
        )
        XCTAssertEqual(finish.properties["outcome"] as? String, "interrupted")
        XCTAssertNil(finish.properties["duration_seconds"])
    }

    func testDownloadFinishBeforeStartStillProducesOneCompletePair() throws {
        let database = try self.makeDatabase()
        let id = UUID().uuidString.lowercased()
        let descriptor = AnalyticsModelDescriptor(provider: "whisper", model: "large")
        let finishedAt = Date(timeIntervalSince1970: 200)

        try database.recordModelDownloadFinished(
            id: id,
            descriptor: descriptor,
            source: .settings,
            outcome: .succeeded,
            duration: 25,
            at: finishedAt
        )
        try database.recordModelDownloadStarted(
            id: id,
            descriptor: descriptor,
            source: .settings,
            at: finishedAt.addingTimeInterval(1)
        )

        let events = try self.events(in: database)
        XCTAssertEqual(events.filter { $0.name == AnalyticsEvent.modelDownloadStarted.rawValue }.count, 1)
        XCTAssertEqual(events.filter { $0.name == AnalyticsEvent.modelDownloadFinished.rawValue }.count, 1)
        let finish = try XCTUnwrap(events.first { $0.name == AnalyticsEvent.modelDownloadFinished.rawValue })
        XCTAssertEqual(finish.properties["duration_seconds"] as? Double, 25)
    }

    func testOnboardingTryoutTerminalEventAggregatesAttemptsAndDimensions() throws {
        let database = try self.makeDatabase()
        let enteredAt = Date(timeIntervalSince1970: 100)

        try database.recordOnboardingStepViewed(.playground, origin: .firstRun, at: enteredAt)
        try database.recordOnboardingTryoutAttemptStarted(
            startMethod: .hotkey,
            origin: .firstRun,
            at: enteredAt.addingTimeInterval(5)
        )
        try database.recordOnboardingTryoutAttemptResult(
            outcome: .empty,
            failureStage: nil,
            origin: .firstRun,
            at: enteredAt.addingTimeInterval(20)
        )
        try database.recordOnboardingTryoutAttemptStarted(
            startMethod: .button,
            origin: .firstRun,
            at: enteredAt.addingTimeInterval(35)
        )
        try database.finishOnboardingTryout(
            outcome: .success,
            failureStage: .postProcessing,
            origin: .firstRun,
            at: enteredAt.addingTimeInterval(75)
        )
        try database.finishOnboardingTryout(
            outcome: .error,
            failureStage: .transcription,
            origin: .firstRun,
            at: enteredAt.addingTimeInterval(80)
        )

        let events = try self.events(in: database)
        let tryoutEvents = events.filter { $0.name == AnalyticsEvent.onboardingTryoutFinished.rawValue }
        let tryout = try XCTUnwrap(tryoutEvents.first)
        XCTAssertEqual(tryoutEvents.count, 1)
        XCTAssertEqual(tryout.properties["outcome"] as? String, "success")
        XCTAssertEqual(tryout.properties["attempt_count_bucket"] as? String, "2")
        XCTAssertEqual(tryout.properties["duration_bucket"] as? String, "30s_plus")
        XCTAssertEqual(tryout.properties["start_method"] as? String, "button")
        XCTAssertEqual(tryout.properties["failure_stage"] as? String, "post_processing")
        XCTAssertEqual(tryout.properties["$os"] as? String, "macOS")
        XCTAssertEqual(tryout.properties["ram_gb"] as? Int, 24)
        XCTAssertEqual(tryout.properties["chip"] as? String, "Apple M3 Pro")
    }

    func testOnboardingTryoutSkipBeforeAttemptOmitsAttemptProperties() throws {
        let database = try self.makeDatabase()
        let enteredAt = Date(timeIntervalSince1970: 100)

        try database.recordOnboardingStepViewed(.playground, origin: .firstRun, at: enteredAt)
        try database.skipOnboardingTryout(origin: .firstRun, at: enteredAt.addingTimeInterval(10))

        let tryout = try XCTUnwrap(
            try self.events(in: database).first { $0.name == AnalyticsEvent.onboardingTryoutFinished.rawValue }
        )
        XCTAssertEqual(tryout.properties["outcome"] as? String, "skipped_before_attempt")
        XCTAssertEqual(tryout.properties["duration_bucket"] as? String, "10s")
        XCTAssertNil(tryout.properties["attempt_count_bucket"])
        XCTAssertNil(tryout.properties["start_method"])
    }

    func testOnboardingTryoutDurationUsesGranularSubThirtySecondBuckets() throws {
        let cases: [(duration: TimeInterval, bucket: String)] = [
            (0, "500ms"),
            (0.5, "500ms"),
            (0.501, "1s"),
            (1, "1s"),
            (1.001, "1_5s"),
            (1.5, "1_5s"),
            (1.501, "2s"),
            (5.2, "5_5s"),
            (10, "10s"),
            (20.01, "20_5s"),
            (29.9, "30s"),
            (30, "30s_plus"),
            (75, "30s_plus"),
        ]

        for (index, testCase) in cases.enumerated() {
            let databaseURL = self.temporaryDirectory
                .appendingPathComponent("analytics-duration-\(index).sqlite3")
            let database = try self.makeDatabase(url: databaseURL)
            let enteredAt = Date(timeIntervalSince1970: 100)

            try database.recordOnboardingStepViewed(.playground, origin: .firstRun, at: enteredAt)
            try database.skipOnboardingTryout(
                origin: .firstRun,
                at: enteredAt.addingTimeInterval(testCase.duration)
            )

            let tryout = try XCTUnwrap(
                try self.events(in: database).first {
                    $0.name == AnalyticsEvent.onboardingTryoutFinished.rawValue
                }
            )
            XCTAssertEqual(tryout.properties["duration_bucket"] as? String, testCase.bucket)
        }
    }

    func testOnboardingTryoutSkipAfterFailureRetainsAttemptContext() throws {
        let database = try self.makeDatabase()
        let enteredAt = Date(timeIntervalSince1970: 100)

        try database.recordOnboardingStepViewed(.playground, origin: .firstRun, at: enteredAt)
        try database.recordOnboardingTryoutAttemptStarted(
            startMethod: .hotkey,
            origin: .firstRun,
            at: enteredAt.addingTimeInterval(5)
        )
        try database.recordOnboardingTryoutAttemptResult(
            outcome: .error,
            failureStage: .transcription,
            origin: .firstRun,
            at: enteredAt.addingTimeInterval(15)
        )
        try database.skipOnboardingTryout(origin: .firstRun, at: enteredAt.addingTimeInterval(40))

        let tryout = try XCTUnwrap(
            try self.events(in: database).first { $0.name == AnalyticsEvent.onboardingTryoutFinished.rawValue }
        )
        XCTAssertEqual(tryout.properties["outcome"] as? String, "skipped_after_attempt")
        XCTAssertEqual(tryout.properties["attempt_count_bucket"] as? String, "1")
        XCTAssertEqual(tryout.properties["duration_bucket"] as? String, "30s_plus")
        XCTAssertEqual(tryout.properties["start_method"] as? String, "hotkey")
        XCTAssertEqual(tryout.properties["failure_stage"] as? String, "transcription")
    }

    func testOnboardingTryoutAttemptStateSurvivesDatabaseReopen() throws {
        let databaseURL = self.temporaryDirectory.appendingPathComponent("analytics.sqlite3")
        let enteredAt = Date(timeIntervalSince1970: 100)

        do {
            let database = try self.makeDatabase(url: databaseURL)
            try database.recordOnboardingStepViewed(.playground, origin: .firstRun, at: enteredAt)
            try database.recordOnboardingTryoutAttemptStarted(
                startMethod: .hotkey,
                origin: .firstRun,
                at: enteredAt.addingTimeInterval(5)
            )
            try database.recordOnboardingTryoutAttemptResult(
                outcome: .empty,
                failureStage: nil,
                origin: .firstRun,
                at: enteredAt.addingTimeInterval(15)
            )
        }

        let reopened = try self.makeDatabase(url: databaseURL)
        try reopened.recordOnboardingTryoutAttemptStarted(
            startMethod: .hotkey,
            origin: .firstRun,
            at: enteredAt.addingTimeInterval(30)
        )
        try reopened.finishOnboardingTryout(
            outcome: .success,
            failureStage: nil,
            origin: .firstRun,
            at: enteredAt.addingTimeInterval(65)
        )

        let tryout = try XCTUnwrap(
            try self.events(in: reopened).first { $0.name == AnalyticsEvent.onboardingTryoutFinished.rawValue }
        )
        XCTAssertEqual(tryout.properties["attempt_count_bucket"] as? String, "2")
        XCTAssertEqual(tryout.properties["duration_bucket"] as? String, "30s_plus")
    }

    func testDetailedConsentGateRejectsWorkQueuedBeforeOptOut() {
        let gate = DetailedAnalyticsConsentGate()
        let queuedGeneration = gate.currentGeneration
        let currentGeneration = gate.advance()

        XCTAssertFalse(gate.accepts(queuedGeneration))
        XCTAssertTrue(gate.accepts(currentGeneration))
    }

    func testPrivateCustomProviderAndModelNamesNeverEnterTheOutbox() throws {
        let database = try self.makeDatabase()
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600)
        let secondDay = firstDay.addingTimeInterval(24 * 60 * 60)
        let descriptor = AnalyticsModelDescriptor(
            provider: "Customer Alice alice@example.com",
            model: "/Users/alice/private/customer-project.gguf"
        )
        try database.recordUsage(mode: .dictation, transcriptionModel: nil, aiModel: descriptor, at: firstDay)
        try database.finalizeDays(before: secondDay)
        let event = try XCTUnwrap(try self.events(in: database).first {
            $0.name == AnalyticsEvent.modelUsageDailySummary.rawValue
        })
        XCTAssertEqual(event.properties["provider"] as? String, "custom_provider")
        XCTAssertEqual(event.properties["model"] as? String, "custom_model")
        let serialized = try JSONSerialization.data(withJSONObject: event.properties)
        XCTAssertFalse(String(decoding: serialized, as: UTF8.self).contains("alice"))
        XCTAssertFalse(String(decoding: serialized, as: UTF8.self).contains("customer-project"))
    }

    func testUploadSanitizesOlderPayloadsAndRefusesUnconfiguredDestinations() throws {
        let payload: [String: Any] = [
            "event": AnalyticsEvent.modelUsageDailySummary.rawValue,
            "properties": ["provider": "Private client", "model": "/private/client.gguf", "use_count": 2,
                           "$set": ["name": "Alice"], "transcript": "Private words", "filename": "/private/audio.wav"],
        ]
        let item = AnalyticsOutboxItem(id: "synthetic", payload: try JSONSerialization.data(withJSONObject: payload))
        XCTAssertThrowsError(try AnalyticsUploadTransport.request(items: [item], config: AnalyticsConfig.from(info: [:])))
        let config = AnalyticsConfig.from(info: ["PICHI_POSTHOG_ENABLED": "YES", "PICHI_POSTHOG_PROJECT_TOKEN": "phc_testfixture", "PICHI_POSTHOG_HOST": "https://eu.i.posthog.com"])
        let request = try AnalyticsUploadTransport.request(items: [item], config: config)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let batch = try XCTUnwrap(body["batch"] as? [[String: Any]])
        let properties = try XCTUnwrap(batch.first?["properties"] as? [String: Any])
        XCTAssertNil(properties["$set"])
        XCTAssertNil(properties["transcript"])
        XCTAssertNil(properties["filename"])
        XCTAssertEqual(properties["$process_person_profile"] as? Bool, false)
        XCTAssertEqual(properties["$geoip_disable"] as? Bool, true)
        XCTAssertEqual(properties["provider"] as? String, "custom_provider")
        XCTAssertEqual(properties["model"] as? String, "custom_model")
        XCTAssertEqual(properties["use_count"] as? Int, 2)
        XCTAssertEqual(properties["app_product"] as? String, "desktop_voice")
    }

    func testPurgingDetailedAnalyticsPreservesOnlyDailyActivity() throws {
        let database = try self.makeDatabase()
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 UTC
        let secondDay = firstDay.addingTimeInterval(24 * 60 * 60)
        let descriptor = AnalyticsModelDescriptor(provider: "Fluid Audio", model: "Parakeet TDT")
        let downloadID = UUID().uuidString.lowercased()

        try database.recordActivity(.app, at: firstDay)
        try database.recordUsage(mode: .dictation, transcriptionModel: descriptor, aiModel: nil, at: firstDay)
        try database.recordOnboardingStarted(origin: .firstRun, at: firstDay)
        try database.recordOnboardingStepViewed(.welcome, origin: .firstRun, at: firstDay)
        try database.recordModelDownloadStarted(
            id: downloadID,
            descriptor: descriptor,
            source: .onboarding,
            at: firstDay
        )
        try database.finalizeDays(before: secondDay)

        try database.purgeDetailedAnalytics()

        var events = try self.events(in: database)
        XCTAssertEqual(events.map(\.name), [AnalyticsEvent.activeUser.rawValue])

        try database.recordActivity(.coreAction, at: firstDay.addingTimeInterval(60))
        try database.finalizeDays(before: secondDay.addingTimeInterval(24 * 60 * 60))

        events = try self.events(in: database)
        XCTAssertEqual(events.map(\.name), [AnalyticsEvent.activeUser.rawValue])
    }

    func testErrorReportIsReadyAtOnceAndQueuedOncePerDayForEachFailure() throws {
        let database = try self.makeDatabase()
        let monday = Date(timeIntervalSince1970: 1_736_121_600) // 2025-01-06 UTC
        let tuesday = monday.addingTimeInterval(24 * 60 * 60)
        let microphone = AnalyticsErrorCode(domain: "MeetingCaptureError", code: "microphoneUnavailable")
        let offline = AnalyticsErrorCode(domain: NSURLErrorDomain, code: "-1009")

        try database.recordError(area: .meetingStart, code: microphone, at: monday)
        try database.recordError(area: .meetingStart, code: microphone, at: monday.addingTimeInterval(60))
        try database.recordError(area: .meetingStop, code: microphone, at: monday.addingTimeInterval(120))
        try database.recordError(area: .meetingStart, code: offline, at: monday.addingTimeInterval(180))
        try database.recordError(area: .meetingStart, code: microphone, at: tuesday)

        let events = try self.events(in: database, at: tuesday.addingTimeInterval(1))
        XCTAssertEqual(events.map(\.name), Array(repeating: AnalyticsEvent.errorOccurred.rawValue, count: 4))
        XCTAssertEqual(events.map { $0.properties["area"] as? String },
                       ["meeting_start", "meeting_stop", "meeting_start", "meeting_start"])
        XCTAssertEqual(events.map { $0.properties["error_domain"] as? String },
                       ["MeetingCaptureError", "MeetingCaptureError", NSURLErrorDomain, "MeetingCaptureError"])
        XCTAssertEqual(events.map { $0.properties["error_code"] as? String },
                       ["microphoneUnavailable", "microphoneUnavailable", "-1009", "microphoneUnavailable"])
    }

    func testErrorReportPassesTheUploadAllowlist() throws {
        let database = try self.makeDatabase()
        let code = AnalyticsErrorCode(domain: "LLMClient", code: "3")
        try database.recordError(area: .summary, code: code, at: Date(timeIntervalSince1970: 1_736_121_600))
        let config = AnalyticsConfig.from(info: ["PICHI_POSTHOG_ENABLED": "YES", "PICHI_POSTHOG_PROJECT_TOKEN": "phc_testfixture", "PICHI_POSTHOG_HOST": "https://eu.i.posthog.com"])

        let request = try AnalyticsUploadTransport.request(
            items: try database.readyOutbox(limit: 10, at: .distantFuture),
            config: config
        )

        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let batch = try XCTUnwrap(body["batch"] as? [[String: Any]])
        XCTAssertEqual(batch.count, 1)
        XCTAssertEqual(batch.first?["event"] as? String, AnalyticsEvent.errorOccurred.rawValue)
        let properties = try XCTUnwrap(batch.first?["properties"] as? [String: Any])
        XCTAssertEqual(properties["area"] as? String, "summary")
        XCTAssertEqual(properties["error_domain"] as? String, "LLMClient")
        XCTAssertEqual(properties["error_code"] as? String, "3")
    }

    func testDetailedOptOutKeepsQueuedErrorsAndTheirDailyLimit() throws {
        let database = try self.makeDatabase()
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600)
        let microphone = AnalyticsErrorCode(domain: "MeetingCaptureError", code: "microphoneUnavailable")

        try database.recordError(area: .meetingStart, code: microphone, at: firstDay)
        try database.recordOnboardingStarted(origin: .firstRun, at: firstDay)
        try database.purgeDetailedAnalytics()
        try database.recordError(area: .meetingStart, code: microphone, at: firstDay.addingTimeInterval(60))

        let names = try self.events(in: database).map(\.name)
        XCTAssertEqual(names.filter { $0 == AnalyticsEvent.errorOccurred.rawValue }.count, 1)
        XCTAssertFalse(names.contains(AnalyticsEvent.onboardingStarted.rawValue))
    }

    func testMeetingEventsAreReadyAtOnceAndPassTheUploadAllowlist() throws {
        let database = try self.makeDatabase()
        let monday = Date(timeIntervalSince1970: 1_736_121_600) // 2025-01-06 UTC
        try database.recordMeetingPromptClosed(
            AnalyticsMeetingPrompt(meetingApp: "zoom", detection: .app, kind: .record, outcome: .started), at: monday)
        try database.recordMeetingRecordingFinished(AnalyticsMeetingRecording(
            meetingApp: "google-meet", captureMode: .onlineCall, duration: .fifteenToThirtyMinutes, stopKind: .stopped,
            muteSync: true, muteObservation: .bound, callMuteSeen: true, manualMuteUsed: false), at: monday)
        try database.recordMeetingProcessingFinished(AnalyticsMeetingProcessing(
            meetingApp: "none", captureMode: .inRoom, duration: nil, outcome: .failed,
            stage: .identifyingSpeakers, trigger: .retry), at: monday)
        let config = AnalyticsConfig.from(info: ["PICHI_POSTHOG_ENABLED": "YES", "PICHI_POSTHOG_PROJECT_TOKEN": "phc_testfixture", "PICHI_POSTHOG_HOST": "https://eu.i.posthog.com"])

        let request = try AnalyticsUploadTransport.request(
            items: try database.readyOutbox(limit: 10, at: monday.addingTimeInterval(1)),
            config: config
        )

        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let batch = try XCTUnwrap(body["batch"] as? [[String: Any]])
        XCTAssertEqual(batch.map { $0["event"] as? String }, [
            AnalyticsEvent.meetingPromptClosed.rawValue,
            AnalyticsEvent.meetingRecordingFinished.rawValue,
            AnalyticsEvent.meetingProcessingFinished.rawValue,
        ])
        let common: Set<String> = [
            "distinct_id", "platform", "$os", "app_version", "ram_gb", "chip", "schema_version",
            "$process_person_profile", "$geoip_disable", "$ip", "app_bundle_id", "app_product",
        ]
        let properties = try batch.map { try XCTUnwrap($0["properties"] as? [String: Any]) }
        XCTAssertEqual(Set(properties[0].keys).subtracting(common), ["meeting_app", "detection", "prompt_kind", "outcome"])
        XCTAssertEqual(properties[0]["meeting_app"] as? String, "zoom")
        XCTAssertEqual(properties[0]["detection"] as? String, "app")
        XCTAssertEqual(properties[0]["prompt_kind"] as? String, "record")
        XCTAssertEqual(properties[0]["outcome"] as? String, "started")
        XCTAssertEqual(Set(properties[1].keys).subtracting(common), [
            "meeting_app", "capture_mode", "duration_bucket", "stop_kind", "mute_sync", "mute_observation",
            "call_mute_seen", "manual_mute_used",
        ])
        XCTAssertEqual(properties[1]["meeting_app"] as? String, "google-meet")
        XCTAssertEqual(properties[1]["capture_mode"] as? String, "online_call")
        XCTAssertEqual(properties[1]["duration_bucket"] as? String, "15_30m")
        XCTAssertEqual(properties[1]["stop_kind"] as? String, "stopped")
        XCTAssertEqual(properties[1]["mute_sync"] as? Bool, true)
        XCTAssertEqual(properties[1]["mute_observation"] as? String, "bound")
        XCTAssertEqual(properties[1]["call_mute_seen"] as? Bool, true)
        XCTAssertEqual(properties[1]["manual_mute_used"] as? Bool, false)
        XCTAssertEqual(Set(properties[2].keys).subtracting(common), ["meeting_app", "capture_mode", "outcome", "stage", "trigger"],
                       "An unknown recording length is left out")
        XCTAssertEqual(properties[2]["meeting_app"] as? String, "none")
        XCTAssertEqual(properties[2]["capture_mode"] as? String, "in_room")
        XCTAssertEqual(properties[2]["outcome"] as? String, "failed")
        XCTAssertEqual(properties[2]["stage"] as? String, "identifying_speakers")
        XCTAssertEqual(properties[2]["trigger"] as? String, "retry")
    }

    func testDetailedOptOutRemovesQueuedMeetingEvents() throws {
        let database = try self.makeDatabase()
        let firstDay = Date(timeIntervalSince1970: 1_735_689_600)
        try database.recordMeetingPromptClosed(
            AnalyticsMeetingPrompt(meetingApp: "zoom", detection: .app, kind: .record, outcome: .dismissed), at: firstDay)
        try database.recordMeetingProcessingFinished(AnalyticsMeetingProcessing(
            meetingApp: "zoom", captureMode: .onlineCall, duration: .underOneMinute, outcome: .completed,
            stage: .completed, trigger: .afterRecording), at: firstDay)

        try database.purgeDetailedAnalytics()

        XCTAssertEqual(try self.events(in: database).map(\.name), [])
    }

    private func makeDatabase(
        url: URL? = nil,
        systemConfiguration: AnalyticsSystemConfiguration = AnalyticsSystemConfiguration(
            ramGB: 24,
            chip: "Apple M3 Pro",
            osVersion: "macOS 15.6.1"
        )
    ) throws -> AnalyticsDatabase {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        calendar.firstWeekday = 2
        return try AnalyticsDatabase(
            url: url ?? self.temporaryDirectory.appendingPathComponent("analytics.sqlite3"),
            distinctID: "test-install-id",
            appVersion: "test",
            systemConfiguration: systemConfiguration,
            calendar: calendar
        )
    }

    private func events(
        in database: AnalyticsDatabase,
        at date: Date = .distantFuture
    ) throws -> [(name: String, properties: [String: Any])] {
        try database.readyOutbox(limit: 100, at: date).map { item in
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: item.payload) as? [String: Any])
            let name = try XCTUnwrap(object["event"] as? String)
            let properties = try XCTUnwrap(object["properties"] as? [String: Any])
            return (name, properties)
        }
    }
}
