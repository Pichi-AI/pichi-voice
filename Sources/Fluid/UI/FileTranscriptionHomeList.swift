import SwiftUI

struct FileTranscriptDaySection: Identifiable {
    let date: Date
    let entries: [FileTranscriptionEntry]
    var id: Date {
        self.date
    }

    var title: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(self.date) { return AppLocalization.text("Today") }
        if calendar.isDateInYesterday(self.date) { return AppLocalization.text("Yesterday") }
        return self.date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(AppLocalization.locale))
    }

    /// Rows under a day header show their time in the interface locale, never the system one.
    static func time(of date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(AppLocalization.locale))
    }
}

/// The library only renders short previews. Transcript text is created after opening a document.
struct FileTranscriptionHomeList: View {
    let sections: [FileTranscriptDaySection]
    let previews: [UUID: String]
    let isSearching: Bool
    let onOpen: (FileTranscriptionEntry) -> Void
    let onRename: (UUID, String) -> Void
    let onCopy: (FileTranscriptionEntry) -> Void
    let onExport: (FileTranscriptionEntry, FileTranscriptionView.ExportFormat) -> Void
    let onDelete: (FileTranscriptionEntry) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var renamingEntry: FileTranscriptionEntry?
    @State private var renameDraft = ""

    var body: some View {
        Group {
            if self.sections.isEmpty {
                ContentUnavailableView(
                    self.isSearching ? "No matching transcripts" : "No transcripts yet",
                    systemImage: self.isSearching ? "magnifyingglass" : "doc.text",
                    description: Text(
                        self.isSearching
                            ? "Try a filename or words from the transcript."
                            : "Choose an audio or video file to create your first transcript."
                    )
                )
            } else {
                self.library
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Behind a page the list is disabled, its alert with it, and an alert nobody can close blocks the window.
        // A row's menu that was open when the page came can still ask for one.
        .onChange(of: self.renamingEntry != nil && !self.isEnabled) { _, isBlocked in
            if isBlocked { self.renamingEntry = nil }
        }
        .alert("Rename transcript", isPresented: Binding(
            get: { self.renamingEntry != nil && self.isEnabled },
            set: { if !$0 { self.renamingEntry = nil } }
        )) {
            // SwiftUI leaves the field of an alert empty from the second time on, unless the field is a new one.
            TextField("Transcript title", text: self.$renameDraft)
                .id(self.renamingEntry?.id)
            Button("Cancel", role: .cancel) { self.renamingEntry = nil }
            Button("Rename") {
                if let entry = self.renamingEntry {
                    self.onRename(entry.id, self.renameDraft)
                }
                self.renamingEntry = nil
            }
            .disabled(self.renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var library: some View {
        FluidScrollView {
            LazyVStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                ForEach(self.sections) { section in
                    Section {
                        ForEach(section.entries) { entry in
                            self.row(entry)
                                .id(entry.id)
                        }
                    } header: {
                        Text(section.title)
                            .font(self.theme.typography.caption)
                            .foregroundStyle(self.theme.palette.secondaryText)
                            .padding(.horizontal, self.theme.metrics.spacing.md)
                            .padding(.top, self.theme.metrics.spacing.lg)
                            .padding(.bottom, self.theme.metrics.spacing.xs)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
            }
            .padding(.horizontal, FluidPageLayout.inset - self.theme.metrics.spacing.md)
            .padding(.bottom, FluidPageLayout.inset)
        }
        .scrollIndicators(.visible, axes: .vertical)
    }

    private func row(_ entry: FileTranscriptionEntry) -> some View {
        Button { self.onOpen(entry) } label: {
            HStack(alignment: .top, spacing: self.theme.metrics.spacing.md) {
                Image(systemName: "doc.text")
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .frame(width: 18, height: 22)
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                    Text(entry.displayTitle)
                        .font(self.theme.typography.bodyStrong)
                        .foregroundStyle(self.theme.palette.primaryText)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    HStack(spacing: self.theme.metrics.spacing.sm) {
                        Text(FileTranscriptDaySection.time(of: entry.timestamp))
                        Text("·")
                        Text(Duration.seconds(entry.duration).formatted(.time(pattern: .hourMinuteSecond)))
                        if !entry.speakerSegments.isEmpty {
                            Image(systemName: "person.2")
                                .accessibilityLabel("Speaker labels")
                        }
                        if let origin = entry.requestedBy {
                            Text("·")
                            Label(origin.title, systemImage: origin.symbol)
                                .labelStyle(.titleAndIcon)
                                .help(AppLocalization.format("Transcribed by: %@", origin.title))
                        }
                    }
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .lineLimit(1)
                    Text(self.previews[entry.id] ?? "")
                        .font(self.theme.typography.bodySmall)
                        .foregroundStyle(self.theme.palette.secondaryText)
                        .lineLimit(1)
                }
                .padding(.trailing, self.theme.metrics.spacing.xxl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .multilineTextAlignment(.leading)
            .padding(self.theme.metrics.spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .meetingHoverFeedback(cornerRadius: self.theme.metrics.corners.md)
        .accessibilityHint("Open the full transcript")
        .contextMenu { self.actions(for: entry) }
        .overlay(alignment: .trailing) {
            Menu { self.actions(for: entry) } label: {
                // Pichi: the name stands on the symbol, as in the list of meetings.
                Image(systemName: "ellipsis")
                    .accessibilityLabel("Actions for \(entry.displayTitle)")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .meetingHoverFeedback()
            .padding(.trailing, self.theme.metrics.spacing.sm)
        }
    }

    @ViewBuilder
    private func actions(for entry: FileTranscriptionEntry) -> some View {
        Button("Rename…", systemImage: "pencil") {
            self.renameDraft = entry.displayTitle
            self.renamingEntry = entry
        }
        Button("Copy transcript", systemImage: "doc.on.doc") { self.onCopy(entry) }
        Menu("Export transcript", systemImage: "square.and.arrow.up") {
            ForEach(FileTranscriptionView.ExportFormat.allCases, id: \.self) { format in
                Button(AppLocalization.text(format.rawValue)) { self.onExport(entry, format) }
            }
        }
        Divider()
        Button("Delete transcript…", systemImage: "trash", role: .destructive) { self.onDelete(entry) }
    }
}
