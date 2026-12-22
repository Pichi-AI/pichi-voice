import AppKit

@MainActor
final class UpdateOperationGate {
    nonisolated deinit {}
    private(set) var isActive = false
    private(set) var commitStarted = false
    private var terminationAllowed = true
    private var terminationWaiters: [CheckedContinuation<Void, Never>] = []

    func begin() -> Bool {
        guard !self.isActive else { return false }
        self.isActive = true
        self.commitStarted = false
        self.terminationAllowed = false
        return true
    }

    func beginCommit() -> Bool {
        guard self.isActive, !self.commitStarted else { return false }
        self.commitStarted = true
        return true
    }

    func finish() {
        self.isActive = false
        self.allowTermination()
    }

    func allowTermination() {
        self.terminationAllowed = true
        let waiters = self.terminationWaiters
        self.terminationWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func waitForTermination() async {
        guard self.isActive, !self.terminationAllowed else { return }
        await withCheckedContinuation { self.terminationWaiters.append($0) }
    }
}

/// A native status-window button shares the same action as Settings cancellation.
@MainActor
final class UpdateCancelButton: NSButton {
    var cancelUpdate: (@MainActor () -> Void)?
    convenience init(cancel: @escaping @MainActor () -> Void) {
        self.init(title: AppLocalization.text("Cancel"), target: nil, action: #selector(self.cancelClicked))
        self.target = self
        self.cancelUpdate = cancel
        self.setAccessibilityIdentifier("updater.cancel")
    }

    @objc private func cancelClicked() {
        self.cancelUpdate?()
    }
}
