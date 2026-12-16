import Foundation

/// Complete typed presentation mapping. N3 owns the corresponding String Catalog entries.
nonisolated enum DesktopCloudPublicationCopy {
    static func availability(_ snapshot: PichiCloudPublicationSnapshot, accountState: AccountSessionState,
                             language: PichiInterfaceLanguage = AppLocalization.language,
                             bundle: Bundle = .main) -> String {
        if accountState == .reauthenticationRequired {
            return AppLocalization.text("cloud.pause.authenticationRequired", language: language, bundle: bundle,
                                          defaultValue: "Sign in again to resume cloud uploads")
        }
        if !snapshot.cloudSyncEnabled, snapshot.availability == .ready || snapshot.availability == .paused {
            return AppLocalization.text("cloud.state.off", language: language, bundle: bundle,
                                          defaultValue: "Cloud sync is off")
        }
        return self.availabilityLabel(snapshot.availability, language: language, bundle: bundle)
    }
    static func availabilityLabel(_ value: PichiCloudPublicationAvailability,
                                  language: PichiInterfaceLanguage = AppLocalization.language,
                                  bundle: Bundle = .main) -> String {
        switch value {
        case .unconfigured: AppLocalization.text("cloud.availability.unconfigured", language: language, bundle: bundle, defaultValue: "Cloud sync is not configured")
        case .signedOut: AppLocalization.text("cloud.availability.signedOut", language: language, bundle: bundle, defaultValue: "Sign in to use cloud sync")
        case .profileUnavailable: AppLocalization.text("cloud.availability.profileUnavailable", language: language, bundle: bundle, defaultValue: "Cloud data is temporarily hidden")
        case .ready: AppLocalization.text("cloud.availability.ready", language: language, bundle: bundle,
                                            defaultValue: "Cloud sync is ready.")
        case .pausing: AppLocalization.text("cloud.availability.pausing", language: language, bundle: bundle, defaultValue: "Stopping cloud sync")
        case .paused: AppLocalization.text("cloud.availability.paused", language: language, bundle: bundle, defaultValue: "Cloud uploads paused")
        case .transportUnavailable: AppLocalization.text("cloud.availability.transportUnavailable", language: language, bundle: bundle, defaultValue: "Cloud connection unavailable")
        case .storageUnavailable: AppLocalization.text("cloud.availability.storageUnavailable", language: language, bundle: bundle, defaultValue: "Cloud storage unavailable. Transfers are paused.")
        case .protectedDataUnavailable: AppLocalization.text("cloud.availability.protectedDataUnavailable", language: language, bundle: bundle, defaultValue: "Unlock this device to resume protected delivery.")
        }
    }
    static func pause(_ value: PichiPublicationPauseReason) -> String {
        switch value {
        case .userRequested: AppLocalization.text("cloud.pause.userRequested", defaultValue: "Cloud uploads paused")
        case .profileTransition: AppLocalization.text("cloud.pause.profileTransition", defaultValue: "Uploads paused after an account change")
        case .uncertainDelivery: AppLocalization.text("cloud.pause.uncertainDelivery", defaultValue: "Upload confirmation needed")
        case .authenticationRequired: AppLocalization.text("cloud.pause.authenticationRequired", defaultValue: "Sign in again to resume cloud uploads")
        case .previousDelivery: AppLocalization.text("cloud.pause.previousDelivery", defaultValue: "Previous upload stopped. Recording retained.")
        case .accountReview: AppLocalization.text("cloud.pause.accountReview", defaultValue: "Review account balance")
        case .permissionReview: AppLocalization.text("cloud.pause.permissionReview", defaultValue: "Review workspace access")
        case .receiptReview: AppLocalization.text("cloud.pause.receiptReview", defaultValue: "Review cloud upload status")
        case .validationRejected: AppLocalization.text("cloud.pause.validationRejected", defaultValue: "Cloud upload needs validation review")
        case .sourceConflict: AppLocalization.text("cloud.pause.sourceConflict", defaultValue: "Cloud source conflict")
        case .retryBudgetExhausted: AppLocalization.text("cloud.pause.retryBudgetExhausted", defaultValue: "Automatic retries paused")
        case .retryAfterBeyondBudget: AppLocalization.text("cloud.pause.retryAfterBeyondBudget", defaultValue: "Server requested a longer retry delay")
        case .transportUnavailable: AppLocalization.text("cloud.pause.transportUnavailable", defaultValue: "Cloud connection unavailable")
        case .storageUnavailable: AppLocalization.text("cloud.pause.storageUnavailable", defaultValue: "Cloud storage unavailable. Transfers are paused.")
        }
    }
    static func withheld(_ value: PichiPublicationWithholdingReason) -> String {
        switch value {
        case .notCompleted: AppLocalization.text("cloud.withheld.notCompleted", defaultValue: "Recording is not completed. Kept on this device.")
        case .redactionNotEnabled: AppLocalization.text("cloud.withheld.redactionNotEnabled", defaultValue: "This recording was captured without text redaction")
        case .originalTextRetained: AppLocalization.text("cloud.withheld.originalTextRetained", defaultValue: "Original text is still stored")
        case .completenessUnknown: AppLocalization.text("cloud.withheld.completenessUnknown", defaultValue: "Recognition completeness is unknown")
        case .incompleteTranscript: AppLocalization.text("cloud.withheld.incompleteTranscript", defaultValue: "Recognition is incomplete. Kept on this device.")
        case .emptyTranscript: AppLocalization.text("cloud.withheld.emptyTranscript", defaultValue: "No transcript text to upload")
        case .excludedIntervals: AppLocalization.text("cloud.withheld.excludedIntervals", defaultValue: "Some audio intervals have no transcript")
        case .invalidTranscript: AppLocalization.text("cloud.withheld.invalidTranscript", defaultValue: "This protected source needs review")
        case .exportLimitExceeded: AppLocalization.text("cloud.withheld.exportLimitExceeded", defaultValue: "This source exceeds cloud upload limits")
        }
    }
    static func analysis(_ value: PichiPublicationAnalysisState) -> String {
        switch value {
        case .queued: AppLocalization.text("cloud.analysis.queued", defaultValue: "Analysis queued")
        case .running: AppLocalization.text("cloud.analysis.running", defaultValue: "Analysis running")
        case .succeeded: AppLocalization.text("cloud.analysis.succeeded", defaultValue: "Analysis completed")
        case .failed: AppLocalization.text("cloud.analysis.failed", defaultValue: "Analysis failed. Upload retained.")
        case .needsParticipant: AppLocalization.text("cloud.analysis.needsParticipant", defaultValue: "Choose the represented participant")
        case .draft: AppLocalization.text("cloud.analysis.draft", defaultValue: "Draft saved")
        case .needsCriteria: AppLocalization.text("cloud.analysis.needsCriteria", defaultValue: "Choose assessment criteria")
        }
    }
    static func action(_ value: DesktopCloudPublicationPolicy.RecordingAction) -> String {
        switch value {
        case .send: AppLocalization.text("cloud.action.send", defaultValue: "Send protected transcript")
        case .retry: AppLocalization.text("cloud.action.retry", defaultValue: "Retry upload")
        case .reconcile: AppLocalization.text("cloud.action.reconcile", defaultValue: "Refresh cloud status")
        }
    }
    static func failure(_ value: DesktopCloudPublicationPresentation.Failure) -> String {
        switch value {
        case .busy: AppLocalization.text("cloud.error.busy", defaultValue: "A cloud operation is still finishing. Try again shortly.")
        case .operation: AppLocalization.text("cloud.error.operation", defaultValue: "Cloud sync could not finish. Review its status and try again.")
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
        case .localOnly: AppLocalization.text("cloud.status.localOnly", defaultValue: "Saved on this device")
        case .waitingForSource: AppLocalization.text("cloud.status.waitingForSource", defaultValue: "Waiting for protected transcript")
        case .queued: AppLocalization.text("cloud.status.queued", defaultValue: "Queued for cloud upload")
        case .sending: AppLocalization.text("cloud.status.sending", defaultValue: "Uploading protected transcript")
        case let .retryScheduled(date, _): self.retryScheduled(date)
        case .accepted, .acceptedNeedsReview: AppLocalization.text("cloud.status.accepted", defaultValue: "Cloud upload accepted")
        case .conflict: AppLocalization.text("cloud.status.conflict", defaultValue: "Cloud source conflict")
        case let .withheld(reason): self.withheld(reason)
        case let .paused(reason, _): self.pause(reason)
        }
    }
}
