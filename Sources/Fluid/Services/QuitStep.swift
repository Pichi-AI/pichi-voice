import Foundation

/// Pichi: one step of quitting. FluidVoice waits for its two runtimes one after another, up to 20 seconds. Pichi has
/// more to close, so each step gets its own short limit, and a step that never returns holds neither the quit nor the
/// others. Every step writes how long it took to the diagnostics log: its name and the time, nothing else.
@MainActor
enum QuitStep {
    /// Enough to write a file or give a model back. Finishing a recording has no limit of its own.
    static let limit: Duration = .seconds(3)

    /// Returns false when the step was still running at its limit. The step is left alone then, not cancelled:
    /// whatever it is saving may still finish while the other steps do.
    @discardableResult
    static func run(_ name: StaticString, limit: Duration? = QuitStep.limit,
                    _ work: @escaping @MainActor () async -> Void) async -> Bool {
        let started = ContinuousClock.now
        let (results, result) = AsyncStream.makeStream(of: Bool.self)
        Task { @MainActor in await work(); result.yield(true) }
        let timer = Task { @MainActor in
            guard let limit, (try? await Task.sleep(for: limit)) != nil else { return }
            result.yield(false)
        }
        var iterator = results.makeAsyncIterator()
        let finished = await iterator.next() ?? false
        timer.cancel()
        let elapsed = started.duration(to: .now).components
        let milliseconds = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        DebugLogger.shared.log("Quit step \(name) \(finished ? "took" : "is still running after") \(milliseconds) ms",
                               level: finished ? .info : .warning, source: "Quit")
        return finished
    }

    /// The same step for `applicationWillTerminate`, which must not return before the work is done. The limit of the step
    /// is a task as well, and no task starts while a block of the main queue is what asked for the quit. So this wait has
    /// its own clock, a second behind that limit.
    static func runBlocking(_ name: StaticString, limit: Duration, _ work: @escaping @MainActor () async -> Void) -> Bool {
        var finished: Bool?
        Task { @MainActor in finished = await self.run(name, limit: limit, work) }
        let deadline = ContinuousClock.now.advanced(by: limit + .seconds(1))
        while finished == nil, ContinuousClock.now < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        if finished == nil { DebugLogger.shared.warning("Quit step \(name) could not run", source: "Quit") }
        return finished ?? false
    }

    /// The last thing a quit does. `exit` runs the C++ destructors of ggml, and they abort the app while a GGUF model is
    /// still loaded or in use. So when a step did not finish, the process ends without them: by now everything is saved.
    static func endProcess(everyStepFinished: Bool, exitNow: (Int32) -> Void = { _exit($0) }) {
        if !everyStepFinished {
            DebugLogger.shared.warning("Quit ends without static destructors: a step is still running", source: "Quit")
            UserDefaults.standard.synchronize()
            PrivateProfileDefaults.shared.synchronize()
        }
        DebugLogger.shared.finishWriting()
        if !everyStepFinished { exitNow(0) }
    }
}
