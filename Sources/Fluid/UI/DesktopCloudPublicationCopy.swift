import Foundation

/// Complete typed presentation mapping. The String Catalog owns the wording for both platforms.
nonisolated enum DesktopCloudPublicationCopy {
    static func availability(_ snapshot: PichiCloudPublicationSnapshot, accountState: AccountSessionState,
                             language: PichiInterfaceLanguage = AppLocalization.language,
                             bundle: Bundle = .main) -> String {
        if accountState == .reauthenticationRequired {
            return AppLocalization.text("cloud.pause.authenticationRequired", language: language, bundle: bundle)
        }
        if !snapshot.cloudSyncEnabled, snapshot.availability == .ready || snapshot.availability == .paused {
            return AppLocalization.text("cloud.state.off", language: language, bundle: bundle,
                                          defaultValue: "Cloud sync is off")
        }
        return AppLocalization.text("cloud.availability.\(snapshot.availability.rawValue)", language: language, bundle: bundle)
    }
    static func pause(_ value: PichiPublicationPauseReason) -> String {
        AppLocalization.text("cloud.pause.\(value.rawValue)")
    }
    static func withheld(_ value: PichiPublicationWithholdingReason) -> String {
        AppLocalization.text("cloud.withheld.\(value.rawValue)")
    }
    static func analysis(_ value: PichiPublicationAnalysisState) -> String {
        AppLocalization.text("cloud.analysis.\(value.rawValue)")
    }
    static func action(_ value: DesktopCloudPublicationPolicy.RecordingAction) -> String {
        switch value {
        case .send: AppLocalization.text("cloud.action.send")
        case .retry: AppLocalization.text("cloud.action.retry")
        case .reconcile: AppLocalization.text("cloud.action.reconcile")
        }
    }
    static func failure(_ value: DesktopCloudPublicationPresentation.Failure) -> String {
        switch value {
        case .busy: AppLocalization.text("cloud.error.busy")
        case .operation: AppLocalization.text("cloud.error.operation")
        }
    }
    static func receipt(_ status: PichiCloudPublicationStatus) -> PichiPublicationReceipt? {
        switch status {
        case let .accepted(receipt), let .acceptedNeedsReview(receipt, _): receipt
        default: nil
        }
    }
    static func retryScheduled(_ date: Date, language: PichiInterfaceLanguage = AppLocalization.language,
                               bundle: Bundle = .main, timeZone: TimeZone = .current) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened).locale(language.locale)
        style.timeZone = timeZone
        return AppLocalization.format("cloud.status.retryScheduled", language: language, bundle: bundle,
                                       arguments: [date.formatted(style)], defaultValue: "Retry at %@")
    }
    static func status(_ status: PichiCloudPublicationStatus) -> String {
        switch status {
        case .localOnly: AppLocalization.text("cloud.status.localOnly")
        case .waitingForSource: AppLocalization.text("cloud.status.waitingForSource")
        case .queued: AppLocalization.text("cloud.status.queued")
        case .sending: AppLocalization.text("cloud.status.sending")
        case let .retryScheduled(date, _): self.retryScheduled(date)
        case .accepted, .acceptedNeedsReview: AppLocalization.text("cloud.status.accepted")
        case .conflict: AppLocalization.text("cloud.status.conflict")
        case let .withheld(reason): self.withheld(reason)
        case let .paused(reason, _): self.pause(reason)
        }
    }
}
