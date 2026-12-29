#if os(macOS)
import SwiftUI

struct MeetingZoomOwnNamesSettings: View {
    @ObservedObject private var settings: SettingsStore
    @Environment(\.theme) private var theme
    @State private var draft = ""

    init(settings: SettingsStore? = nil) {
        self._settings = ObservedObject(wrappedValue: settings ?? .shared)
    }

    private var names: [String] { self.settings.meetingZoomOwnNames }

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            Text(AppLocalization.text("Your name in calls"))
                .font(self.theme.typography.bodyStrong)
                .foregroundStyle(self.theme.palette.primaryText)
            Text(AppLocalization.text("The name other people see for you in Zoom, Google Meet and Telemost. The app uses it to tell you apart from the people you talk to. The app can add your Zoom name by itself. The name stays on this device."))
                .font(self.theme.typography.bodySmall)
                .foregroundStyle(self.theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(self.names, id: \.self) { name in
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    Text(verbatim: name).font(self.theme.typography.body)
                    Spacer()
                    Button(AppLocalization.text("Remove")) { self.settings.removeMeetingZoomOwnName(name) }
                        .fluidAction()
                }
            }
            if self.names.count < SettingsStore.maximumMeetingZoomOwnNames {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    FluidTextField(AppLocalization.text("Name in the call"), text: self.$draft)
                        .onSubmit(self.add)
                        .accessibilityIdentifier("meetingZoomOwnNames.field")
                    Button(AppLocalization.text("Add"), action: self.add)
                        .fluidAction()
                        .disabled(self.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("meetingZoomOwnNames.add")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.meetingZoomOwnNames")
    }

    private func add() {
        if self.settings.addMeetingZoomOwnName(self.draft) { self.draft = "" }
    }
}
#endif
