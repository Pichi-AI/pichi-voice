import SwiftUI

/// The question before a downloaded model leaves this Mac. Fluid Intelligence models always asked it,
/// while a speech model or the Edit Mode model was deleted by the first click.
struct ModelDeletionRequest {
    let modelName: String
    let delete: @MainActor () -> Void

    var message: String {
        AppLocalization.format("This removes %@ from your Mac. You’ll need to download it again to use it. Your dictation history and shortcut settings won’t change.", self.modelName)
    }
}

extension View {
    /// Asks before running the pending request. Cancel and Escape drop it.
    func confirmsModelDeletion(_ pending: Binding<ModelDeletionRequest?>) -> some View {
        self.alert(
            "Delete downloaded model?",
            isPresented: Binding(get: { pending.wrappedValue != nil }, set: { if !$0 { pending.wrappedValue = nil } }),
            presenting: pending.wrappedValue
        ) { request in
            Button("Cancel", role: .cancel) {}
            Button("Delete model", role: .destructive) { request.delete() }
        } message: { request in
            Text(verbatim: request.message)
        }
    }
}
