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

    /// Splits `0..<count` into ranges and returns the result of each, in order.
    static func mapRanges<Value: Sendable>(
        of count: Int,
        size: Int = 32_768,
        cancellation: ParallelCancellation,
        _ body: @Sendable (Range<Int>) throws -> Value
    ) throws -> [Value] {
        try map(count: (count + size - 1) / size, cancellation: cancellation) { chunk in
            try body(chunk * size..<min((chunk + 1) * size, count))
        }
    }

    /// Computes one value for each index in `0..<count`.
    static func values<Value: BitwiseCopyable & Sendable>(
        count: Int,
        cancellation: ParallelCancellation,
        _ body: @Sendable (Int) -> Value
    ) throws -> [Value] {
        try Array(unsafeUninitializedCapacity: count) { buffer, initializedCount in
            nonisolated(unsafe) let base = buffer.baseAddress
            _ = try mapRanges(of: count, cancellation: cancellation) { range in
                for offset in range { (base! + offset).initialize(to: body(offset)) }
            }
            initializedCount = count
        }
    }

    private static func sortedRuns<Element: Sendable>(
        of elements: [Element],
        cancellation: ParallelCancellation,
        by isBefore: @Sendable (Element, Element) -> Bool
    ) throws -> [[Element]] {
        try mapRanges(of: elements.count, size: max(elements.count / 48, 8_192), cancellation: cancellation) {
            var run = Array(elements[$0])
            try CancellableSort.sort(&run, cancellationCheck: cancellation.check, by: isBefore)
            return run
        }
    }

    /// Sorts on all available cores. Elements that compare as equal can change places.
    static func sort<Element: Sendable>(
        _ elements: inout [Element],
        cancellation: ParallelCancellation,
        by isBefore: @Sendable (Element, Element) -> Bool
    ) throws {
        let count = elements.count
        guard count > 16_384 else {
            return try CancellableSort.sort(&elements, cancellationCheck: cancellation.check, by: isBefore)
        }
        let runs = try sortedRuns(of: elements, cancellation: cancellation, by: isBefore)
        elements = []

        // Each bucket gathers one slice of the order from every run.
        let samples = runs.flatMap { run in stride(from: 0, to: run.count, by: run.count / 32 + 1).map { run[$0] } }
            .sorted(by: isBefore)
        let bucketCount = runs.count
        let splitters = (1..<bucketCount).map { samples[$0 * samples.count / bucketCount] }
        let buckets = try map(count: bucketCount, cancellation: cancellation) { bucket in
            var elements: [Element] = []
            for run in runs {
                let start = bucket == 0 ? 0 : run.partitioningIndex { !isBefore($0, splitters[bucket - 1]) }
                let end = bucket == bucketCount - 1
                    ? run.count
                    : run.partitioningIndex { !isBefore($0, splitters[bucket]) }
                elements.append(contentsOf: run[start..<end])
            }
            try CancellableSort.sort(&elements, cancellationCheck: cancellation.check, by: isBefore)
            return elements
        }
        elements.reserveCapacity(count)
        for bucket in buckets { elements.append(contentsOf: bucket) }
    }
}

nonisolated extension RandomAccessCollection where Index == Int {
    /// The first index whose element satisfies `isInSecondPart`, given that all
    /// elements after it do too.
    func partitioningIndex(where isInSecondPart: (Element) throws -> Bool) rethrows -> Int {
        var low = startIndex
        var high = endIndex
        while low < high {
            let middle = low + (high - low) / 2
            if try isInSecondPart(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
