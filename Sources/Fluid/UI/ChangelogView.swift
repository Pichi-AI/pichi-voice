import SwiftUI

struct ChangelogView: View {
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var interfaceLocale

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
            FluidScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
                    if let errorMessage {
                        Label(AppLocalization.text(errorMessage), systemImage: "wifi.exclamationmark")
                            .font(self.theme.typography.caption)
                            .foregroundStyle(self.theme.palette.warning)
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
                .fluidPageContent()
            }
        }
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
            .help(AppLocalization.text("Refresh changelog"))
            .accessibilityLabel(AppLocalization.text("Refresh changelog"))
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
        ThemedCard(style: .standard, hoverEffect: false) {
            HStack(spacing: self.theme.metrics.spacing.md) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading release notes...")
                    .font(self.theme.typography.body)
                    .foregroundStyle(self.theme.palette.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var emptyCard: some View {
        ThemedCard(style: .standard, hoverEffect: false) {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                Text("No changelog available")
                    .font(self.theme.typography.sectionTitle)
                    .foregroundStyle(self.theme.palette.primaryText)
                Text(AppBrand.text("FluidVoice could not load GitHub release notes right now."))
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(self.theme.palette.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var footer: some View {
        HStack {
            if let url = URL(string: "https://github.com/\(self.owner)/\(self.repo)/releases") {
                Link(destination: url) {
                    Label("View older release notes on GitHub", systemImage: "arrow.up.right.square")
                        .font(self.theme.typography.bodySmallStrong)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                }
                .fluidButton(.glass, size: .medium)
                .buttonHoverEffect()
            }
        }
        .frame(maxWidth: .infinity)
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
        ThemedCard(style: self.isLatest ? .prominent : .standard, hoverEffect: false) {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
                HStack(alignment: .top, spacing: self.theme.metrics.spacing.sm) {
                    VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                        HStack(spacing: self.theme.metrics.spacing.sm) {
                            Text(self.release.title)
                                .font(.fluidSystem(size: 17, weight: .semibold))
                                .foregroundStyle(self.theme.palette.primaryText)
                                .lineLimit(2)

                            if self.isLatest {
                                Text(AppLocalization.text("release.latest", defaultValue: "Latest"))
                                    .font(self.theme.typography.badge)
                                    .foregroundStyle(self.theme.palette.accentText)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        Capsule()
                                            .fill(self.theme.palette.elevatedCardBackground)
                                    )
                            }

                            if self.release.isPrerelease {
                                Text("Beta")
                                    .font(self.theme.typography.badge)
                                    .foregroundStyle(self.theme.palette.warning)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        Capsule()
                                            .fill(self.theme.palette.elevatedCardBackground)
                                    )
                            }
                        }

                        if let metadataText = self.metadataText {
                            Text(metadataText)
                                .font(self.theme.typography.bodySmall)
                                .foregroundStyle(self.theme.palette.secondaryText)
                        }
                    }

                    Spacer()

                    if let url = self.release.url {
                        Link(destination: url) {
                            Image(systemName: "arrow.up.right")
                                .font(self.theme.typography.captionStrong)
                                .padding(7)
                        }
                        .buttonStyle(.borderless)
                        .help(AppLocalization.text("Open this release on GitHub"))
                    }
                }

                let blocks = self.noteBlocks
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                        ChangelogNoteBlock(block: block, theme: self.theme)
                            .padding(.top, self.spacingAbove(block, at: index))
                            .id(Position(release: self.release, index: index))
                    }
                }
                // Keeps note lines near 80 characters at 14pt.
                .frame(maxWidth: 580, alignment: .leading)
                .environment(\.openURL, OpenURLAction { self.openLink($0, in: blocks) })
            }
        }
    }

    /// Headings after the first one open a new section of the notes.
    private func spacingAbove(_ block: ChangelogNote, at index: Int) -> CGFloat {
        guard index > 0, case .heading = block.kind else { return 0 }
        return self.theme.metrics.spacing.lg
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
                .font(level <= 2 ? self.theme.typography.sectionTitle : self.theme.typography.bodyStrong)
                .foregroundStyle(self.theme.palette.primaryText)
                .accessibilityAddTraits(.isHeader)
        case .bullet:
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(verbatim: "•")
                    .font(self.theme.typography.body)
                    .foregroundStyle(self.theme.palette.tertiaryText)
                self.noteText
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .paragraph:
            if self.block.isSectionNavigation {
                HStack(spacing: 0) {
                    ForEach(Array(self.block.text.runs.enumerated()), id: \.offset) { _, run in
                        let label = String(self.block.text[run.range].characters)
                        if let url = run.link {
                            Link(destination: url) { Text(verbatim: label) }
                                .buttonStyle(.borderless)
                        } else {
                            Text(verbatim: label)
                                .foregroundStyle(self.theme.palette.secondaryText)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .font(self.theme.typography.bodySmall)
            } else {
                self.noteText
            }
        case .divider:
            Divider().accessibilityHidden(true)
        }
    }

    private var noteText: some View {
        Text(Self.emphasizingLeadIn(self.block.text))
            .font(self.theme.typography.body)
            .foregroundStyle(self.theme.palette.primaryText.opacity(0.88))
            .lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Bolds a short "Feature name:" lead-in so a long list can be scanned by name.
    /// Pichi notes arrive parsed, so a styled or linked lead-in is left as written.
    static func emphasizingLeadIn(_ text: AttributedString) -> AttributedString {
        guard let colon = text.range(of: ": ") else { return text }
        let leadIn = text[..<colon.lowerBound]
        guard leadIn.characters.count <= 40,
              !leadIn.characters.contains(where: { "*`[.".contains($0) }),
              !leadIn.runs.contains(where: { $0.inlinePresentationIntent != nil || $0.link != nil })
        else { return text }
        var emphasized = text
        emphasized[..<text.characters.index(after: colon.lowerBound)].inlinePresentationIntent = .stronglyEmphasized
        return emphasized
    }
}

#Preview {
    ChangelogView()
        .environment(\.theme, AppTheme.dark)
}
