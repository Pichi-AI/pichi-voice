import QuartzCore

private final class TransactionCompletionBox {
    var handlers: [() -> Void] = []
    var didRun = false
}

extension CATransaction {
    private static let completionChainKey = "com.fluidvoice.CATransaction.completionChain"

    /// Runs overlay work in registration order after the transaction commits.
    /// Keep the chain on the enclosing transaction so nested callers also join it.
    static func appendCompletionBlock(_ next: @escaping () -> Void) {
        if let box = self.value(forKey: completionChainKey) as? TransactionCompletionBox,
           !box.didRun
        {
            box.handlers.append(next)
            return
        }
        let box = TransactionCompletionBox()
        box.handlers.append(next)
        self.setValue(box, forKey: Self.completionChainKey)
        // A completion on the outer group waits for every animation added later,
        // including repeating animations. An empty child group also preserves
        // any completion the owner of the outer transaction already registered.
        self.begin()
        self.setCompletionBlock {
            box.didRun = true
            let handlers = box.handlers
            box.handlers.removeAll()
            for handler in handlers {
                handler()
            }
        }
        self.commit()
    }
}
