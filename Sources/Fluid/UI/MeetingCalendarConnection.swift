import AppKit
import Combine
import EventKit
import SwiftUI

/// The chooser stays mounted when the first direct account connects so calendars can be selected.
struct MeetingCalendarConnectBanner: View {
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject var connection: MeetingCalendarConnection
    @Environment(\.theme) private var theme

    @State private var showsProviders = false

    static func isShown(connection: MeetingCalendarConnection, settings: SettingsStore = .shared) -> Bool {
        connection.hasLoaded && !connection.isConnected
            && (!settings.meetingCalendarPromptDismissed || connection.isBlockedByPermission)
    }

    var body: some View {
        Group {
            if self.connection.isConnected {
                if !self.connection.appleConnected && self.connection.selected.isEmpty {
                    let paused = !self.connection.needsSignIn.isEmpty
                    let detail = paused ? "Calendar access is paused. Disconnect the account and sign in again." : "Choose which calendars to read."
                    MeetingCalendarCard(title: AppLocalization.text("Next meeting"), detail: AppLocalization.text(detail)) {
                        Button(AppLocalization.text(paused ? "Manage calendars" : "Choose calendars")) { self.showsProviders = true }
                            .fluidAction()
                            .accessibilityIdentifier("meeting.calendar.manage")
                    }
                } else {
                    MeetingNextCalendarCard(connection: self.connection, excluded: self.settings.meetingCalendarDisabledIDs)
                        .id(self.connection.revision)
                        .id(self.connection.appleConnected)
                }
            } else if Self.isShown(connection: self.connection, settings: self.settings) {
                MeetingCalendarCard(title: AppLocalization.text("Next meeting"), detail: AppLocalization.text("See the next invite with a video meeting link.")) {
                    HStack(spacing: self.theme.metrics.spacing.sm) {
                        Button("Connect") { self.showsProviders = true }
                            .fluidAction()
                            .accessibilityHint("Choose a calendar provider")
                        if !self.connection.isBlockedByPermission {
                            FluidCloseButton(title: "Dismiss calendar prompt") { self.settings.meetingCalendarPromptDismissed = true }
                        }
                    }
                }
                .accessibilityIdentifier("meeting-calendar-connect-banner")
            }
        }
        .fluidPopup(isPresented: self.$showsProviders, size: .fitted) {
            MeetingCalendarProviderSheet(connection: self.connection)
        }
    }
}

struct MeetingCalendarProviderSheet: View {
    @ObservedObject var connection: MeetingCalendarConnection
    @Environment(\.fluidPopupClose) private var dismiss
    @Environment(\.theme) private var theme
    @State private var connectionFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
            HStack {
                Text("Connect a calendar")
                    .fluidText(.detailTitle)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                FluidCloseButton(title: "Close calendar chooser") { self.dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .help("Close")
            }

            if self.connection.accounts.isEmpty {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                    Text("Example meeting prompt")
                        .fluidText(.label)
                        .foregroundStyle(self.theme.look.secondaryText)
                    MeetingDetectionPromptExample()
                }
            }

            FluidSettingsGroup {
                FluidSettingsRow(
                    title: "Apple Calendar",
                    icon: Image("AppleCalendar"),
                    description: self.connection.access == .denied ? "Allow calendar access in macOS Privacy settings." : nil,
                    error: self.connectionFailed ? "Couldn’t connect. Try again." : nil
                ) {
                    Button(AppLocalization.text(self.appleActionTitle)) { self.chooseApple() }
                        .fluidAction(.primary)
                        .disabled(self.connection.isConnecting || self.connection.connecting != nil)
                        .accessibilityHint("Connect Apple Calendar on this Mac")
                }
            }
            if self.connection.accounts.isEmpty {
                MeetingDirectCalendarControls(connection: self.connection, showSelection: true)
            } else {
                ScrollView {
                    MeetingDirectCalendarControls(connection: self.connection, showSelection: true)
                }
                .frame(height: 340)
            }
        }
        .frame(width: MeetingDetectionPromptController.panelSize.width)
        .padding(self.theme.metrics.spacing.xl)
        .fixedSize(horizontal: false, vertical: true)
        .background(self.theme.look.sheet)
    }

    private var appleActionTitle: String {
        if self.connection.isConnecting { return "Connecting…" }
        return self.connection.access == .denied ? "Open Settings" : "Connect"
    }

    private func chooseApple() {
        self.connectionFailed = false
        if self.connection.access == .denied {
            self.connection.openPrivacySettings()
            return
        }
        Task {
            await self.connection.connect()
            if self.connection.appleConnected {
                self.dismiss()
            } else {
                self.connectionFailed = self.connection.access != .denied
            }
        }
    }
}

/// Keep the EventKit store alive while this view is open to receive changes from Calendar.
private actor NextMeetingReader {
    private lazy var store = EKEventStore()

    func read(from now: Date, until end: Date, excluding ids: Set<String>) -> MeetingInviteSummary? {
        guard !Task.isCancelled else { return nil }
        return EventKitMeetingCalendarProvider.next(in: self.store, from: now, until: end, excluding: ids)
    }
}

private struct MeetingNextCalendarCard: View {
    @ObservedObject var connection: MeetingCalendarConnection
    let excluded: Set<String>
    @State private var reader = NextMeetingReader()
    @State private var invite: MeetingInviteSummary?
    @State private var loadedFor: Request?
    /// The day the card was last read, so "Tomorrow" turns into "Today" at midnight.
    @State private var today = Calendar.current.startOfDay(for: Date())
    @State private var revision = 0

    private struct Request: Equatable {
        let excluded: Set<String>
        let revision: Int
    }

    var body: some View {
        MeetingNextMeetingContent(
            invite: self.invite,
            today: self.today,
            isLoading: self.loadedFor?.excluded != self.excluded,
            unavailable: !self.connection.unavailable.isEmpty
        )
            .onReceive(
                NotificationCenter.default.publisher(for: .EKEventStoreChanged)
                    .merge(with: NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
                    .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            ) { _ in self.revision &+= 1 }
            .task(id: Request(excluded: self.excluded, revision: self.revision)) {
                let calendar = Calendar.current
                let now = Date()
                let day = calendar.startOfDay(for: now)
                guard let end = calendar.date(byAdding: .day, value: 7, to: day),
                      let midnight = calendar.date(byAdding: .day, value: 1, to: day) else { return }
                let next: MeetingInviteSummary?
                if self.connection.accounts.isEmpty {
                    next = await self.reader.read(from: now, until: end, excluding: self.excluded)
                } else {
                    next = await self.connection.next(from: now, until: end)
                }
                guard !Task.isCancelled else { return }
                self.invite = next
                self.today = day
                self.loadedFor = Request(excluded: self.excluded, revision: self.revision)
                let refresh = self.connection.accounts.isEmpty ? midnight : now.addingTimeInterval(180)
                let nextChange = min(refresh, midnight, next?.start ?? midnight)
                do {
                    try await Task.sleep(for: .seconds(max(0, nextChange.timeIntervalSinceNow)))
                    try Task.checkCancellation()
                    self.revision &+= 1
                } catch {}
            }
    }
}

struct MeetingNextMeetingContent: View {
    let invite: MeetingInviteSummary?
    let today: Date
    let isLoading: Bool
    var unavailable = false

    var body: some View {
        MeetingCalendarCard(title: self.title, detail: self.detail)
            .accessibilityElement(children: .combine)
    }

    private var title: String {
        if self.isLoading || (self.invite == nil && self.unavailable) { return AppLocalization.text("Next meeting") }
        return self.invite?.title ?? AppLocalization.text("No upcoming meetings")
    }

    private var detail: String {
        if self.isLoading { return AppLocalization.text("Checking your calendar…") }
        if self.invite == nil && self.unavailable { return AppLocalization.text("Some calendars are unavailable. Check calendar settings.") }
        guard let invite else { return AppLocalization.text("No invites with a video meeting link in the next seven days.") }
        let time = (invite.start..<invite.end).formatted(Date.IntervalFormatStyle(date: .omitted, time: .shortened, locale: AppLocalization.locale))
        return AppLocalization.format("Next meeting · %@, %@", Self.dayLabel(for: invite.start, today: self.today), time)
    }

    /// Meetings are at most six days away, so a weekday alone is never ambiguous.
    static func dayLabel(for date: Date, today: Date, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: today) { return AppLocalization.text("Today") }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: today), calendar.isDate(date, inSameDayAs: tomorrow) { return AppLocalization.text("Tomorrow") }
        return date.formatted(Date.FormatStyle(locale: AppLocalization.locale, capitalizationContext: .beginningOfSentence).weekday(.wide))
    }
}

/// Shaped like the meeting rows below it: a tile, a title, and one quiet line. Every state is the
/// same height, so the list doesn't jump when the calendar loads.
private struct MeetingCalendarCard<Accessory: View>: View {
    let title: String
    let detail: String
    @ViewBuilder var accessory: () -> Accessory
    @Environment(\.theme) private var theme

    var body: some View {
        FluidSurfaceCard(padding: self.theme.metrics.spacing.md) {
            HStack(spacing: self.theme.metrics.spacing.md) {
                FluidGlyphTile(systemImage: "calendar", size: 36)
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                    Text(self.title)
                        .fluidText(.rowTitle)
                        .foregroundStyle(self.theme.look.text)
                        .lineLimit(2)
                        .help(self.title)
                    Text(self.detail)
                        .fluidText(.body)
                        .foregroundStyle(self.theme.look.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                self.accessory()
            }
        }
    }

}

private extension MeetingCalendarCard where Accessory == EmptyView {
    init(title: String, detail: String) {
        self.init(title: title, detail: detail) { EmptyView() }
    }
}
