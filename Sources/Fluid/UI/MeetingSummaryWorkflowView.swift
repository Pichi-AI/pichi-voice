import AppKit
import Combine
import SwiftUI

/// Presentation choice only. Each workflow keeps its existing provider, storage and inference contracts.
nonisolated enum MeetingSummaryWorkflow: String, CaseIterable, Identifiable {
    case grounded, templates
    var id: String { self.rawValue }
    var title: String {
        switch self {
        case .grounded: AppLocalization.text("Summary with sources")
        case .templates: AppLocalization.text("Templates and custom prompt")
        }
    }
}

struct MeetingSummaryWorkflowView: View {
    var session: MeetingSession? = nil
    var asrService: ASRService? = nil
    var isQuiescent = true
    @Environment(\.theme) private var theme
    @AppStorage("MeetingSummaryWorkflow", store: PrivateProfileDefaults.shared) private var workflow = MeetingSummaryWorkflow.grounded
    @StateObject private var templateController = MeetingSummaryController()
    @ObservedObject private var groundedController: PichiMeetingSummaryController

    init(session: MeetingSession? = nil, asrService: ASRService? = nil, isQuiescent: Bool = true) {
        self.session = session
        self.asrService = asrService
        self.isQuiescent = isQuiescent
        self.groundedController = AppServices.shared.meetingSummaryController(for: session?.id)
    }

    /// An active attempt remains visible even if another window changes the stored preference.
    private var presentedWorkflow: MeetingSummaryWorkflow {
        if self.templateController.busy { return .templates }
        if self.groundedController.generating || self.groundedController.checking { return .grounded }
        return self.workflow
    }

    private var workflowSelection: Binding<MeetingSummaryWorkflow> {
        Binding(get: { self.presentedWorkflow }, set: { choice in
            guard !self.templateController.busy, !self.groundedController.generating, !self.groundedController.checking else { return }
            self.workflow = choice
        })
    }

    var body: some View {
        Group {
            if self.session?.isLocalContentConcealed == true {
                MeetingLocalContentConcealmentView()
            } else {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
                    Picker("Summary format", selection: self.workflowSelection) {
                        ForEach(MeetingSummaryWorkflow.allCases) { workflow in
                            Text(workflow.title).tag(workflow)
                        }
                    }
                    .pickerStyle(.menu)
                    .font(self.theme.typography.bodySmall)
                    .disabled(self.templateController.busy || self.groundedController.generating || self.groundedController.checking)
                    .accessibilityIdentifier("meeting-summary-workflow")
                    switch self.presentedWorkflow {
                    case .grounded:
                        PichiMeetingSummaryView(session: self.session, asrService: self.asrService, isQuiescent: self.isQuiescent)
                    case .templates:
                        MeetingSummaryView(session: self.session, asrService: self.asrService,
                                           isQuiescent: self.isQuiescent, controller: self.templateController)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
