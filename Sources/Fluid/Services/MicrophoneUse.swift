import Combine

/// Whether a dictation or a recording listens, or is about to. It hears what the Mac plays, so words of an old
/// recording would get into the new one.
final class MicrophoneUse {
    enum Listener { case dictation, meeting, voiceSample }

    static let shared = MicrophoneUse()

    /// Comes before any of them opens the microphone. What plays then pauses.
    let begins = PassthroughSubject<Void, Never>()
    private(set) var listens: [Listener: Bool] = [:]
    private var subscriptions: [Listener: AnyCancellable] = [:]

    var isActive: Bool { self.listens.values.contains(true) }

    func follow(_ listener: Listener, _ listens: some Publisher<Bool, Never>) {
        self.subscriptions[listener] = listens.removeDuplicates().sink { [weak self] listens in
            self?.listens[listener] = listens
            if listens { self?.begins.send() }
        }
    }
}
