#if DEBUG
import Carbon.HIToolbox
import os

/// Secure input is a state of the whole Mac: a focused password field in any app turns it on, and dictation
/// then reads no context. In Debug builds this function hides the system one from the app's own files, so the
/// parent's checks stay as they are and a test can say which state it needs. Release builds always ask macOS.
/// It is disfavored for the test target, which sees both functions: a parent's test that asks macOS still does.
@_disfavoredOverload
nonisolated func IsSecureEventInputEnabled() -> Bool { // swiftlint:disable:this identifier_name
    PichiSecureInput.stateForTesting.withLock { $0 } ?? Carbon.IsSecureEventInputEnabled()
}

nonisolated enum PichiSecureInput {
    /// `nil` asks macOS.
    static let stateForTesting = OSAllocatedUnfairLock<Bool?>(initialState: nil)
}
#endif
