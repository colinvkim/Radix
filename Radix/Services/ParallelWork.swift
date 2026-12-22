import Dispatch
import os

/// Carries task cancellation into synchronous work on threads that have no
/// current task. Set it from `withTaskCancellationHandler`.
nonisolated final class ParallelCancellation: Sendable {
    private let isCancelled = OSAllocatedUnfairLock(initialState: false)

    func cancel() {
        isCancelled.withLock { $0 = true }
    }

    func check() throws {
        if isCancelled.withLock({ $0 }) {
            throw CancellationError()
        }
    }
}

nonisolated enum ParallelWork {
    /// Runs `body` for every index on all available cores and returns once each
    /// call has finished. After a failure or cancellation, unstarted indices are
    /// skipped. The lowest failing index that ran decides the thrown error.
    static func run(
        count: Int,
        cancellation: ParallelCancellation,
        _ body: @Sendable (Int) throws -> Void
    ) throws {
        try cancellation.check()
        let failure = OSAllocatedUnfairLock<(index: Int, error: any Error)?>(initialState: nil)
        DispatchQueue.concurrentPerform(iterations: count) { index in
            // Earlier indices still run, so the reported error does not depend on timing.
            guard failure.withLock({ $0.map { index < $0.index } ?? true }) else { return }
            do {
                try cancellation.check()
                try body(index)
            } catch {
                failure.withLock { current in
                    if current.map({ index < $0.index }) ?? true {
                        current = (index, error)
                    }
                }
            }
        }
        try cancellation.check()
        if let failure = failure.withLock({ $0 }) {
            throw failure.error
        }
    }
    /// Returns the results of `body` in index order.
    static func map<Value: Sendable>(
        count: Int,
        cancellation: ParallelCancellation,
        _ body: @Sendable (Int) throws -> Value
    ) throws -> [Value] {
        var results = [Value?](repeating: nil, count: count)
        try results.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let slots = buffer
            try run(count: count, cancellation: cancellation) { index in
                slots[index] = try body(index)
            }
        }
        return results.map { $0! }
    }
}
