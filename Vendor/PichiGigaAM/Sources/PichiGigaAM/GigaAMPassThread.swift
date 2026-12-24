import Foundation

/// iOS ends a background app when one of its threads computes for more than 9 of 15 seconds,
/// whatever the other threads do. Passes that follow each other on the same pool thread add up:
/// to 7 of these 9 seconds in quick talk on an iPad of 2017, and beyond them with slower passes.
/// With a thread for every pass no thread computes for longer than one pass. The engine already
/// starts its other threads like this.
enum GigaAMPassThread {
    /// Runs `pass` on a new thread with the caller's priority and waits for it.
    static func run<Output>(_ pass: () throws -> Output) throws -> Output {
        try withoutActuallyEscaping(pass) { pass in
            let result = Box<Output>()
            let work = Unmanaged.passRetained(Work { result.value = Result(catching: pass) })
            var attributes = pthread_attr_t(), thread: pthread_t?
            pthread_attr_init(&attributes)
            defer { pthread_attr_destroy(&attributes) }
            pthread_attr_set_qos_class_np(&attributes, qos_class_self(), 0)
            pthread_attr_setstacksize(&attributes, 1_024 * 1_024)
            let failure = pthread_create(&thread, &attributes, { work in
                let work = Unmanaged<Work>.fromOpaque(work).takeRetainedValue()
                autoreleasepool { work.body() }
                return nil
            }, work.toOpaque())
            guard failure == 0, let thread else {
                work.release()
                return try pass()
            }
            // Joining also lends the thread the priority of the caller, when that rises meanwhile.
            pthread_join(thread, nil)
            guard let value = result.value else { preconditionFailure("A joined pass has a result") }
            return try value.get()
        }
    }

    private final class Work {
        let body: () -> Void
        init(_ body: @escaping () -> Void) { self.body = body }
    }

    private final class Box<Output> { var value: Result<Output, any Error>? }
}
