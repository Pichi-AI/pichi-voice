import SwiftUI

struct AnalyticsPrivacyView: View {
    @Environment(\.theme) private var theme
    @Environment(\.fluidPopupClose) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("What we collect")
                        .font(.fluidSystem(size: 18, weight: .semibold))
                    Text(AppLocalization.text(AnalyticsConfig.fromBundle().isConfigured ? "Two switches in Settings control these reports" : "Telemetry is disabled in this distribution"))
                        .font(.fluidSystem(size: 12))
                        .foregroundStyle(self.theme.look.secondaryText)
                }

                Spacer()

                Button("Done") { self.dismiss() }
                    .fluidAction()
            }

            FluidHairline().opacity(0.4)

            self.contactInfoView

            FluidHairline().opacity(0.4)

            FluidScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !AnalyticsConfig.fromBundle().isConfigured {
                        self.sectionTitle("No analytics are sent")
                        self.bullet("This app does not send installation signals, daily activity, error and crash reports, detailed metrics or beta timing summaries to an analytics service.")
                        self.bullet("Speech recognition runs on this Mac. AI enhancement may use a provider you configure.")
                    } else {
                    self.bullet(AppLocalization.format("Analytics destination: %@", AnalyticsConfig.fromBundle().postHogHost))
                    self.sectionTitle("Always collected")
                    self.bullet("A one-time launch signal with a random installation ID and whether you are in guest mode. It is sent after installing or updating to a version that supports installation analytics.")
                    self.bullet("The same installation ID is used when you sign in or out. Changes to guest mode are reported using that ID.")

                    self.sectionTitle("Daily usage")
                    self.bullet("One ping tells us you used FluidVoice today.")
                    self.bullet("An error report when starting, stopping, processing or saving a meeting recording, creating a summary or sending feedback fails: where it failed and the error code, at most once a day per failure. No error text.")
                    self.bullet("A crash report at the next launch after the app crashes: crash type, signal, standard system exception name and the version that crashed. No stack or crash text.")
                    self.bullet("The daily report has its own random ID, which is not linked to detailed analytics.")

                    self.sectionTitle("Only when you press Send")
                    self.bullet("Your Feedback message and its type. For a message about a call, also the service you chose and the service, app and mode of today’s last recording. App details only if you include them.")
                    self.bullet("Your answers to two short questions: how likely you are to recommend the app, and what you were doing before a crash.")
                    self.bullet("Your rating of a finished meeting: good or bad, your comment if you write one, and the call service.")
                    self.bullet("Each message carries the app version and a new random ID, so it is not linked to your installation or profile. It does not depend on the detailed analytics setting.")

                    self.sectionTitle("Detailed analytics")
                    self.bullet("Which version of FluidVoice you use, and the chip and memory of this Mac.")
                    self.bullet("Daily totals for Dictation, Command Mode, Edit Mode, file transcription, and live meeting recordings started.")
                    self.bullet("Year in Review plays, where you stopped and which slides you opened to share.")
                    self.bullet("Onboarding steps viewed and completed, including skips.")
                    self.bullet("Approved public transcription and AI provider/model identifiers, counted as daily totals. Custom names are replaced with generic categories.")
                    self.bullet("Model download source, outcome, and download duration.")
                    self.bullet("Meeting recordings: which supported call service was detected and whether in an app or a browser, which recording suggestion was shown and your answer to it, the recording mode, length range and how the recording ended, processing result and stage and whether the transcription was a repeated one, whether microphone sync was on and working, and whether the microphone was muted in the call or in this app.")
                    self.bullet("Daily aggregated insertion timing statistics—including toggle-stop-to-paste-dispatch—split by delivery path and outcome.")
                    self.bullet("Beta builds also send one daily aggregate of ASR and Fluid Intelligence timing distributions, including macOS version. No individual timing samples are sent.")

                    self.sectionTitle("Never included in analytics")
                    self.bullet("Any transcription text or audio.")
                    self.bullet("Selected text, rewrite prompts, or AI responses.")
                    self.bullet("Terminal commands or outputs from Command Mode.")
                    self.bullet("Window titles, names of apps other than a supported call service, file names/paths, clipboard contents, or anything you type outside the messages you send us.")
                    self.bullet("Meeting titles, participant names or meeting links.")
                    self.bullet("Hardware serial numbers, other unique device identifiers, target-app identity, or individual transcription and insertion timings/events.")
                    self.bullet("No session replay, automatic UI capture, person profiles or geographic enrichment are enabled.")

                    self.sectionTitle("How it’s used")
                    self.bullet("Daily activity measures active app profiles and how often they return.")
                    self.bullet("Error reports show which meeting recording, summary and feedback steps fail and how often.")
                    self.bullet("Crash reports show how often the app crashes and in which versions.")
                    self.bullet("Optional detailed analytics helps us understand feature adoption, insertion performance, onboarding completion, and model usage.")
                    self.bullet("Beta timing summaries help us compare ASR and Fluid Intelligence speed across Mac hardware and macOS versions.")

                    self.sectionTitle("Control")
                    self.bullet("You can turn off either report anytime in Settings → Dictation → Privacy. Its unsent data is deleted from this Mac, and turning it on again starts with a new random ID.")
                    self.bullet("Installation signals stay on. They only count installed copies.")
                    }
                }
                .padding(.vertical, 6)
            }
        }
        .padding(16)
        .frame(width: 520, alignment: .topLeading)
        .frame(minHeight: 0, idealHeight: 520, maxHeight: .infinity, alignment: .topLeading)
    }

    private var contactInfoView: some View {
        Text(self.contactInfoText)
            .font(.fluidSystem(size: 13))
            .foregroundStyle(self.theme.palette.primaryText)
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(self.theme.look.sheet)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(self.theme.look.edge.opacity(0.6), lineWidth: 1)
            )
    }

    private var contactInfoText: AttributedString {
        var text = AttributedString(AppLocalization.text("For privacy questions, contact our support team."))
        if let range = text.range(of: AppLocalization.text("support team")) {
            text[range].link = AppBrand.supportURL
            text[range].foregroundColor = self.theme.look.text
            text[range].underlineStyle = .single
        }

        return text
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(AppLocalization.text(text))
            .font(.fluidSystem(size: 12, weight: .semibold))
            .foregroundStyle(self.theme.look.text)
            .padding(.top, 4)
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("•")
                .foregroundStyle(self.theme.look.secondaryText)
            Text(AppBrand.text(text))
                .font(.fluidSystem(size: 13))
                .foregroundStyle(self.theme.palette.primaryText)
            Spacer(minLength: 0)
        }
    }
}
