import SwiftUI

/// The inside of a settings pop-up: title, Done and a scrolling page. Callers keep the dismissal
/// guards and own the settings.
struct FluidManagementSheet<Content: View>: View {
    @Environment(\.theme) private var theme
    let title: String
    /// Pichi: a name the user gave is drawn as typed.
    var isUserTitle = false
    var dismissDisabled = false
    let close: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                BrandCopyText(self.title, isUserData: self.isUserTitle).fluidText(.detailTitle)
                    .foregroundStyle(self.theme.look.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done", action: self.close)
                    .fluidAction()
                    .keyboardShortcut(.cancelAction)
                    .disabled(self.dismissDisabled)
            }
            .padding(28)
            FluidHairline()
            FluidScrollView {
                VStack(alignment: .leading, spacing: 20, content: self.content)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(28)
            }
        }
        .tint(self.theme.look.text)
    }
}

/// A titled card of free-form rows, drawn like `FluidSettingsGroup` so the two sit side by side.
struct FluidManagementGroup<Content: View>: View {
    @Environment(\.theme) private var theme
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: FluidSettingsLayout.cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            FluidGroupHeader(title: self.title)
            VStack(alignment: .leading, spacing: 16, content: self.content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(FluidSettingsLayout.rowInset)
                .fluidLit(self.theme.look.card, in: shape)
        }
    }
}

struct FluidManagementRow<Control: View>: View {
    @Environment(\.theme) private var theme
    let title: String
    var detail: String = ""
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 5) {
                BrandCopyText(self.title).font(self.theme.typography.bodyStrong)
                if !self.detail.isEmpty {
                    BrandCopyText(self.detail).font(self.theme.typography.caption).foregroundStyle(self.theme.palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            self.control()
        }
    }
}
