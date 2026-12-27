import Foundation

struct ChartLayoutFailure: Equatable, Sendable {
    let message: String

    init(error: any Error) {
        let localizedDescription = error.localizedDescription
        message = localizedDescription.isEmpty ? String(describing: error) : localizedDescription
    }
}

struct ChartLayoutReadiness: Equatable, Sendable {
    private(set) var isPending = false
    private(set) var failure: ChartLayoutFailure?
    private(set) var renderedLayoutID: String?
    private(set) var failedLayoutID: String?

    mutating func start() {
        isPending = true
        failure = nil
        failedLayoutID = nil
    }

    mutating func succeed(layoutID: String) {
        isPending = false
        renderedLayoutID = layoutID
    }

    mutating func fail(_ failure: ChartLayoutFailure, layoutID: String) {
        isPending = false
        self.failure = failure
        failedLayoutID = layoutID
    }

    mutating func cancel() {
        isPending = false
    }

    /// Records how the current request ended and returns its output on success.
    mutating func finish<Output>(
        _ outcome: ChartLayoutRequestOutcome<Output>,
        layoutID: String
    ) -> Output? {
        switch outcome {
        case let .success(output):
            succeed(layoutID: layoutID)
            return output
        case let .failure(failure):
            fail(failure, layoutID: layoutID)
            return nil
        case .cancelled:
            cancel()
            return nil
        }
    }
}

struct ChartLayoutPresentationState: Equatable, Sendable {
    let isAwaitingLayout: Bool
    let canUseRenderedLayout: Bool
    let showsFailure: Bool

    init(
        readiness: ChartLayoutReadiness,
        layoutID: String
    ) {
        let hasCurrentRenderedLayout = readiness.renderedLayoutID == layoutID
        let hasCurrentFailure = readiness.failedLayoutID == layoutID

        // A normalized render remains valid during same-semantic resize work.
        isAwaitingLayout = !hasCurrentRenderedLayout
            && (readiness.isPending || !hasCurrentFailure)
        canUseRenderedLayout = hasCurrentRenderedLayout
        showsFailure = !readiness.isPending
            && hasCurrentFailure
            && readiness.failure != nil
    }
}

struct ChartLayoutRequest<Output: Sendable> {
    fileprivate let generation: Int
    fileprivate let task: Task<Output, any Error>
}

enum ChartLayoutRequestOutcome<Output: Sendable> {
    case success(Output)
    case failure(ChartLayoutFailure)
    case cancelled
}

/// Lays a chart out right away, so it changes in the same frame as the rest of the window.
nonisolated enum ImmediateChartLayout {
    /// Most folders take a few milliseconds. The others are laid out in the background.
    private static let timeLimit: Duration = .milliseconds(10)

    /// Returns nil when the layout fails or takes too long.
    static func run<Output>(
        timeLimit: Duration = timeLimit,
        _ layout: (_ cancellationCheck: () throws -> Void) throws -> Output
    ) -> Output? {
        let deadline = ContinuousClock.now + timeLimit
        return try? layout {
            if ContinuousClock.now >= deadline { throw CancellationError() }
        }
    }
}

/// Owns the cancellation and stale-result rules shared by asynchronous chart layouts.
@MainActor
final class ChartLayoutRequestCoordinator<Output: Sendable> {
    private var generation = 0
    private var activeTask: Task<Output, any Error>?

    deinit {
        activeTask?.cancel()
    }

    func start(
        operation: @escaping @Sendable () async throws -> Output
    ) -> ChartLayoutRequest<Output> {
        generation += 1
        activeTask?.cancel()

        let task = Task(priority: .userInitiated) {
            try await operation()
        }
        activeTask = task
        return ChartLayoutRequest(generation: generation, task: task)
    }

    /// Stops the active request and ignores its result.
    func cancel() {
        generation += 1
        activeTask?.cancel()
        activeTask = nil
    }

    /// Returns nil when a newer request started after this one.
    func outcome(
        for request: ChartLayoutRequest<Output>
    ) async -> ChartLayoutRequestOutcome<Output>? {
        do {
            let output = try await withTaskCancellationHandler {
                try await request.task.value
            } onCancel: {
                request.task.cancel()
            }
            try Task.checkCancellation()
            guard isCurrent(request) else { return nil }

            activeTask = nil
            return .success(output)
        } catch is CancellationError {
            guard isCurrent(request) else { return nil }

            activeTask = nil
            return .cancelled
        } catch {
            guard isCurrent(request) else { return nil }

            activeTask = nil
            return .failure(ChartLayoutFailure(error: error))
        }
    }

    private func isCurrent(_ request: ChartLayoutRequest<Output>) -> Bool {
        generation == request.generation
    }
}
