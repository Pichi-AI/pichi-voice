import CryptoKit
import Foundation
import MetricKit

nonisolated extension AnalyticsCrashReport {
    init(
        identity: String,
        machExceptionType: Int32?,
        signalNumber: Int32?,
        objcExceptionNames: [String],
        applicationVersion: String,
        applicationBuild: String
    ) {
        self.init(
            identity: identity,
            exceptionType: machExceptionType.map { Self.exceptionTypeNames[$0] ?? "other" } ?? "none",
            signal: signalNumber.map { Self.signalNames[$0] ?? "other" } ?? "none",
            objcException: objcExceptionNames.isEmpty
                ? "none"
                : objcExceptionNames.first(where: Self.approvedObjCExceptions.contains) ?? "other",
            appVersion: Self.reportedVersion(applicationVersion),
            appBuild: Self.reportedVersion(applicationBuild)
        )
    }

    init(_ diagnostic: MXCrashDiagnostic) {
        let reason = diagnostic.exceptionReason
        self.init(
            identity: SHA256.hash(data: diagnostic.jsonRepresentation()).map { String(format: "%02x", $0) }.joined(),
            machExceptionType: diagnostic.exceptionType?.int32Value,
            signalNumber: diagnostic.signal?.int32Value,
            objcExceptionNames: [reason?.exceptionName, reason?.exceptionType].compactMap { $0 },
            applicationVersion: diagnostic.applicationVersion,
            applicationBuild: diagnostic.metaData.applicationBuildVersion
        )
    }

    private static let exceptionTypeNames: [Int32: String] = [
        EXC_BAD_ACCESS: "EXC_BAD_ACCESS", EXC_BAD_INSTRUCTION: "EXC_BAD_INSTRUCTION",
        EXC_ARITHMETIC: "EXC_ARITHMETIC", EXC_EMULATION: "EXC_EMULATION", EXC_SOFTWARE: "EXC_SOFTWARE",
        EXC_BREAKPOINT: "EXC_BREAKPOINT", EXC_SYSCALL: "EXC_SYSCALL", EXC_MACH_SYSCALL: "EXC_MACH_SYSCALL",
        EXC_RPC_ALERT: "EXC_RPC_ALERT", EXC_CRASH: "EXC_CRASH", EXC_RESOURCE: "EXC_RESOURCE",
        EXC_GUARD: "EXC_GUARD", EXC_CORPSE_NOTIFY: "EXC_CORPSE_NOTIFY",
    ]

    private static let signalNames: [Int32: String] = [
        SIGHUP: "SIGHUP", SIGINT: "SIGINT", SIGQUIT: "SIGQUIT", SIGILL: "SIGILL", SIGTRAP: "SIGTRAP",
        SIGABRT: "SIGABRT", SIGFPE: "SIGFPE", SIGKILL: "SIGKILL", SIGBUS: "SIGBUS", SIGSEGV: "SIGSEGV",
        SIGSYS: "SIGSYS", SIGPIPE: "SIGPIPE", SIGTERM: "SIGTERM", SIGXCPU: "SIGXCPU", SIGXFSZ: "SIGXFSZ",
    ]

    private static let approvedObjCExceptions: Set<String> = Set([
        NSExceptionName.genericException, .rangeException, .invalidArgumentException,
        .internalInconsistencyException, .mallocException, .objectInaccessibleException,
        .objectNotAvailableException, .destinationInvalidException, .portTimeoutException,
        .invalidSendPortException, .invalidReceivePortException, .portSendException, .portReceiveException,
        .characterConversionException, .fileHandleOperationException, .invalidArchiveOperationException,
        .invalidUnarchiveOperationException, .undefinedKeyException,
    ].map(\.rawValue))

    private static func reportedVersion(_ value: String) -> String {
        let isVersion = (1...32).contains(value.count) && value.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || ".-_+".unicodeScalars.contains($0))
        }
        return isVersion ? value : "other"
    }
}

final class AnalyticsCrashReportSubscriber: NSObject, MXMetricManagerSubscriber {
    typealias Record = @MainActor (AnalyticsCrashReport, _ stored: @escaping @MainActor @Sendable () -> Void) -> Void

    static let shared = AnalyticsCrashReportSubscriber(
        register: { MXMetricManager.shared.add($0) },
        delivered: { MXMetricManager.shared.pastDiagnosticPayloads },
        record: { report, stored in
            let identity = report.identity
            AnalyticsService.shared.recordCrash(report) {
                stored()
                PichiSurveyCoordinator.shared.crashReportStored(identity: identity)
            }
        }
    )

    private let register: @MainActor (AnalyticsCrashReportSubscriber) -> Void
    private let delivered: @MainActor () -> [MXDiagnosticPayload]
    private let record: Record
    private var started = false
    private var storedIdentities: Set<String> = []

    init(
        register: @escaping @MainActor (AnalyticsCrashReportSubscriber) -> Void,
        delivered: @escaping @MainActor () -> [MXDiagnosticPayload],
        record: @escaping Record
    ) {
        self.register = register
        self.delivered = delivered
        self.record = record
    }

    func start() {
        guard !self.started else { return }
        self.started = true
        self.register(self)
    }

    func recordDeliveredAgain() {
        guard self.started else { return }
        self.recordUnstored(Self.crashReports(in: self.delivered()))
    }

    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let reports = Self.crashReports(in: payloads)
        guard !reports.isEmpty else { return }
        Task { @MainActor in
            for report in reports {
                DebugLogger.shared.info(AnalyticsCrashReportSubscriber.logLine(report), source: "Analytics")
            }
            self.recordUnstored(reports)
        }
    }

    private func recordUnstored(_ reports: [AnalyticsCrashReport]) {
        for report in reports where !self.storedIdentities.contains(report.identity) {
            let identity = report.identity
            self.record(report) { [weak self] in self?.storedIdentities.insert(identity) }
        }
    }

    private nonisolated static func crashReports(in payloads: [MXDiagnosticPayload]) -> [AnalyticsCrashReport] {
        payloads.flatMap { $0.crashDiagnostics ?? [] }.map { AnalyticsCrashReport($0) }
    }

    nonisolated static func logLine(_ report: AnalyticsCrashReport) -> String {
        "Crash report received exceptionType=\(report.exceptionType) signal=\(report.signal) "
            + "objcException=\(report.objcException) appVersion=\(report.appVersion) build=\(report.appBuild)"
    }
}
