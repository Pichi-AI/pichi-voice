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
    @ObservedObject private var templateGeneration = AppServices.shared.meetingSummaryGeneration
    @ObservedObject private var groundedController: PichiMeetingSummaryController

    init(session: MeetingSession? = nil, asrService: ASRService? = nil, isQuiescent: Bool = true) {
        self.session = session
        self.asrService = asrService
        self.isQuiescent = isQuiescent
        self.groundedController = AppServices.shared.meetingSummaryController(for: session?.id)
    }

    /// A template summary job outlives its view, so it keeps this meeting's templates open until it ends.
    static func templatesBusy(controllerBusy: Bool, runningSessionID: MeetingSessionID?, sessionID: MeetingSessionID?) -> Bool {
        controllerBusy || (runningSessionID != nil && runningSessionID == sessionID)
    }

    private var templatesBusy: Bool {
        Self.templatesBusy(controllerBusy: self.templateController.busy,
                           runningSessionID: self.templateGeneration.isRunning ? self.templateGeneration.request?.sessionID : nil,
                           sessionID: self.session?.id)
    }

    /// An active attempt remains visible even if another window changes the stored preference.
    private var presentedWorkflow: MeetingSummaryWorkflow {
        if self.templatesBusy { return .templates }
        if self.groundedController.generating || self.groundedController.checking { return .grounded }
        return self.workflow
    }

    private var workflowSelection: Binding<MeetingSummaryWorkflow> {
        Binding(get: { self.presentedWorkflow }, set: { choice in
            guard !self.templatesBusy, !self.groundedController.generating, !self.groundedController.checking else { return }
            self.workflow = choice
        })
    }

    var body: some View {
        Group {
            if self.session?.isLocalContentConcealed == true {
                MeetingLocalContentConcealmentView()
            } else {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
                    MeetingSummaryChoice(title: "Summary format", selected: self.presentedWorkflow.title, selection: self.workflowSelection, fillsWidth: false) {
                        ForEach(MeetingSummaryWorkflow.allCases) { workflow in
                            Text(workflow.title).tag(workflow)
                        }
                    }
                    .disabled(self.templatesBusy || self.groundedController.generating || self.groundedController.checking)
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

/// One choice of the summary, laid out like the "Summary type" of the templates.
struct MeetingSummaryChoice<Value: Hashable, Options: View>: View {
    @Environment(\.theme) private var theme
    let title: String
    let selected: String
    @Binding var selection: Value
    var fillsWidth = true
    @ViewBuilder let options: () -> Options

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(LocalizedStringKey(self.title)).font(self.theme.typography.caption)
            FluidDropdownPicker(self.title, selectedTitle: self.selected, selection: self.$selection, content: self.options)
                .fluidDropdownStyle(fillsWidth: self.fillsWidth)
        }
    }
}
