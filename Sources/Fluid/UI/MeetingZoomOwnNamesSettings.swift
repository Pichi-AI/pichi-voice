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
            Text(AppLocalization.text("Your name in Zoom"))
                .font(self.theme.typography.bodyStrong)
                .foregroundStyle(self.theme.palette.primaryText)
            Text(AppLocalization.text("The name other people see for you in Zoom. In a call of two, it tells the app which name belongs to the other person. The app can also add it by itself. It stays on this device."))
                .font(self.theme.typography.bodySmall)
                .foregroundStyle(self.theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(self.names, id: \.self) { name in
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    Text(verbatim: name).font(self.theme.typography.body)
                    Spacer()
                    Button(AppLocalization.text("Remove")) { self.settings.removeMeetingZoomOwnName(name) }
                        .buttonStyle(.bordered)
                }
            }
            if self.names.count < SettingsStore.maximumMeetingZoomOwnNames {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    TextField(AppLocalization.text("Name in Zoom"), text: self.$draft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(self.add)
                        .accessibilityIdentifier("meetingZoomOwnNames.field")
                    Button(AppLocalization.text("Add"), action: self.add)
                        .buttonStyle(.bordered)
                        .disabled(self.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("meetingZoomOwnNames.add")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.meetingZoomOwnNames")
    }

    private func add() {
        self.settings.addMeetingZoomOwnName(self.draft)
        self.draft = ""
    }
}
#endif
