import Foundation

nonisolated struct DictionaryCorrectionSnapshot: Sendable {
    var value: String?
    var selection: NSRange?
    var focused = true
    var secure = false
}

@MainActor
protocol DictionaryCorrectionEditor: AnyObject {
    func snapshot() -> DictionaryCorrectionSnapshot
    func replace(_ plan: DictionaryCorrectionReplacementPlan, selection: NSRange) -> Bool
}

typealias DictionaryCorrectionSchedule = @MainActor (Duration, @escaping @MainActor () -> Void) -> Task<Void, Never>

@MainActor
func dictionaryCorrectionSchedule(_ delay: Duration, action: @escaping @MainActor () -> Void) -> Task<Void, Never> {
    Task {
        do { try await Task.sleep(for: delay) } catch { return }
        if !Task.isCancelled { action() }
    }
}
