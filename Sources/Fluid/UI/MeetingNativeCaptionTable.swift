#if os(iOS)
import SwiftUI
import UIKit

extension EnvironmentValues {
    /// Hears where the live text is being read after each scroll: the time of the first visible
    /// paragraph, or nil at the newest words.
    @Entry var liveTranscriptPlace: ((TimeInterval?) -> Void)?
}

/// UIKit owns only the viewport. Composition, protected text and the shared row views
/// remain unchanged; stable cells give native text a measured scrolling extent.
struct MeetingNativeCaptionTable: UIViewRepresentable {
    let rows: [MeetingLiveBubbleComposer.Row]
    let paragraphs: [MeetingLiveCaptionParagraphs.Paragraph]
    let revision: UInt64?
    let textSize: DynamicTypeSize
    let documentStyle: Bool
    let pending: MeetingPendingSpeechSnapshot
    let separatePending: MeetingPendingSpeechSnapshot
    let hidesPartialFromAccessibility: Bool
    @Binding var isPinned: Bool
    @Environment(\.self) private var environment

    private var hostedEnvironment: EnvironmentValues {
        var values = self.environment
        values.dynamicTypeSize = self.textSize
        return values
    }

    private enum Item: Equatable {
        case paragraph(MeetingLiveCaptionParagraphs.Paragraph)
        case bubble(MeetingLiveBubbleComposer.Row)
        case pending
        var id: ID {
            switch self {
            case .paragraph(let value): .text(value.id)
            case .bubble(let value): .text(value.id)
            case .pending: .pending
            }
        }
    }
    private enum ID: Hashable { case text(UUID), pending }

    // Only presentation inputs used by the hosted views invalidate unchanged cells.
    // In particular, microphone ticks do not compare the transcript or rebuild its cells.
    private struct Appearance: Equatable {
        let colors: [Color]
        let fonts: [Font]
        let brandStyle: BrandStyle?
        let spacing: [CGFloat]
        let locale: String
        let typeSize: DynamicTypeSize
        let scheme: ColorScheme
        let direction: LayoutDirection
        let phase: ScenePhase
        let reduceMotion: Bool
    }
    private var appearance: Appearance {
        let theme = environment.theme, palette = theme.palette
        return Appearance(colors: [palette.primaryText, palette.secondaryText, palette.accent,
            palette.accentText, palette.contentBackground, palette.windowBackground,
            palette.sidebarBackground, palette.cardBackground, palette.elevatedCardBackground,
            palette.toolbarBackground],
            fonts: [theme.typography.body, theme.typography.captionStrong],
            brandStyle: theme.typography.brandStyle,
            spacing: [theme.metrics.spacing.xs, theme.metrics.spacing.sm],
            locale: environment.locale.identifier, typeSize: textSize,
            scheme: environment.colorScheme, direction: environment.layoutDirection,
            phase: environment.scenePhase, reduceMotion: environment.accessibilityReduceMotion)
    }

    final class Table: UITableView {
        let measurementContainer = UIView()
        var didLayout: ((Table) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { setNeedsLayout() }
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            didLayout?(self)
        }
    }

    /// A cell owns its ordinary host; the coordinator retains just the live tail
    /// and pending hosts so fitting never creates a second waveform renderer.
    final class Cell: UITableViewCell {
        var ordinaryHost: (UIView & UIContentView)?
        private var installedHost: UIView?
        func install(_ host: UIView) {
            guard installedHost !== host || host.superview !== contentView else { return }
            if installedHost?.superview === contentView { installedHost?.removeFromSuperview() }
            installedHost = host
            host.removeFromSuperview()
            host.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                host.topAnchor.constraint(equalTo: contentView.topAnchor),
                host.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
            ])
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> Table {
        let table = Table(frame: .zero, style: .plain)
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.contentInsetAdjustmentBehavior = .never
        // Exact delegate heights keep scrolling independent of estimate replacement.
        table.estimatedRowHeight = 0
        table.estimatedSectionHeaderHeight = 0
        table.estimatedSectionFooterHeight = 0
        table.selfSizingInvalidation = .disabled
        table.sectionHeaderTopPadding = 0
        table.allowsSelection = false
        table.register(Cell.self, forCellReuseIdentifier: "caption")
        table.measurementContainer.isHidden = true
        table.addSubview(table.measurementContainer)
        table.accessibilityIdentifier = "meeting.liveTranscript.viewport"
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.didLayout = { [weak coordinator = context.coordinator] table in coordinator?.didLayout(table) }
        return table
    }
    func updateUIView(_ table: Table, context: Context) { context.coordinator.update(self, table: table) }

    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
        private var input: MeetingNativeCaptionTable?
        private var queuedInput: MeetingNativeCaptionTable?
        private var items: [Item] = []
        private var following = true
        private var publishedFollowing = true
        private var applying = false
        private var correctingOffset = false
        private var needsFollow = false
        private var lastContentSize = CGSize.zero
        private var lastViewportSize = CGSize.zero
        private var previousOffset: CGFloat = 0
        private var userScroll = false
        private var heights: [ID: CGFloat] = [:]
        private var measuredWidth: CGFloat = 0
        private var sizingHost: (UIView & UIContentView)?
        private var activeHosts: [ID: UIView & UIContentView] = [:]
        private var dirtyHosts: Set<ID> = []

        private var tailIndex: Int { items.count - (items.last?.id == .pending ? 2 : 1) }
        private func isActive(_ index: Int) -> Bool { index == tailIndex || items[index].id == .pending }

        fileprivate func update(_ next: MeetingNativeCaptionTable, table: Table) {
            // Nobody sees the table in the background, and laying out every new word there takes
            // processor time from the recording. The newest state waits for the app to return.
            guard !applying, table.window != nil, table.bounds.width > 0,
                  next.environment.scenePhase != .background else {
                queuedInput = next
                return
            }
            queuedInput = nil
            let previous = input
            let widthChanged = measuredWidth != table.bounds.width
            measuredWidth = table.bounds.width
            let sourceChanged: Bool
            if let previous, previous.documentStyle == next.documentStyle {
                sourceChanged = next.revision != nil && previous.revision != nil
                    ? next.revision != previous.revision
                    : (next.documentStyle ? next.paragraphs != previous.paragraphs : next.rows != previous.rows)
            } else { sourceChanged = true }
            let appearanceChanged = previous?.appearance != next.appearance
                || previous?.hidesPartialFromAccessibility != next.hidesPartialFromAccessibility
            let metricsChanged = widthChanged || previous?.appearance.fonts != next.appearance.fonts
                || previous?.appearance.brandStyle != next.appearance.brandStyle
                || previous?.appearance.spacing != next.appearance.spacing
                || previous?.appearance.locale != next.appearance.locale
                || previous?.appearance.typeSize != next.appearance.typeSize
                || previous?.appearance.direction != next.appearance.direction
            let pendingChanged = previous?.pending != next.pending || previous?.separatePending != next.separatePending
            let jumpRequested = next.isPinned != publishedFollowing
            if jumpRequested { following = next.isPinned; publishedFollowing = next.isPinned }
            input = next
            if jumpRequested { tellPlace(table) }
            guard sourceChanged || appearanceChanged || pendingChanged || widthChanged else {
                if jumpRequested && following { needsFollow = true; table.setNeedsLayout() }
                return
            }

            let oldItems = sourceChanged ? items : []
            // A new speaker can join the first visible paragraph to the one above it. The next one that
            // is still there then keeps the place.
            let anchors = following ? [] : (table.indexPathsForVisibleRows ?? []).sorted().compactMap { path -> (ID, Int, CGFloat)? in
                guard items.indices.contains(path.row) else { return nil }
                return (items[path.row].id, path.row, table.rectForRow(at: path).minY - table.contentOffset.y)
            }
            var removals: [IndexPath] = [], insertions: [IndexPath] = [], changed: [IndexPath] = []
            if sourceChanged {
                items = next.documentStyle ? next.paragraphs.map(Item.paragraph) : next.rows.map(Item.bubble)
                if !next.separatePending.tokens.isEmpty { items.append(.pending) }
                let oldIDs = oldItems.map(\.id), newIDs = items.map(\.id)
                for change in newIDs.difference(from: oldIDs) {
                    switch change {
                    case .remove(let index, _, _): removals.append(IndexPath(row: index, section: 0))
                    case .insert(let index, _, _): insertions.append(IndexPath(row: index, section: 0))
                    }
                }
                let oldByID = Dictionary(uniqueKeysWithValues: oldItems.map { ($0.id, $0) })
                let oldTail = oldItems.last(where: { $0.id != .pending })?.id
                let newTail = items.last(where: { $0.id != .pending })?.id
                changed = items.enumerated().compactMap { index, item in
                    guard let old = oldByID[item.id] else { return nil }
                    return appearanceChanged || old != item || item.id == oldTail || item.id == newTail || item.id == .pending
                        ? IndexPath(row: index, section: 0) : nil
                }
            } else {
                // Pending updates have bounded work: only the last text cell and the
                // optional pending cell change, retaining their hosting/attachment identity.
                let hadPending = items.last?.id == .pending
                let hasPending = !next.separatePending.tokens.isEmpty
                if hadPending && !hasPending {
                    removals = [IndexPath(row: items.count - 1, section: 0)]; items.removeLast()
                } else if !hadPending && hasPending {
                    insertions = [IndexPath(row: items.count, section: 0)]; items.append(.pending)
                }
                let first = appearanceChanged ? 0 : max(0, items.count - (hasPending ? 2 : 1))
                changed = (first..<items.count).map { IndexPath(row: $0, section: 0) }.filter { !insertions.contains($0) }
            }
            // Heights survive ordinary capture ticks and unchanged source rows. Global
            // text metrics require one full remeasurement, not a replacement of live cells.
            if metricsChanged { heights.removeAll(keepingCapacity: true) }
            for path in changed + insertions {
                if sourceChanged || pendingChanged || metricsChanged { heights.removeValue(forKey: items[path.row].id) }
                dirtyHosts.insert(items[path.row].id)
            }
            if sourceChanged {
                let retained = Set(items.map(\.id))
                heights = heights.filter { retained.contains($0.key) }
            }
            let activeIDs = Set([tailIndex, items.count - 1].filter { items.indices.contains($0) }.map { items[$0].id })
            activeHosts = activeHosts.filter { id, host in
                if activeIDs.contains(id) { return true }
                // A recycled cell may still retain this host after it leaves the
                // viewport. Retire its native attachments before creating a new tail.
                host.configuration = UIHostingConfiguration { AnyView(EmptyView()) }.margins(.all, 0)
                if host.superview === table.measurementContainer { host.removeFromSuperview() }
                return false
            }
            dirtyHosts.formIntersection(activeIDs)
            if appearanceChanged || widthChanged { dirtyHosts.formUnion(activeIDs) }
            applying = true
            needsFollow = following
            let finish: () -> Void = { [weak self, weak table] in
                guard let self, let table else { return }
                // Reconfigure after structural changes so paths address the final model.
                // Unlike reloadRows, this keeps an existing hosted native text view alive.
                table.reconfigureRows(at: changed)
                // Delegate heights, including offscreen rows, must be refreshed after
                // a fit changes. An empty update preserves all existing cell hosts.
                table.beginUpdates()
                table.endUpdates()
                table.layoutIfNeeded()
                let anchor = anchors.lazy.compactMap { value -> (Int, CGFloat)? in
                    let index = sourceChanged ? self.items.firstIndex(where: { $0.id == value.0 })
                        : (self.items.indices.contains(value.1) && self.items[value.1].id == value.0 ? value.1 : nil)
                    return index.map { ($0, value.2) }
                }.first
                if let anchor, !self.following {
                    let y = table.rectForRow(at: IndexPath(row: anchor.0, section: 0)).minY - anchor.1
                    table.setContentOffset(CGPoint(x: table.contentOffset.x, y: y), animated: false)
                }
                self.applying = false
                self.didLayout(table)
                if let queued = self.queuedInput {
                    self.queuedInput = nil
                    self.update(queued, table: table)
                }
            }
            UIView.performWithoutAnimation {
                if previous == nil { table.reloadData(); finish() }
                else if removals.isEmpty && insertions.isEmpty { finish() }
                else {
                    table.performBatchUpdates {
                        table.deleteRows(at: removals, with: .none)
                        table.insertRows(at: insertions, with: .none)
                    } completion: { _ in finish() }
                }
            }
        }

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }
        func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
            let id = items[indexPath.row].id
            if let height = heights[id] { return height }
            guard let table = tableView as? Table, table.window != nil, table.bounds.width > 0 else { return 1 }
            let host: UIView & UIContentView
            if isActive(indexPath.row) {
                host = activeHost(at: indexPath.row, table: table)
            } else {
                let configuration = configuration(at: indexPath.row)
                if let sizingHost { sizingHost.configuration = configuration; host = sizingHost }
                else {
                    host = configuration.makeContentView()
                    sizingHost = host
                    table.measurementContainer.addSubview(host)
                }
            }
            host.bounds.size.width = table.bounds.width
            host.invalidateIntrinsicContentSize()
            host.setNeedsLayout()
            host.layoutIfNeeded()
            let fitted = host.systemLayoutSizeFitting(CGSize(width: table.bounds.width, height: 0),
                withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
            let scale = table.window?.screen.scale ?? 1
            let height = max(1, ceil(fitted.height * scale) / scale)
            heights[id] = height
            return height
        }

        private func activeHost(at index: Int, table: Table) -> UIView & UIContentView {
            let id = items[index].id
            if let host = activeHosts[id] {
                if dirtyHosts.remove(id) != nil { host.configuration = configuration(at: index) }
                return host
            }
            let host = configuration(at: index).makeContentView()
            activeHosts[id] = host
            dirtyHosts.remove(id)
            table.measurementContainer.addSubview(host)
            return host
        }

        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            // swiftlint:disable:next force_cast
            let cell = tableView.dequeueReusableCell(withIdentifier: "caption", for: indexPath) as! Cell
            guard let table = tableView as? Table else { return cell }
            let host: UIView & UIContentView
            if isActive(indexPath.row) { host = activeHost(at: indexPath.row, table: table) }
            else {
                let configuration = configuration(at: indexPath.row)
                if let ordinary = cell.ordinaryHost { ordinary.configuration = configuration; host = ordinary }
                else { host = configuration.makeContentView(); cell.ordinaryHost = host }
            }
            cell.backgroundColor = .clear
            cell.selectionStyle = .none
            cell.install(host)
            return cell
        }

        private func configuration(at index: Int) -> UIHostingConfiguration<AnyView, EmptyView> {
            // swiftlint:disable:next force_unwrapping
            let input = self.input!
            let item = items[index]
            let isTail = index == tailIndex
            let pending = isTail ? input.pending : .empty
            let bottomPadding = index == items.count - 1 ? 1 : input.environment.theme.metrics.spacing.sm
            return UIHostingConfiguration {
                AnyView(Group {
                    switch item {
                    case .paragraph(let paragraph):
                        MeetingLiveParagraphRow(paragraph: paragraph,
                            hidesPartialFromAccessibility: input.hidesPartialFromAccessibility,
                            interfaceLanguageID: input.environment.locale.identifier, isTail: isTail, pending: pending)
                    case .bubble(let row):
                        MeetingLiveBubbleRow(row: row,
                            hidesPartialFromAccessibility: input.hidesPartialFromAccessibility,
                            interfaceLanguageID: input.environment.locale.identifier, isTail: isTail, pending: pending)
                    case .pending:
                        MeetingPendingSpeechView(pending: input.separatePending)
                            .padding(.top, input.environment.theme.metrics.spacing.xs)
                    }
                }
                .padding(.bottom, bottomPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.self, input.hostedEnvironment)
                .id(item.id))
            }.margins(.all, 0)
        }

        private func bottom(_ scroll: UIScrollView) -> CGFloat {
            max(-scroll.adjustedContentInset.top,
                scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        }
        fileprivate func didLayout(_ table: Table) {
            guard !applying, !correctingOffset, table.window != nil, table.bounds.width > 0 else { return }
            if let queued = queuedInput {
                queuedInput = nil
                update(queued, table: table)
                return
            }
            if measuredWidth != table.bounds.width, let input {
                update(input, table: table)
                return
            }
            let viewportChanged = lastViewportSize != table.bounds.size
            let extentChanged = lastContentSize != table.contentSize
            lastContentSize = table.contentSize; lastViewportSize = table.bounds.size
            let tailVisible = table.indexPathsForVisibleRows?.contains(IndexPath(row: items.count - 1, section: 0)) == true
            // An unrelated programmatic offset must remain reachable. Only new data or
            // reflow of an already visible tail may correct a following viewport.
            guard following, !table.isDragging, !table.isDecelerating,
                  needsFollow || viewportChanged || (extentChanged && tailVisible), !items.isEmpty, table.bounds.height > 0 else { return }
            needsFollow = false
            correctingOffset = true
            table.scrollToRow(at: IndexPath(row: items.count - 1, section: 0), at: .bottom, animated: false)
            table.layoutIfNeeded()
            table.setContentOffset(CGPoint(x: table.contentOffset.x, y: bottom(table)), animated: false)
            correctingOffset = false
            previousOffset = table.contentOffset.y
        }

        private func tellPlace(_ scroll: UIScrollView) {
            guard let tell = input?.environment.liveTranscriptPlace else { return }
            guard !following, let row = (scroll as? UITableView)?.indexPathsForVisibleRows?.min()?.row,
                  items.indices.contains(row) else { return tell(nil) }
            switch items[row] {
            case .paragraph(let paragraph): tell(paragraph.rows.first?.start)
            case .bubble(let bubble): tell(bubble.start)
            case .pending: tell(nil)
            }
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            userScroll = true; previousOffset = scrollView.contentOffset.y
        }
        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            defer { previousOffset = scrollView.contentOffset.y }
            // VoiceOver can move its reading viewport without a pan gesture. Owned
            // layout corrections remain excluded by the same guards as native drags.
            guard userScroll || UIAccessibility.isVoiceOverRunning, !applying, !correctingOffset else { return }
            let nearBottom = scrollView.contentOffset.y >= bottom(scrollView) - 4
            let canReadEarlier = bottom(scrollView) > -scrollView.adjustedContentInset.top + 1
            let next = nearBottom ? true
                : (canReadEarlier && scrollView.contentOffset.y < previousOffset - 0.5 ? false : following)
            guard next != following else { return }
            following = next
            needsFollow = false
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.publishedFollowing = self.following
                self.input?.isPinned = self.following
            }
        }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            scrollViewDidScroll(scrollView)
            if !decelerate { userScroll = false; tellPlace(scrollView) }
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            scrollViewDidScroll(scrollView); userScroll = false
            tellPlace(scrollView)
        }
    }
}
#endif
