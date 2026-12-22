import SwiftUI

struct AnalyticsPrivacyView: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Anonymous Analytics")
                        .font(.fluidSystem(size: 18, weight: .semibold))
                    Text(AppLocalization.text(AnalyticsConfig.fromBundle().isConfigured ? "Daily activity and optional detailed analytics" : "Telemetry is disabled in this distribution"))
                        .font(.fluidSystem(size: 12))
                        .foregroundStyle(self.theme.palette.secondaryText)
                }

                Spacer()

                Button("Done") { self.dismiss() }
                    .fluidOutlinedButton()
            }

            Divider().opacity(0.4)

            self.contactInfoView

            Divider().opacity(0.4)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !AnalyticsConfig.fromBundle().isConfigured {
                        self.sectionTitle("No analytics are sent")
                        self.bullet("This app does not send installation signals, daily activity, error and crash reports, detailed metrics or beta timing summaries to an analytics service.")
                        self.bullet("Speech recognition runs on this Mac. AI enhancement may use a provider you configure.")
                    } else {
                    self.bullet(AppLocalization.format("Analytics destination: %@", AnalyticsConfig.fromBundle().postHogHost))
                    if AnalyticsLogConfig.fromBundle().isConfigured {
                        self.bullet(AppLocalization.format("Meeting log destination: %@", AnalyticsLogConfig.fromBundle().host))
                    }
                    self.sectionTitle("Always collected")
                    self.bullet("A one-time launch signal with a random installation ID and whether you are in guest mode. It is sent after installing or updating to a version that supports installation analytics.")
                    self.bullet("The same installation ID is used when you sign in or out. Changes to guest mode are reported using that ID.")
                    self.bullet("A random ID for the local app profile, app version, the macOS label, and basic hardware information.")
                    self.bullet("One active-use signal per local day after you interact with the app, buffered on this Mac and sent weekly.")
                    self.bullet("An error report when starting, stopping, processing or saving a meeting recording, creating a summary or sending feedback fails: where it failed and the error code, at most once a day per failure. No error text.")
                    self.bullet("A crash report at the next launch after the app crashes: crash type, signal, standard system exception name and the version that crashed. No stack or crash text.")
                    if AnalyticsLogConfig.fromBundle().isConfigured {
                        self.bullet("Technical log entries when a meeting recording, its processing or summary fails, and after a crash: the step, error codes, app version and build, the app profile ID and a short meeting ID. No error text.")
                    }
                    self.bullet(AppBrand.text("Beta builds also send one daily aggregate of ASR and Fluid Intelligence timing distributions, including macOS version. No individual timing samples are sent."))

                    self.sectionTitle("Only when you press Send")
                    self.bullet("Your Feedback message and its type. For a message about a call, also the service you chose and the service, app and mode of today’s last recording. App, macOS and model versions unless you turn them off in the form.")
                    self.bullet("Your answers to two short questions: how likely you are to recommend the app, and what you were doing before a crash.")
                    if AnalyticsLogConfig.fromBundle().isConfigured {
                        self.bullet("Each message carries a new random ID. Answers to the short questions also carry the app version. It does not depend on the detailed analytics setting.")
                        self.bullet("A Feedback message also carries a short app profile code unless you turn it off in the form. The code links the message to usage analytics and technical log entries of this app profile. Your other answers are not linked to them.")
                    } else {
                        self.bullet("Each message carries a new random ID, so it is not linked to your installation or profile. Answers to the short questions also carry the app version. It does not depend on the detailed analytics setting.")
                    }

                    self.sectionTitle("When detailed analytics is enabled")
                    self.bullet("Daily totals for Dictation, Command Mode, Edit Mode, file transcription, and live meeting recordings started.")
                    self.bullet("Onboarding steps viewed and completed, including skips.")
                    self.bullet("Approved public transcription and AI provider/model identifiers, counted as daily totals. Custom names are replaced with generic categories.")
                    self.bullet("Model download source, outcome, and download duration.")
                    self.bullet("Meeting recordings: which supported call service was detected, your answer to the recording suggestion, recording length range, processing result and stage, and whether call mute was detected.")
                    if AnalyticsLogConfig.fromBundle().isConfigured {
                        self.bullet("Technical log entries about meetings: call detection and recording suggestions, including calls you do not record, capture, microphone and processing states, durations, the app profile ID and a short meeting ID.")
                    }
                    self.bullet("Daily aggregated insertion timing statistics—including toggle-stop-to-paste-dispatch—split by delivery path and outcome.")

                    self.sectionTitle("We do NOT collect")
                    self.bullet("Any transcription text or audio.")
                    self.bullet("Selected text, rewrite prompts, or AI responses.")
                    self.bullet("Terminal commands or outputs from Command Mode.")
                    self.bullet("Window titles, names of apps other than a supported call service, file names/paths, clipboard contents, or anything you type outside the messages you send us.")
                    self.bullet("Meeting titles, participant names or meeting links.")
                    self.bullet("Hardware serial numbers, other unique device identifiers, target-app identity, or individual dictation and insertion timings/events.")
                    self.bullet("No session replay, automatic UI capture, person profiles or geographic enrichment are enabled.")

                    self.sectionTitle("How it’s used")
                    self.bullet("Daily activity measures active app profiles and how often they return.")
                    self.bullet("Error reports show which meeting recording, summary and feedback steps fail and how often.")
                    self.bullet("Crash reports show how often the app crashes and in which versions.")
                    self.bullet("Optional detailed analytics helps us understand feature adoption, insertion performance, onboarding completion, and model usage.")
                    self.bullet(AppBrand.text("Beta timing summaries help us compare ASR and Fluid Intelligence speed across Mac hardware and macOS versions."))

                    self.sectionTitle("Control")
                    self.bullet("You can disable detailed analytics anytime in Settings → Share Detailed Anonymous Analytics.")
                    self.bullet("Disabling detailed analytics removes its queued and aggregated data from this Mac. Installation signals, daily activity, error and crash reports, meeting failure log entries and beta timing summaries remain enabled.")
                    }
                }
                .padding(.vertical, 6)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(self.theme.palette.contentBackground)
    }

    private var contactInfoView: some View {
        Text(self.contactInfoText)
            .font(.fluidSystem(size: 13))
            .foregroundStyle(self.theme.palette.primaryText)
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(self.theme.palette.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(self.theme.palette.cardBorder.opacity(0.6), lineWidth: 1)
            )
    }

    private var contactInfoText: AttributedString {
        var text = AttributedString(AppLocalization.text("For privacy questions, contact our support team."))
        if let range = text.range(of: AppLocalization.text("support team")) {
            text[range].link = AppBrand.supportURL
            text[range].foregroundColor = self.theme.palette.accentText
        }

        return text
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(AppLocalization.text(text))
            .font(.fluidSystem(size: 12, weight: .semibold))
            .foregroundStyle(self.theme.palette.accentText)
            .padding(.top, 4)
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("•")
                .foregroundStyle(self.theme.palette.secondaryText)
            Text(AppLocalization.text(text))
                .font(.fluidSystem(size: 13))
                .foregroundStyle(self.theme.palette.primaryText)
            Spacer(minLength: 0)
        }
    }
}
