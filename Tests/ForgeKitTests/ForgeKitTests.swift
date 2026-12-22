import ForgeKit
import Testing

/// Intentionally non-`Sendable` reference state owned by `IsolationCoordinator`.
/// Passing this to a plain `async` function without `isolated` or `sending`
/// compiles in Swift 6 only when `NonisolatedNonsendingByDefault` is enabled,
/// because the callee inherits the actor's isolation instead of crossing an
/// isolation boundary.
private final class IsolatedLedger {
    var total = 0
    var entries: [Int] = []
}

/// Plain `nonisolated` async function (implicitly `nonisolated(nonsending)` under
/// `NonisolatedNonsendingByDefault`). Must remain isolated to its caller before
/// and after suspension points.
private func recordInheritingCallerIsolation(
    into ledger: IsolatedLedger,
    values: [Int],
    verifyIsolation: @Sendable () -> Void
) async -> Int {
    verifyIsolation()
    for value in values {
        let computed = await squareConcurrently(value)
        verifyIsolation()
        ledger.entries.append(computed)
        ledger.total += computed
        await Task.yield()
        verifyIsolation()
    }
    return ledger.total
}

/// Plain `nonisolated` async helper that appends one result while staying on
/// the caller's actor isolation across a suspension point.
private func appendInheritingCallerIsolation(
    into ledger: IsolatedLedger,
    value: Int,
    verifyIsolation: @Sendable () -> Void
) async {
    verifyIsolation()
    await Task.yield()
    verifyIsolation()
    ledger.entries.append(value)
    ledger.total += value
}

/// Explicitly opts into running off the caller's actor on the concurrent pool.
@concurrent
private func squareConcurrently(_ value: Int) async -> Int {
    value * value
}

private actor IsolationCoordinator {
    private let ledger = IsolatedLedger()

    nonisolated func assertCurrentIsolation() {
        #if os(macOS) || os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        if #available(macOS 14.0, iOS 17.0, tvOS 17.0, watchOS 10.0, visionOS 1.0, *) {
            preconditionIsolated("Expected execution to remain isolated to IsolationCoordinator")
        }
        #else
        preconditionIsolated("Expected execution to remain isolated to IsolationCoordinator")
        #endif
    }

    func recordSequentially(_ values: [Int]) async -> (total: Int, entries: [Int]) {
        let returnedTotal = await recordInheritingCallerIsolation(
            into: ledger,
            values: values,
            verifyIsolation: { self.assertCurrentIsolation() }
        )
        return (returnedTotal, ledger.entries)
    }

    func collectStructuredSquares(_ values: [Int]) async -> (total: Int, orderedEntries: [Int]) {
        let indexedResults = await withTaskGroup(of: (index: Int, squared: Int).self) { group in
            for (index, value) in values.enumerated() {
                group.addTask {
                    let squared = await squareConcurrently(value)
                    return (index, squared)
                }
            }

            var collected: [(index: Int, squared: Int)] = []
            collected.reserveCapacity(values.count)
            for await item in group {
                assertCurrentIsolation()
                collected.append(item)
            }
            return collected.sorted { $0.index < $1.index }
        }

        for item in indexedResults {
            await appendInheritingCallerIsolation(
                into: ledger,
                value: item.squared,
                verifyIsolation: { self.assertCurrentIsolation() }
            )
        }

        return (ledger.total, ledger.entries)
    }
}

private enum CancellationOutcome: Sendable, Equatable {
    case triggerCancellation
    case observedCancellation
    case completedWithoutCancellation
}

@Suite("Swift 6 Concurrency Baseline")
struct ForgeKitConcurrencyBaselineTests {
    @Test("Plain nonisolated async helpers inherit caller actor isolation")
    func nonisolatedAsyncInheritsCallerActorIsolation() async {
        let coordinator = IsolationCoordinator()
        let result = await coordinator.recordSequentially([2, 3, 4])

        #expect(result.entries == [4, 9, 16])
        #expect(result.total == 29)
    }

    @Test("Structured task group combines @concurrent child work with caller-isolated actor state")
    func structuredTaskGroupAggregatesConcurrentWorkOnActor() async {
        let coordinator = IsolationCoordinator()
        let result = await coordinator.collectStructuredSquares([1, 2, 3, 4, 5])

        #expect(result.orderedEntries == [1, 4, 9, 16, 25])
        #expect(result.total == 55)
    }

    @Test("Structured child tasks deterministically observe cooperative cancellation")
    func structuredTaskGroupPropagatesCancellationDeterministically() async {
        let (armedStream, armedContinuation) = AsyncStream<Void>.makeStream()
        let (cancelStream, cancelContinuation) = AsyncStream<Void>.makeStream()

        let outcomes = await withTaskGroup(of: CancellationOutcome.self) { group in
            group.addTask {
                await withTaskCancellationHandler {
                    armedContinuation.yield()
                    armedContinuation.finish()
                    for await _ in cancelStream {}
                } onCancel: {
                    cancelContinuation.finish()
                }
                return Task.isCancelled ? .observedCancellation : .completedWithoutCancellation
            }

            group.addTask {
                for await _ in armedStream {}
                return .triggerCancellation
            }

            var sawTrigger = false
            var sawCancellation = false
            var sawUnexpectedCompletion = false

            while let outcome = await group.next() {
                switch outcome {
                case .triggerCancellation:
                    sawTrigger = true
                    group.cancelAll()
                case .observedCancellation:
                    sawCancellation = true
                case .completedWithoutCancellation:
                    sawUnexpectedCompletion = true
                }
            }

            return (sawTrigger, sawCancellation, sawUnexpectedCompletion)
        }

        #expect(outcomes.0)
        #expect(outcomes.1)
        #expect(!outcomes.2)
    }
}
