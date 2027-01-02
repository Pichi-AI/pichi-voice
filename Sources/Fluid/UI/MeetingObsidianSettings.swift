import AppKit
import SwiftUI

struct MeetingObsidianSettings: View {
    @ObservedObject private var settings: SettingsStore
    @ObservedObject private var exporter: MeetingExporter
    private let present: (NSOpenPanel) -> URL?
    @Environment(\.theme) private var theme
    @State private var isExpanded = false
    @State private var missingFolder: String?

    init() {
        self.init(settings: .shared, exporter: .shared) { $0.runModal() == .OK ? $0.url : nil }
    }

    init(settings: SettingsStore, exporter: MeetingExporter, present: @escaping (NSOpenPanel) -> URL?) {
        self.settings = settings
        self.exporter = exporter
        self.present = present
    }

    private var preferences: MeetingExportPreferences {
        get { self.settings.meetingExportPreferences[ObsidianMeetingExportDestination.destinationID] ?? .init() }
        nonmutating set { self.settings.meetingExportPreferences[ObsidianMeetingExportDestination.destinationID] = newValue }
    }

    var body: some View {
        DisclosureGroup(isExpanded: self.$isExpanded) {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
                Text("Each meeting becomes one note, named after the meeting, with a section for everything you turn on. Text you change in Obsidian is never overwritten.")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                FluidHairline()
                self.folderRow
                ForEach(MeetingExportItem.allCases) { item in
                    FluidHairline()
                    self.row(item)
                }
            }
            .padding(.top, self.theme.metrics.spacing.sm)
        } label: {
            self.header
        }
        .disclosureGroupStyle(FluidDisclosureGroupStyle())
        .task(id: self.preferences.enabledItems.isEmpty ? nil : self.preferences.target) {
            self.missingFolder = nil
            guard !self.preferences.enabledItems.isEmpty, let folder = self.preferences.target else { return }
            let reachable = await Task.detached(priority: .utility) { FileManager.default.isReadableFile(atPath: folder) }.value
            if !Task.isCancelled, !reachable { self.missingFolder = folder }
        }
    }

    private var header: some View {
        let enabled = MeetingExportItem.allCases.filter { self.preferences.enabledItems.contains($0) }
        return HStack(spacing: self.theme.metrics.spacing.md) {
            Image("Export_Obsidian")
                .resizable()
                .scaledToFit()
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                Text("Obsidian")
                    .fluidText(.rowTitle)
                    .foregroundStyle(self.theme.look.text)
                if !enabled.isEmpty, self.problem != nil {
                    FluidWarningLabel(AppLocalization.text("Needs attention"))
                } else {
                    Text(enabled.isEmpty ? AppLocalization.text("Off") : AppLocalization.format(
                        "Exports %@", enabled.map { AppLocalization.text($0.title).lowercased(with: AppLocalization.locale) }.joined(separator: ", ")
                    ))
                        .fluidText(.label)
                        .foregroundStyle(self.theme.look.secondaryText)
                }
            }
        }
    }

    private var problem: String? {
        guard let folder = self.preferences.target else { return AppLocalization.text("Choose a folder to start exporting.") }
        if let failure = self.exporter.failures[ObsidianMeetingExportDestination.destinationID] {
            return AppLocalization.format("The last export failed. %@", failure)
        }
        return folder == self.missingFolder ? AppLocalization.text("This folder can’t be found. Choose another to keep exporting.") : nil
    }

    private var folderRow: some View {
        let folder = self.preferences.target
        return VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            HStack(spacing: self.theme.metrics.spacing.lg) {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                    Text("Folder")
                        .fluidText(.rowTitle)
                        .foregroundStyle(self.theme.look.text)
                    Text(folder.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? AppLocalization.text("Not chosen"))
                        .fluidText(.label)
                        .foregroundStyle(self.theme.look.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(folder ?? "")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button(AppLocalization.text(folder == nil ? "Choose folder" : "Change folder")) { self.chooseFolder() }
                    .fluidAction()
                    .fixedSize()
            }
            if !self.preferences.enabledItems.isEmpty, let problem = self.problem {
                FluidWarningLabel(problem)
            }
        }
    }

    private func row(_ item: MeetingExportItem) -> some View {
        HStack(alignment: .center, spacing: self.theme.metrics.spacing.lg) {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                Text(AppLocalization.text(item.title))
                    .fluidText(.rowTitle)
                    .foregroundStyle(self.theme.look.text)
                Text(AppLocalization.text(item == .summary ? "Added when a summary is generated" : "Added when a meeting ends"))
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Toggle(AppLocalization.format("Export %@", AppLocalization.text(item.title).lowercased(with: AppLocalization.locale)), isOn: Binding(
                get: { self.preferences.enabledItems.contains(item) },
                set: { self.setEnabled($0, item) }
            ))
            .labelsHidden()
            .fluidSwitch()
            .fixedSize()
        }
    }

    private func setEnabled(_ isOn: Bool, _ item: MeetingExportItem) {
        if isOn {
            guard self.preferences.target != nil || self.chooseFolder() else { return }
            self.preferences.enabledItems.insert(item)
        } else {
            self.preferences.enabledItems.remove(item)
        }
    }

    @discardableResult
    private func chooseFolder() -> Bool {
        let profile = PrivateProfileStorage.current
        guard PrivateProfileStorage.acceptsNewWork else { return false }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = AppLocalization.text("Choose")
        panel.message = AppLocalization.text("Choose a folder in your Obsidian vault for meeting notes.")
        if let folder = self.preferences.target {
            panel.directoryURL = URL(fileURLWithPath: folder)
        }
        guard let url = self.present(panel), PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(profile) else { return false }
        self.preferences.target = url.path
        return true
    }
}
