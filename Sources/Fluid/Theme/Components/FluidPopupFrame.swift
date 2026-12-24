import Combine
import SwiftUI

enum FluidPopupSize {
    /// The shared pop-up size, growing with the window (`FluidPopupLayout`).
    case standard
    /// As big as the content, for a question or a form of a few fields. The content sets its width.
    case fitted
}

extension View {
    /// Shows `content` in its own pop-up window. The theme comes along; nothing else in this view's
    /// environment does, so pass in the objects it needs. Close it from inside with
    /// `@Environment(\.fluidPopupClose)`, because `dismiss` only works in sheets.
    ///
    /// Turn off `dismissesOnOutsideClick` when a stray click would lose something typed.
    ///
    /// Pichi: the window inherits neither the interface language nor the cover that hides the main window
    /// while a private profile changes, so it brings the page root along and stays closed for as long as
    /// `profiles` is concealed. That is no dismissal: `onDismiss` waits for the pop-up's owner to close it.
    func fluidPopup<Content: View>(
        isPresented: Binding<Bool>,
        size: FluidPopupSize = .standard,
        dismissesOnOutsideClick: Bool = true,
        profiles: PrivateProfileService = .shared,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        self.modifier(FluidPopupModifier(
            isPresented: isPresented,
            size: size,
            dismissesOnOutsideClick: dismissesOnOutsideClick,
            profiles: profiles,
            onDismiss: onDismiss,
            popup: content
        ))
    }

    /// Shows a pop-up for `item` while it has a value.
    func fluidPopup<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        size: FluidPopupSize = .standard,
        dismissesOnOutsideClick: Bool = true,
        profiles: PrivateProfileService = .shared,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        self.fluidPopup(
            isPresented: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } }),
            size: size,
            dismissesOnOutsideClick: dismissesOnOutsideClick,
            profiles: profiles,
            onDismiss: onDismiss
        ) {
            if let value = item.wrappedValue {
                content(value).id(value.id)
            }
        }
    }
}

private struct FluidPopupModifier<Popup: View>: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.fluidPopupPresence) private var presence
    @Binding var isPresented: Bool
    let size: FluidPopupSize
    let dismissesOnOutsideClick: Bool
    @ObservedObject var profiles: PrivateProfileService
    let onDismiss: (() -> Void)?
    @ViewBuilder let popup: () -> Popup
    @State private var isDismissBlocked = false

    private var isOpen: Binding<Bool> {
        Binding(get: { self.isPresented && self.profiles.isPrivateDataVisible }, set: { self.isPresented = $0 })
    }

    func body(content: Content) -> some View {
        content
            .modifier(FluidPopupRegistration(isOpen: self.isOpen.wrappedValue && self.size == .standard))
            .background(FluidPopupPresenter(
                isPresented: self.isOpen,
                size: self.size,
                dismissesOnOutsideClick: self.dismissesOnOutsideClick && !self.isDismissBlocked,
                content: {
                    AnyView(
                        PichiPageRoot(profiles: self.profiles) { self.popup() }
                            .frame(
                                maxWidth: self.size == .standard ? .infinity : nil,
                                maxHeight: self.size == .standard ? .infinity : nil
                            )
                            .environment(\.fluidPopupClose, FluidPopupClose { self.isPresented = false })
                            .environment(\.fluidPopupPresence, self.presence)
                            .background(self.theme.look.sheet)
                            .appTheme(self.theme)
                            // Pichi: the window root's brand tint, as `AdaptiveAppTheme` applies it.
                            .tint(self.theme.palette.accent)
                            .onPreferenceChange(FluidPopupDismissBlockedKey.self) { self.isDismissBlocked = $0 }
                    )
                }
            ))
            .onChange(of: self.isPresented) { _, isPresented in
                if !isPresented { self.onDismiss?() }
            }
    }
}

private struct FluidPopupDismissBlockedKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

extension View {
    /// Inside a pop-up: ignore Escape and clicks outside while `isBlocked`, e.g. during a save.
    func fluidPopupDismissDisabled(_ isBlocked: Bool) -> some View {
        self.preference(key: FluidPopupDismissBlockedKey.self, value: isBlocked)
    }
}

/// Closes the pop-up a view is in. Does nothing outside one.
struct FluidPopupClose {
    var action: () -> Void = {}

    func callAsFunction() {
        self.action()
    }
}

private struct FluidPopupCloseKey: EnvironmentKey {
    static let defaultValue = FluidPopupClose()
}

extension EnvironmentValues {
    var fluidPopupClose: FluidPopupClose {
        get { self[FluidPopupCloseKey.self] }
        set { self[FluidPopupCloseKey.self] = newValue }
    }
}

/// Counts the pop-ups that are open, so the main window can keep itself big enough for them.
/// The main window owns one and reads `isAnyOpen` for its minimum size.
@MainActor
final class FluidPopupPresence: ObservableObject {
    @Published private(set) var openCount = 0

    var isAnyOpen: Bool {
        self.openCount > 0
    }

    func opened() {
        self.openCount += 1
    }

    func closed() {
        self.openCount = max(0, self.openCount - 1)
    }
}

private struct FluidPopupPresenceKey: EnvironmentKey {
    static let defaultValue: FluidPopupPresence? = nil
}

extension EnvironmentValues {
    var fluidPopupPresence: FluidPopupPresence? {
        get { self[FluidPopupPresenceKey.self] }
        set { self[FluidPopupPresenceKey.self] = newValue }
    }
}

/// Reports one pop-up as open or closed exactly once per change, including when its presenter
/// leaves the screen while it is open.
private struct FluidPopupRegistration: ViewModifier {
    @Environment(\.fluidPopupPresence) private var presence
    @State private var isRegistered = false
    let isOpen: Bool

    func body(content: Content) -> some View {
        content
            .onAppear { self.sync(self.isOpen) }
            .onChange(of: self.isOpen) { _, isOpen in self.sync(isOpen) }
            .onDisappear { self.sync(false) }
    }

    private func sync(_ isOpen: Bool) {
        guard isOpen != self.isRegistered else { return }
        self.isRegistered = isOpen
        if isOpen { self.presence?.opened() } else { self.presence?.closed() }
    }
}
