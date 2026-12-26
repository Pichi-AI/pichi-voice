import SwiftUI

/// Grouped search results shown in place of the sidebar sections while the search
/// box has text. Each category independently toggles between a preview and all hits.
struct AppSearchResultsView: View {
    static let rowsPerGroup = 5

    @ObservedObject var service: AppSearchService
    @Binding var cursor: AppSearchHit.Target?
    @Binding var expanded: Set<AppSearchKind>
    let open: (AppSearchHit) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The rows on screen, in order, for keyboard movement.
    static func visibleHits(_ groups: [AppSearchGroup], expanded: Set<AppSearchKind>) -> [AppSearchHit] {
        groups.flatMap { group in
            expanded.contains(group.kind) ? group.hits : Array(group.hits.prefix(self.rowsPerGroup))
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                if self.service.isSearching {
                    Text("Searching…")
                        .font(self.theme.typography.sidebarItem)
                        .foregroundStyle(self.theme.palette.secondaryText)
                        .padding(.horizontal, self.theme.metrics.spacing.md)
                } else if let error = self.service.searchError {
                    VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                        Text(error)
                            .font(self.theme.typography.sidebarItem)
                            .foregroundStyle(self.theme.palette.secondaryText)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Retry") { self.service.retry() }
                            .buttonStyle(.plain)
                            .font(self.theme.typography.sidebarItem)
                            .foregroundStyle(self.theme.look.text)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, self.theme.metrics.spacing.md)
                } else if self.service.groups.isEmpty {
                    Text("No results")
                        .font(self.theme.typography.sidebarItem)
                        .foregroundStyle(self.theme.palette.secondaryText)
                        .padding(.horizontal, self.theme.metrics.spacing.md)
                }
                ForEach(self.service.groups) { group in
                    Section {
                        let shown = self.expanded.contains(group.kind) ? group.hits : Array(group.hits.prefix(Self.rowsPerGroup))
                        ForEach(shown) { hit in
                            self.row(hit)
                        }
                        if group.hits.count > Self.rowsPerGroup {
                            Button {
                                let wasExpanded = self.expanded.contains(group.kind)
                                self.toggle(group)
                                if wasExpanded { proxy.scrollTo(group.kind, anchor: .top) }
                            } label: {
                                Text(self.expanded.contains(group.kind) ? AppLocalization.text("Show less") : AppLocalization.format("Show more (%lld)", group.hits.count - Self.rowsPerGroup))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                    .padding(.vertical, self.theme.metrics.spacing.xs / 2)
                            }
                            .buttonStyle(.plain)
                            .font(self.theme.typography.sidebarItem)
                            .foregroundStyle(self.theme.look.secondaryText)
                            .sidebarOptionHover(isSelected: false, reduceMotion: self.reduceMotion)
                            .accessibilityLabel(AppLocalization.format(self.expanded.contains(group.kind) ? "Show fewer %@ results" : "Show all %@ results", AppLocalization.text(group.kind.title)))
                        }
                    } header: {
                        self.groupHeader(group)
                            .id(group.kind)
                    }
                }
            }
            .listStyle(.sidebar)
            // The sidebar list paints a see-through material that shows the desktop behind the
            // window; the sidebar's own solid color shows instead, as under the page list.
            .scrollContentBackground(.hidden)
            .accentColor(self.theme.palette.accent)
            .onChange(of: self.cursor) { _, target in
                target.map { proxy.scrollTo($0) }
            }
        }
    }

    @ViewBuilder
    private func groupHeader(_ group: AppSearchGroup) -> some View {
        if group.hits.count > Self.rowsPerGroup {
            Button { self.toggle(group) } label: {
                HStack(spacing: self.theme.metrics.spacing.xs) {
                    Text(AppLocalization.text(group.kind.title))
                    Image(systemName: self.expanded.contains(group.kind) ? "chevron.down" : "chevron.right")
                        .imageScale(.small)
                    Spacer(minLength: 0)
                }
                .font(self.theme.typography.sidebarSection)
                .foregroundStyle(self.theme.palette.secondaryText)
                .padding(.vertical, self.theme.metrics.spacing.xs / 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .sidebarOptionHover(isSelected: false, reduceMotion: self.reduceMotion)
            .accessibilityLabel(AppLocalization.format("%@ results", AppLocalization.text(group.kind.title)))
            .accessibilityValue(self.expanded.contains(group.kind) ? AppLocalization.format("Expanded, %lld results", group.hits.count) : AppLocalization.format("Showing %lld of %lld results", Self.rowsPerGroup, group.hits.count))
            .accessibilityHint(AppLocalization.text(self.expanded.contains(group.kind) ? "Show fewer results" : "Show all results"))
        } else {
            Text(AppLocalization.text(group.kind.title))
                .font(self.theme.typography.sidebarSection)
                .foregroundStyle(self.theme.palette.secondaryText)
        }
    }

    private func toggle(_ group: AppSearchGroup) {
        guard group.hits.count > Self.rowsPerGroup else { return }
        if self.expanded.remove(group.kind) == nil {
            self.expanded.insert(group.kind)
        } else if let cursor = self.cursor,
                  group.hits.dropFirst(Self.rowsPerGroup).contains(where: { $0.target == cursor })
        {
            self.cursor = nil
        }
    }

    /// Only the settings index contains localization keys. A note with the same title is user data.
    static func displayTitle(_ hit: AppSearchHit) -> String {
        hit.kind == .settings ? AppLocalization.text(hit.title) : hit.title
    }

    private func row(_ hit: AppSearchHit) -> some View {
        let isSelected = self.cursor == hit.target
        return Button {
            self.open(hit)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                // Pichi: the selected row has the accent fill, so its ink is the accent's own.
                Text(verbatim: Self.displayTitle(hit))
                    .font(self.theme.typography.sidebarItem)
                    .foregroundStyle(isSelected ? self.theme.palette.accentForeground : self.theme.look.text)
                    .lineLimit(1)
                Text(hit.snippet)
                    .font(.fluidSystem(.caption))
                    .foregroundStyle(isSelected ? self.theme.palette.accentForeground : self.theme.look.secondaryText)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .padding(.vertical, self.theme.metrics.spacing.xs / 2)
        }
        .buttonStyle(.plain)
        .onHover {
            if $0 {
                self.cursor = hit.target
            }
        }
        .sidebarOptionHover(isSelected: isSelected, reduceMotion: self.reduceMotion)
        .id(hit.id)
    }
}
