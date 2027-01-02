import SwiftUI

enum MeetingProcessingStep: Int, CaseIterable, Hashable {
    case saving
    case identifyingSpeakers
    case transcribing
    case finalizing

    var label: String {
        switch self {
        case .saving: "Saving"
        case .identifyingSpeakers: "Identifying speakers"
        case .transcribing: "Transcribing"
        case .finalizing: "Finalizing"
        }
    }
}

enum MeetingProcessingStepStatus: Equatable {
    case completed
    case active
    case pending

    var accessibilityLabel: String {
        switch self {
        case .completed: "complete"
        case .active: "in progress"
        case .pending: "waiting"
        }
    }
}

/// Maps every backend `MeetingProcessingStage` (including `.pending` and tail `.completed`)
/// to an active step so the processing view always shows ongoing work.
struct MeetingProcessingPresentation: Equatable {
    let activeStep: MeetingProcessingStep
    let headline: String

    init(stage: MeetingProcessingStage) {
        switch stage {
        case .pending:
            self.activeStep = .saving
            self.headline = "Preparing audio"
        case .saving:
            self.activeStep = .saving
            self.headline = "Saving audio"
        case .identifyingSpeakers:
            self.activeStep = .identifyingSpeakers
            self.headline = "Identifying speakers"
        case .transcribing:
            self.activeStep = .transcribing
            self.headline = "Transcribing speech"
        case .finalizing:
            self.activeStep = .finalizing
            self.headline = "Finalizing transcript"
        case .completed:
            self.activeStep = .finalizing
            self.headline = "Finishing up"
        }
    }

    func status(for step: MeetingProcessingStep) -> MeetingProcessingStepStatus {
        if step.rawValue < self.activeStep.rawValue { return .completed }
        if step == self.activeStep { return .active }
        return .pending
    }
}

struct MeetingProcessingCanvas: View {
    let session: MeetingSession
    let stage: MeetingProcessingStage
    let notes: MeetingNotesModel
    var onRename: ((String) -> Void)? = nil

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var processingStartedAt = Date()

    var body: some View {
        let presentation = MeetingProcessingPresentation(stage: self.stage)
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xxl) {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                if !self.session.isLocalContentConcealed {
                    MeetingDocumentTitle(title: self.session.displayTitle)
                        .editableTitle(
                            self.session.displayTitle,
                            id: self.session.editableTitleID,
                            enabled: self.onRename != nil,
                            editorFont: .fluidSystem(.largeTitle, design: .serif).weight(.medium),
                            singleClickEnabled: true,
                            onRename: { self.onRename?($0) }
                        )
                        .accessibilityIdentifier("meeting-processing-title")
                    if let place = self.session.savedLocationLabel(language: AppLocalization.language) {
                        Text(verbatim: place)
                            .accessibilityLabel(place)
                            .font(self.theme.typography.caption)
                            .foregroundStyle(self.theme.palette.secondaryText)
                            .lineLimit(2)
                            .help(place)
                            .accessibilityIdentifier("meeting.processing.location")
                    }
                }
                Text("You can close this window. Processing continues on this Mac.")
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(self.theme.palette.secondaryText)
            }


            FluidHairline()

            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
                    MeetingProcessingWaveform()
                    self.stageHeader(presentation: presentation)
                }

                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
                    ForEach(MeetingProcessingStep.allCases, id: \.self) { step in
                        self.stepRow(step, status: presentation.status(for: step))
                    }
                }
            }
            .frame(maxWidth: 380, alignment: .leading)
            .padding(.top, self.theme.metrics.spacing.md)
            // Pichi: a concealed meeting keeps its notes off screen, like its title and transcript.
            if !self.session.isLocalContentConcealed {
                MeetingNotesSection(notes: self.notes)
                    .accessibilityIdentifier("meeting-processing-notes")
            }
            if let savedTranscript = MeetingRecoveryTranscript(session: self.session) {
                savedTranscript
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: self.session.id, initial: true) { _, _ in
            self.processingStartedAt = self.initialProcessingStartDate(fallback: Date())
        }
    }

    private func initialProcessingStartDate(fallback: Date) -> Date {
        if let attemptStart = self.session.processingAttempts.last?.startedAt, attemptStart <= fallback {
            return attemptStart
        }
        if let endedAt = self.session.endedAt, endedAt <= fallback {
            return endedAt
        }
        return fallback
    }

    static func title(for stage: MeetingProcessingStage) -> String {
        switch stage {
        case .pending: return AppLocalization.text("Waiting")
        case .saving: return AppLocalization.text("Saving")
        case .identifyingSpeakers: return AppLocalization.text("Identifying speakers")
        case .transcribing: return AppLocalization.text("Transcribing")
        case .finalizing: return AppLocalization.text("Finalizing")
        case .completed: return AppLocalization.text("Complete")
        }
    }

    private static func detail(for stage: MeetingProcessingStage) -> String {
        switch stage {
        case .pending: AppLocalization.text("Your recording is waiting to be processed.")
        case .saving: AppLocalization.text("Finishing and saving the captured audio.")
        case .identifyingSpeakers: AppLocalization.text("Finding the different voices in your meeting.")
        case .transcribing: AppLocalization.text("Turning your conversation into text.")
        case .finalizing: AppLocalization.text("Putting the transcript and speaker labels together.")
        case .completed: AppLocalization.text("Your transcript is ready.")
        }
    }

    private func stageHeader(presentation: MeetingProcessingPresentation) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(self.processingStartedAt))
            let elapsedText = MeetingTranscriptExporter.durationText(elapsed)
            let stepText = AppLocalization.format("Step %lld of %lld", presentation.activeStep.rawValue + 1, MeetingProcessingStep.allCases.count)

            HStack(alignment: .firstTextBaseline, spacing: self.theme.metrics.spacing.md) {
                FluidShimmerText(
                    text: AppLocalization.text(presentation.headline),
                    font: self.theme.typography.sectionTitle
                )
                .id(presentation.headline)
                .transition(.opacity)
                .animation(self.reduceMotion ? nil : .easeOut(duration: 0.2), value: presentation.headline)
                Spacer(minLength: self.theme.metrics.spacing.md)
                Text(elapsedText)
                    .font(self.theme.typography.codeCaption)
                    .fluidMonospacedDigit()
                    .foregroundStyle(self.theme.palette.tertiaryText)
                    .fixedSize()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(AppLocalization.format("%@. %@, %@ elapsed.", AppLocalization.text(presentation.headline), stepText, elapsedText))
        }
    }

    private func stepRow(_ step: MeetingProcessingStep, status: MeetingProcessingStepStatus) -> some View {
        HStack(spacing: self.theme.metrics.spacing.md) {
            MeetingProcessingStepGlyph(status: status)
            Text(AppLocalization.text(step.label))
                .font(status == .active ? self.theme.typography.captionStrong : self.theme.typography.caption)
                .foregroundStyle(self.stepLabelColor(for: status))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(AppLocalization.text(step.label)), \(AppLocalization.text(status.accessibilityLabel))")
    }

    private func stepLabelColor(for status: MeetingProcessingStepStatus) -> Color {
        switch status {
        case .completed: self.theme.palette.secondaryText
        case .active: self.theme.palette.primaryText
        case .pending: self.theme.palette.tertiaryText
        }
    }
}

private struct MeetingProcessingWaveform: View {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let ink = self.theme.palette.primaryText

        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: self.reduceMotion)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            let cycle = 2.6
            let phase = (time / cycle).truncatingRemainder(dividingBy: 1.0)
            let waveCenter = -0.22 + phase * 1.44

            Canvas { drawContext, size in
                guard size.width > 12, size.height > 8 else { return }
                let barWidth: CGFloat = 2.5
                let gap: CGFloat = 5.5
                let stride = barWidth + gap
                let count = max(12, Int((size.width + gap) / stride))
                let centerY = size.height / 2
                let maxBarHeight = size.height - 4

                for index in 0..<count {
                    let normalized = count > 1 ? Double(index) / Double(count - 1) : 0
                    let silhouette = Self.speechEnvelope(at: normalized)

                    let amplitude: Double
                    let opacity: Double
                    if self.reduceMotion {
                        amplitude = silhouette
                        opacity = 0.36
                    } else {
                        let distance = abs(normalized - waveCenter)
                        let crest = exp(-(distance * distance) / 0.022)
                        let ripple = sin(time * 2.6 - normalized * 7.5) * 0.08
                        amplitude = min(1.0, max(0.14, silhouette + ripple + crest * 0.30))
                        opacity = 0.22 + 0.58 * crest
                    }

                    let barHeight = max(4, maxBarHeight * CGFloat(amplitude))
                    let rect = CGRect(
                        x: CGFloat(index) * stride,
                        y: centerY - barHeight / 2,
                        width: barWidth,
                        height: barHeight
                    )
                    drawContext.fill(
                        Path(roundedRect: rect, cornerRadius: barWidth / 2),
                        with: .color(ink.opacity(opacity))
                    )
                }
            }
        }
        .frame(height: 32)
        .accessibilityHidden(true)
    }

    /// Deterministic conversational silhouette with natural pauses.
    private static func speechEnvelope(at x: Double) -> Double {
        let pause = 0.58 + 0.42 * abs(sin(x * .pi * 2.8 + 0.4))
        let syllables = 0.42
            + 0.22 * sin(x * 23.0 + 0.6)
            + 0.14 * cos(x * 41.0 - 1.1)
        let edgeTaper = sin(min(1, max(0, x)) * .pi)
        let tapered = 0.28 + 0.72 * pow(edgeTaper, 0.35)
        return min(0.72, max(0.18, syllables * pause * tapered))
    }
}

private struct MeetingProcessingStepGlyph: View {
    let status: MeetingProcessingStepStatus

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch self.status {
            case .completed:
                Image(systemName: "checkmark")
                    .font(self.theme.typography.badge)
                    .foregroundStyle(self.theme.palette.secondaryText)
            case .active:
                if self.reduceMotion {
                    Circle()
                        .fill(self.theme.palette.accent)
                        .frame(width: 6, height: 6)
                } else {
                    ProgressView()
                        .controlSize(.mini)
                        .fixedSize()
                }
            case .pending:
                Circle()
                    .fill(self.theme.palette.tertiaryText.opacity(0.45))
                    .frame(width: 5, height: 5)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}
