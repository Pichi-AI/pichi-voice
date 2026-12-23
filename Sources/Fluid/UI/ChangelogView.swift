import SwiftUI

struct ChangelogView: View {
    @Environment(\.theme) private var theme

    @State private var releases: [SimpleUpdater.ReleaseNote] = []
    @State private var isRefreshing = false
    @State private var errorMessage: String?
    @State private var lastRefresh: Date?
    @State private var releasesChannel: String?
    @State private var refreshTask: Task<Void, Never>?

    private let owner = AppBrand.repositoryOwner
    private let repo = AppBrand.repositoryName
    private let releaseLimit = 3

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
                    if let errorMessage {
                        Label(AppLocalization.text(errorMessage), systemImage: "wifi.exclamationmark")
                            .fluidText(.label)
                            .foregroundStyle(self.theme.look.text)
                    }

                    if self.releases.isEmpty, self.isRefreshing {
                        self.loadingCard
                    } else if self.releases.isEmpty {
                        self.emptyCard
                    } else {
                        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
                            ForEach(Array(self.releases.enumerated()), id: \.element) { index, release in
                                ChangelogReleaseCard(
                                    release: release,
                                    isLatest: index == 0,
                                    theme: self.theme,
                                    scrollTo: { proxy.scrollTo($0, anchor: .top) }
                                )
                            }
                        }
                    }

                    self.footer
                }
                .fluidPageContent(width: .reading)
            }
        }
        .fluidCanvas()
        .fluidPageActions {
            Button {
                Task { await self.refreshReleases(force: true) }
            } label: {
                ZStack {
                    Image(systemName: "arrow.clockwise")
                        .fluidToolbarIcon()
                        .opacity(self.isRefreshing ? 0 : 1)
                    if self.isRefreshing { ProgressView().controlSize(.small) }
                }
                .frame(width: 22, height: 22)
            }
            .disabled(self.isRefreshing)
            .help("Refresh changelog")
            .accessibilityLabel("Refresh changelog")
        }
        .onAppear { self.loadCachedReleasesIfChannelChanged() }
        .onFluidPagePresented {
            self.loadCachedReleasesIfChannelChanged()
            self.refreshTask?.cancel()
            self.refreshTask = Task {
                if !self.releases.isEmpty {
                    // Saved notes are on screen, so the network result can wait for the page to settle.
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                }
                await self.refreshReleases()
            }
        }
        .onDisappear { self.refreshTask?.cancel() }
    }

    private var loadingCard: some View {
        FluidSurfaceCard(padding: self.theme.metrics.spacing.xl) {
            HStack(spacing: self.theme.metrics.spacing.md) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading release notes...")
                    .fluidText(.body)
                    .foregroundStyle(self.theme.look.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var emptyCard: some View {
        FluidSurfaceCard(padding: self.theme.metrics.spacing.xl) {
            VStack(alignment: .leading, spacing: 2) {
                Text("No changelog available")
                    .fluidText(.groupTitle)
                    .foregroundStyle(self.theme.look.text)
                Text(AppBrand.text("FluidVoice could not load GitHub release notes right now."))
                    .fluidText(.body)
                    .foregroundStyle(self.theme.look.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var footer: some View {
        HStack {
            if let url = URL(string: "https://github.com/\(self.owner)/\(self.repo)/releases") {
                Link("View older release notes on GitHub", destination: url)
                    .fluidAction()
            }

            Spacer()
        }
    }

    /// The page stays built across visits, so a beta setting change must replace the notes on screen.
    private func loadCachedReleasesIfChannelChanged() {
        let channel = Self.currentChannel
        guard self.releasesChannel != channel else { return }
        self.releasesChannel = channel
        self.lastRefresh = nil
        self.errorMessage = nil
        let cache = UserDefaults.standard.data(forKey: Self.cacheKey(for: channel))
            .flatMap { try? JSONDecoder().decode(ChangelogCache.self, from: $0) }
        self.releases = Array((cache?.releases ?? []).prefix(self.releaseLimit))
    }

    private func refreshReleases(force: Bool = false) async {
        guard !self.isRefreshing else { return }
        // Cached pages reappear often, and each refresh can re-render every release note.
        if !force, let lastRefresh = self.lastRefresh, Date().timeIntervalSince(lastRefresh) < 600 { return }

        self.loadCachedReleasesIfChannelChanged()
        let channel = Self.currentChannel
        self.isRefreshing = true
        self.errorMessage = nil

        do {
            let fetched = try await SimpleUpdater.shared.fetchRecentReleaseNotes(
                owner: self.owner,
                repo: self.repo,
                limit: self.releaseLimit,
                includePrerelease: channel == "beta"
            )
            let limitedReleases = Array(fetched.prefix(self.releaseLimit))
            self.saveCachedReleases(limitedReleases, channel: channel)
            if self.releasesChannel == channel {
                if limitedReleases != self.releases { self.releases = limitedReleases }
                self.lastRefresh = Date()
            }
        } catch {
            if self.releases.isEmpty {
                self.errorMessage = "Unable to load release notes."
            } else {
                self.errorMessage = "Showing saved release notes. Refresh failed."
            }
        }

        self.isRefreshing = false
    }

    private func saveCachedReleases(_ releases: [SimpleUpdater.ReleaseNote], channel: String) {
        let cache = ChangelogCache(releases: releases, savedAt: Date())
        guard let data = try? JSONEncoder().encode(cache) else { return }
        UserDefaults.standard.set(data, forKey: Self.cacheKey(for: channel))
    }

    private static var currentChannel: String {
        SettingsStore.shared.betaReleasesEnabled ? "beta" : "stable"
    }

    private static func cacheKey(for channel: String) -> String {
        "FluidVoiceChangelogCache.\(channel)"
    }
}

private struct ChangelogCache: Codable {
    let releases: [SimpleUpdater.ReleaseNote]
    let savedAt: Date
}

struct ChangelogReleaseCard: View {
    @Environment(\.locale) private var interfaceLocale
    let release: SimpleUpdater.ReleaseNote
    let isLatest: Bool
    let theme: AppTheme
    let scrollTo: (Position) -> Void

    struct Position: Hashable {
        let release: SimpleUpdater.ReleaseNote
        let index: Int
    }

    var body: some View {
        // The newest release is what people come here for, so it leads the page.
        FluidSurfaceCard(padding: self.theme.metrics.spacing.xl) {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
                HStack(alignment: .firstTextBaseline, spacing: self.theme.metrics.spacing.sm) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: self.theme.metrics.spacing.sm) {
                            Text(self.release.title)
                                .fluidText(.groupTitle)
                                .foregroundStyle(self.theme.look.text)
                                .lineLimit(2)

                            if self.isLatest {
                                FluidChip(text: AppLocalization.text("release.latest", defaultValue: "Latest"))
                            }

                            if self.release.isPrerelease {
                                FluidChip(text: "Beta", style: .outlined)
                            }
                        }

                        if let metadataText = self.metadataText {
                            Text(metadataText)
                                .fluidText(.label)
                                .foregroundStyle(self.theme.look.tertiaryText)
                        }
                    }

                    Spacer()

                    if let url = self.release.url {
                        Link(destination: url) {
                            Image(systemName: "arrow.up.right")
                                .font(.fluidSystem(size: 12, weight: .semibold))
                        }
                        .fluidGlassAction(circular: true, quiet: true)
                        .help("Open this release on GitHub")
                        .accessibilityLabel("Open this release on GitHub")
                    }
                }

                let blocks = self.noteBlocks
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                        ChangelogNoteBlock(block: block, theme: self.theme)
                            .id(Position(release: self.release, index: index))
                    }
                }
                .environment(\.openURL, OpenURLAction { self.openLink($0, in: blocks) })
            }
        }
        .fluidLeadGlow(isOn: self.isLatest)
    }

    private var metadataText: String? {
        Self.metadataText(for: self.release, locale: self.interfaceLocale)
    }

    /// Pichi: the version and release date in the interface language.
    static func metadataText(for release: SimpleUpdater.ReleaseNote, locale: Locale) -> String? {
        let showsVersion = !release.title.contains(release.version)
        guard let publishedAt = release.publishedAt else {
            return showsVersion ? release.version : nil
        }
        let date = publishedAt.formatted(Date.FormatStyle(date: .long, time: .omitted).locale(locale))
        return showsVersion
            ? AppLocalization.format("Version %@, released %@", release.version, date)
            : AppLocalization.format("Released %@", date)
    }

    var noteBlocks: [ChangelogNote] {
        ChangelogNote.make(
            from: self.release.notes,
            releaseTitle: self.release.title,
            version: self.release.version
        )
    }

    enum LinkTarget: Equatable {
        case note(Int)
        case web(URL)
        case discarded
    }

    /// Release bodies come from the network, so only an in-page anchor or an http(s) page may be opened.
    /// Any other scheme (file, custom app schemes, mail) is discarded instead of handed to the system.
    func linkTarget(_ url: URL, in blocks: [ChangelogNote]) -> LinkTarget {
        guard url.relativeString.hasPrefix("#"), let fragment = url.fragment(percentEncoded: false) else {
            return Self.isWebPage(url) ? .web(url) : .discarded
        }
        if let index = blocks.firstIndex(where: { $0.anchor == fragment }) { return .note(index) }
        guard let releaseURL = self.release.url,
              let target = URL(string: url.relativeString, relativeTo: releaseURL)?.absoluteURL,
              Self.isWebPage(target) else { return .discarded }
        return .web(target)
    }

    func openLink(_ url: URL, in blocks: [ChangelogNote]) -> OpenURLAction.Result {
        switch self.linkTarget(url, in: blocks) {
        case let .note(index):
            self.scrollTo(Position(release: self.release, index: index))
            return .handled
        case let .web(target):
            return .systemAction(target)
        case .discarded:
            return .discarded
        }
    }

    private static func isWebPage(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        return url.host?.isEmpty == false
    }
}

struct ChangelogNoteBlock: View {
    let block: ChangelogNote
    let theme: AppTheme

    var body: some View {
        switch self.block.kind {
        case let .heading(level):
            Text(self.block.text)
                .fluidText(level <= 2 ? .groupTitle : .rowTitle)
                .foregroundStyle(self.theme.look.text)
                .padding(.top, self.theme.metrics.spacing.sm)
                .accessibilityAddTraits(.isHeader)
        case .bullet, .paragraph:
            if self.block.isSectionNavigation {
                HStack(spacing: 0) {
                    ForEach(Array(self.block.text.runs.enumerated()), id: \.offset) { _, run in
                        let label = String(self.block.text[run.range].characters)
                        if let url = run.link {
                            Link(destination: url) { Text(verbatim: label) }
                                .buttonStyle(.borderless)
                        } else {
                            Text(verbatim: label)
                                .foregroundStyle(self.theme.look.tertiaryText)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .fluidText(.body)
            } else {
                // Each note is its own line; the look has no decorative bullets.
                Text(self.block.text)
                    .fluidText(.body)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .divider:
            FluidHairline().accessibilityHidden(true)
        }
    }
}

#Preview {
    ChangelogView()
        .environment(\.theme, AppTheme.dark)
}
