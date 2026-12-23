import AppKit
import Combine
import SwiftUI

/// Shared geometry for content inside the main window panel.
enum FluidPageLayout {
    static let inset: CGFloat = 20
    static let sectionSpacing: CGFloat = 20
    /// A page opened from a list, and the way back, is in place well within 200 ms of the click.
    static let detailTransitionDuration = 0.1

    /// The one movement between a list and what it opens: meetings, file transcripts and the dictionary.
    static func detailAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .timingCurve(0.22, 0.8, 0.25, 1, duration: self.detailTransitionDuration)
    }
}

/// A list that stays built while one of its items is open: the way back shows it at once, where the reader left it.
/// While it is off screen, only a new `stamp` renews its content, so opening an item and its updates cost the list nothing.
struct FluidKeptList<Stamp: Equatable, Content: View>: View {
    let isShown: Bool
    let stamp: Stamp
    @ViewBuilder let content: () -> Content
    @State private var shown = Shown()

    /// Counts the updates made on screen. A reference, so counting one does not cause another.
    private final class Shown {
        var updates = 0
    }

    private struct Renewed: View, Equatable {
        let updates: Int
        let stamp: Stamp
        let content: () -> Content

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.updates == rhs.updates && lhs.stamp == rhs.stamp
        }

        var body: some View { self.content() }
    }

    var body: some View {
        if self.isShown { self.shown.updates += 1 }
        return Renewed(updates: self.shown.updates, stamp: self.stamp, content: self.content)
            .equatable()
            .modifier(FluidKeptBehindDetail(isShown: self.isShown))
    }
}

struct FluidKeptBehindDetail: ViewModifier {
    let isShown: Bool

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            content
                .offset(x: self.isShown ? 0 : -geometry.size.width)
                .opacity(self.isShown ? 1 : 0)
                .disabled(!self.isShown)
                .allowsHitTesting(self.isShown)
                .accessibilityHidden(!self.isShown)
        }
    }
}

private struct FluidPageToolbarVisibleKey: EnvironmentKey {
    static let defaultValue = true
}

/// A reference, so ending a prewarm doesn't invalidate the page that was just built.
@MainActor
final class FluidPagePrewarmState {
    private(set) var isPrewarming = false
    private var presentationActions: [() -> Void] = []

    func begin() {
        self.isPrewarming = true
    }

    /// A page shown mid-prewarm is already attached, so its appearance handlers won't run again.
    func end(presented: Bool) {
        guard self.isPrewarming else { return }
        self.isPrewarming = false
        let actions = self.presentationActions
        self.presentationActions = []
        if presented { actions.forEach { $0() } }
    }

    func whenPresented(_ action: @escaping () -> Void) {
        if self.isPrewarming {
            self.presentationActions.append(action)
        } else {
            action()
        }
    }
}

private struct FluidPagePrewarmStateKey: EnvironmentKey {
    static let defaultValue: FluidPagePrewarmState? = nil
}

private struct FluidPageToolbarPageKey: EnvironmentKey {
    static let defaultValue: SidebarItem? = nil
}

private struct FluidPageToolbarStoreKey: EnvironmentKey {
    static let defaultValue: FluidPageToolbarStore? = nil
}

private struct FluidToolbarPairedForegroundKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}

extension EnvironmentValues {
    fileprivate var fluidToolbarPairedForeground: Color? {
        get { self[FluidToolbarPairedForegroundKey.self] }
        set { self[FluidToolbarPairedForegroundKey.self] = newValue }
    }

    /// Set while a page is built ahead of its first visit; it must not start user-visible work.
    var fluidPagePrewarmState: FluidPagePrewarmState? {
        get { self[FluidPagePrewarmStateKey.self] }
        set { self[FluidPagePrewarmStateKey.self] = newValue }
    }

    var fluidPageToolbarPage: SidebarItem? {
        get { self[FluidPageToolbarPageKey.self] }
        set { self[FluidPageToolbarPageKey.self] = newValue }
    }

    var fluidPageToolbarStore: FluidPageToolbarStore? {
        get { self[FluidPageToolbarStoreKey.self] }
        set { self[FluidPageToolbarStoreKey.self] = newValue }
    }

    /// Hidden app content remains mounted behind Settings, but must not contribute actions.
    var fluidPageToolbarVisible: Bool {
        get { self[FluidPageToolbarVisibleKey.self] }
        set { self[FluidPageToolbarVisibleKey.self] = newValue }
    }
}

/// Cached pages sit in their own hosting views, whose `.toolbar` content can't reach the window.
/// Actions stay stored per page so the toolbar has them in the same update as a page switch.
@MainActor
final class FluidPageToolbarStore: ObservableObject {
    @Published private(set) var actions: [SidebarItem: AnyView] = [:]
    private var publishers: [SidebarItem: ObjectIdentifier] = [:]

    func publish(_ actions: AnyView?, for page: SidebarItem, from publisher: AnyObject? = nil) {
        self.publishers[page] = publisher.map(ObjectIdentifier.init)
        self.actions[page] = actions
    }

    /// A page that was built again meanwhile has published its own actions, and they stay.
    func withdraw(_ page: SidebarItem, from publisher: AnyObject) {
        guard self.publishers[page] == ObjectIdentifier(publisher) else { return }
        self.publish(nil, for: page)
    }
}

struct FluidPageToolbarActions: View {
    @ObservedObject var store: FluidPageToolbarStore
    let page: SidebarItem

    var body: some View {
        self.store.actions[self.page]
    }
}

private final class FluidPageToolbarAnchorView: NSView {
    weak var store: FluidPageToolbarStore?
    var page: SidebarItem?
    var actions: AnyView?
    private var isSyncScheduled = false

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    /// Publishing during a SwiftUI update would mutate state that the toolbar is reading.
    func scheduleSync() {
        guard !self.isSyncScheduled else { return }
        self.isSyncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isSyncScheduled = false
            guard let page = self.page else { return }
            self.store?.publish(self.actions, for: page, from: self)
        }
    }
}

private struct FluidPageToolbarAnchor: NSViewRepresentable {
    let store: FluidPageToolbarStore?
    let page: SidebarItem?
    let actions: AnyView?

    func makeNSView(context _: Context) -> FluidPageToolbarAnchorView {
        FluidPageToolbarAnchorView()
    }

    func updateNSView(_ view: FluidPageToolbarAnchorView, context _: Context) {
        view.store = self.store
        view.page = self.page
        view.actions = self.actions
        view.scheduleSync()
    }

    static func dismantleNSView(_ view: FluidPageToolbarAnchorView, coordinator _: ()) {
        guard let page = view.page, let store = view.store else { return }
        view.page = nil // A sync that still waits has nothing to publish any more.
        // A closed window destroys its kept pages inside its own graph, whose toolbar still observes the store:
        // publishing here ends the app. The closure keeps the view, so no new anchor can take over its identity.
        DispatchQueue.main.async { store.withdraw(page, from: view) }
    }
}

private struct FluidPageActions<Actions: View>: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.fluidPageToolbarStore) private var store
    @Environment(\.fluidPageToolbarPage) private var page
    let enabled: Bool
    let actions: Actions

    func body(content: Content) -> some View {
        // Keep the portable palette and its physical scheme together when
        // AppKit rehosts actions. The native glass can retain an older scheme.
        let pageTheme = self.theme
        let pageColorScheme = pageTheme.palette.nativeColorScheme(fallback: pageTheme.variant ?? self.colorScheme)
        return content.background(FluidPageToolbarAnchor(
            store: self.store,
            page: self.page,
            actions: self.enabled ? AnyView(
                self.pairedActions(theme: pageTheme, colorScheme: pageColorScheme)
            ) : nil
        ))
    }

    private func pairedActions(theme: AppTheme, colorScheme: ColorScheme) -> some View {
        self.actions
            .buttonStyle(FluidOutlinedButtonStyle())
            .labelStyle(FluidToolbarLabelStyle())
            // Nested controls may retain an explicit automatic button style.
            // Pair their labels with this surface as well as the shared style.
            .background(theme.palette.elevatedCardBackground,
                        in: RoundedRectangle(cornerRadius: theme.metrics.corners.md, style: .continuous))
            .environment(\.fluidToolbarPairedForeground, theme.palette.readableText(theme.palette.primaryText))
            .environment(\.theme, theme)
            .environment(\.colorScheme, colorScheme)
    }
}

private struct FluidPagePresented: ViewModifier {
    @Environment(\.fluidPagePrewarmState) private var prewarmState
    let action: () -> Void

    func body(content: Content) -> some View {
        content.onAppear {
            if let prewarmState {
                prewarmState.whenPresented(self.action)
            } else {
                self.action()
            }
        }
    }
}

/// Match symbol geometry without replacing native macOS toolbar chrome or interaction.
private struct FluidToolbarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.icon.fluidToolbarIcon()
    }
}

/// A page action owns an opaque surface, so even nested Image labels must use
/// its paired ink. Other toolbar items retain native ink or their explicit tone.
private struct FluidToolbarIconStyle: ViewModifier {
    @Environment(\.fluidToolbarPairedForeground) private var pairedForeground
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    let foreground: Color?

    func body(content: Content) -> some View {
        let pairedInk = self.pairedForeground.map { self.isEnabled ? $0 : self.theme.palette.secondaryText }
        content.foregroundStyle(self.foreground ?? pairedInk ?? .primary)
    }
}

extension View {
    // Native glass can choose an appearance independently of the app palette.
    // Color.primary resets inherited brand ink; HierarchicalShapeStyle.primary
    // would merely reuse that inherited foreground style.
    func fluidToolbarIcon(foreground: Color? = nil) -> some View {
        self.modifier(FluidToolbarIconStyle(foreground: foreground))
            .font(.system(size: 17, weight: .medium))
            .imageScale(.medium)
            .frame(width: 22, height: 22)
    }

    func fluidPageContent() -> some View {
        self.frame(maxWidth: .infinity, alignment: .leading)
            .padding(FluidPageLayout.inset)
    }

    func fluidPageActions<Actions: View>(enabled: Bool = true, @ViewBuilder actions: () -> Actions) -> some View {
        self.modifier(FluidPageActions(enabled: enabled, actions: actions()))
    }

    /// Like `onAppear`, but skipped during a prewarm unless the page is shown before it ends.
    func onFluidPagePresented(perform action: @escaping () -> Void) -> some View {
        self.modifier(FluidPagePresented(action: action))
    }
}
