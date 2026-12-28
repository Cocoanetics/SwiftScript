import Testing
import Dispatch
import Foundation
@testable import SwiftScriptInterpreter

/// Issue #20: cancelling the `Task` that runs `eval` is the embedder's
/// kill switch. It must stop compute-bound scripts, and scripts must not
/// be able to absorb it with `catch` / `try?`.
///
/// Serialized because each looping script occupies a thread of Swift's
/// concurrency pool until it is cancelled; several at once would starve
/// the suites running in parallel on a machine with few cores.
@Suite("Host cancellation (issue #20)", .serialized)
struct HostCancellationTests {

    private enum Outcome: Equatable {
        case cancelled
        case finished
        case failed(String)
        case stillRunning
    }

    /// Bridges covering the shapes in which cancellation surfaces.
    private struct HostModule: BuiltinModule {
        let name = "Host"
        func register(into i: Interpreter) {
            i.bridges["init Gate()"] = .`init` { _ in
                .opaque(typeName: "Gate", value: "g")
            }
            i.bridges["func Gate.wait()"] = .method { _, _ in
                try await Task.sleep(nanoseconds: 60_000_000_000)
                return .void
            }
            // URLSession's shape: its own error, not `CancellationError`.
            i.bridges["func Gate.load()"] = .method { _, _ in
                do {
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                } catch {
                    throw URLError(.cancelled)
                }
                return .void
            }
            // Raised by the host while the script's own task is live,
            // boxed the way generated bridges box their gate errors.
            i.bridges["func Gate.boxed()"] = .method { _, _ in
                throw UserThrowSignal(
                    value: .opaque(typeName: "Error", value: CancellationError())
                )
            }
            i.bridges["func Gate.stream()"] = .method { _, _ in
                let (stream, continuation) = AsyncStream<Int>.makeStream()
                var iterator = stream.makeAsyncIterator()
                return .opaque(typeName: "AsyncStream", value: AsyncStreamBox {
                    // Keeps the stream open; only cancellation ends it.
                    _ = continuation
                    return await iterator.next().map { .int($0) }
                })
            }
        }
    }

    private static func outcome(
        of script: String,
        started: @escaping @Sendable () -> Void = {},
        printed: @escaping @Sendable (String) -> Void
    ) async -> Outcome {
        let interp = Interpreter(output: { printed($0) })
        interp.registerOnImport("Host", module: HostModule())
        interp.registerGlobal(name: "started") { _ in
            started()
            return .void
        }
        interp.registerGlobal(name: "wait") { _ in
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return .void
        }
        do {
            _ = try await interp.eval("import Host\n" + script)
            return .finished
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed("\(error)")
        }
    }

    /// Runs `script` in its own task, cancels it shortly after the script
    /// calls `started()`, and reports how `eval` ended plus what the
    /// script printed. A script that ignores the cancel is reported as
    /// `.stillRunning` rather than hanging the test run.
    ///
    /// The cancel comes from a plain thread: a looping script may hold the
    /// only thread of the concurrency pool, so a task might never run.
    private func cancelOnceStarted(_ script: String) async -> (outcome: Outcome, output: String) {
        let (outcomes, outcomeSink) = AsyncStream<Outcome>.makeStream()
        let (lines, lineSink) = AsyncStream<String>.makeStream()
        let started = DispatchSemaphore(value: 0)
        let ended = DispatchSemaphore(value: 0)

        let run = Task.detached {
            let outcome = await Self.outcome(
                of: script,
                started: { started.signal() },
                printed: { lineSink.yield($0) }
            )
            outcomeSink.yield(outcome)
            // Also releases the canceller if the script never got going.
            started.signal()
            ended.signal()
        }
        Thread.detachNewThread {
            started.wait()
            Thread.sleep(forTimeInterval: 0.02)
            run.cancel()
            if ended.wait(timeout: .now() + 60) == .timedOut {
                outcomeSink.yield(.stillRunning)
            }
        }
        var outcome = Outcome.stillRunning
        for await first in outcomes { outcome = first; break }

        lineSink.finish()
        var output = ""
        for await line in lines { output += line }
        return (outcome, output)
    }

    @Test(arguments: [
        // Empty bodies execute no statement: only the loop can notice.
        "while true { }",
        "repeat { } while true",
        "for _ in 0..<9_000_000_000_000 { }",
        "var n = 0\nwhile true { n += 1 }",
        "func spin() { while true { } }\nspin()",
        "_ = [1].map { x in\n while true { }\n return x\n}",
        // Neither script cleanup nor a catch-all may outlive the cancel.
        "do {\n defer { while true { } }\n while true { }\n} catch { }",
        "while true {\n do { while true { } } catch { }\n}",
    ])
    func computeBoundScriptStops(_ loop: String) async {
        let result = await cancelOnceStarted("started()\n" + loop)
        #expect(result.outcome == .cancelled)
    }

    @Test(arguments: [
        "wait()",
        "try await Task.sleep(nanoseconds: 60_000_000_000)",
        "Gate().wait()",
        "Gate().load()",
        "for await _ in Gate().stream() { }",
    ])
    func scriptCannotSwallowHostCancellation(_ call: String) async {
        let result = await cancelOnceStarted("""
            started()
            do {
                \(call)
                print("returned")
            } catch {
                print("caught")
            }
            print("carried on")
            """)
        #expect(result.outcome == .cancelled)
        #expect(result.output == "")
    }

    @Test(arguments: ["wait()", "Gate().wait()", "Gate().load()"])
    func optionalTryCannotSwallowHostCancellation(_ call: String) async {
        // Nothing follows the `try?`, so no later statement can notice.
        let result = await cancelOnceStarted("started()\n_ = try? \(call)")
        #expect(result.outcome == .cancelled)
    }

    @Test func cancellationDuringDeferStillReachesTheHost() async {
        let result = await cancelOnceStarted("""
            func work() {
                defer { started(); while true { } }
            }
            work()
            """)
        #expect(result.outcome == .cancelled)
    }

    @Test func boxedCancellationErrorIsUncatchable() async {
        let (lines, lineSink) = AsyncStream<String>.makeStream()
        let outcome = await Self.outcome(
            of: "do { Gate().boxed() } catch { print(\"caught\") }",
            printed: { lineSink.yield($0) }
        )
        lineSink.finish()
        var output = ""
        for await line in lines { output += line }
        #expect(outcome == .cancelled)
        #expect(output == "")
    }

    @Test func interpreterIsUsableAfterCancellation() async throws {
        let interp = Interpreter(output: { _ in })
        let run = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await interp.eval("while true { }")
        }
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(try await interp.eval("1 + 2") == .int(3))
    }
}
