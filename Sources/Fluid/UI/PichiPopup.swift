import SwiftUI

extension View {
    /// Pichi: a pop-up has its own window. It inherits neither the interface language nor the cover that hides
    /// the main window while a private profile changes, so it brings the page root along and stays closed
    /// for as long as the profile is concealed.
    func pichiPopup<Popup: View>(
        isPresented: Binding<Bool>,
        dismissesOnOutsideClick: Bool = true,
        profiles: PrivateProfileService = .shared,
        @ViewBuilder content: @escaping () -> Popup
    ) -> some View {
        self.modifier(PichiPopup(
            isPresented: isPresented,
            dismissesOnOutsideClick: dismissesOnOutsideClick,
            profiles: profiles,
            popup: content
        ))
    }
}

private struct PichiPopup<Popup: View>: ViewModifier {
    @Binding var isPresented: Bool
    let dismissesOnOutsideClick: Bool
    @ObservedObject var profiles: PrivateProfileService
    let popup: () -> Popup

    func body(content: Content) -> some View {
        content.fluidPopup(
            isPresented: Binding(
                get: { self.isPresented && self.profiles.isPrivateDataVisible },
                set: { self.isPresented = $0 }
            ),
            dismissesOnOutsideClick: self.dismissesOnOutsideClick
        ) {
            PichiPageRoot(profiles: self.profiles) { self.popup() }
        }
    }
}
