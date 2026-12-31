//  TestStoreFailureTests.swift
//  tca-kit

import Foundation
import Testing
@testable import TCAKit

/// A failed `send` or `receive` assertion is reported to `onFailure` instead of stopping the process.
@Suite struct TestStoreFailureTests {
    struct CounterState: Equatable {
        var count = 0
    }

    enum CounterAction: Equatable {
        case increment
        case load
        case loaded
    }

    /// Collects the failures reported by a store.
    final class FailureLog {
        var failures: [TestStoreFailure] = []
    }

    static func reduce(
        state: inout CounterState,
        action: CounterAction,
        dependencies: Dependencies
    ) -> Effect<CounterAction> {
        switch action {
        case .increment:
            state.count += 1
        case .load:
            return Effect.send(.loaded)
        case .loaded:
            state.count += 10
        }
        return .none
    }

    @MainActor
    private func makeStore(_ log: FailureLog) async -> TestStore<CounterState, CounterAction> {
        await TestStore(
            initialState: CounterState(),
            reducer: Self.reduce,
            dependencies: Dependencies.test,
            onFailure: { log.failures.append($0) }
        )
    }

    @Test @MainActor func sendWrongValueReportsOneFailureWithBothStates() async {
        let log = FailureLog()
        let store = await makeStore(log)

        _ = await store.send(.increment) { $0.count = 5 }

        #expect(log.failures.count == 1)
        let message = log.failures.first?.message ?? ""
        #expect(message.contains("count: 5"))
        #expect(message.contains("count: 1"))
    }

    @Test @MainActor func receiveWrongValueReportsOneFailureWithBothStates() async {
        let log = FailureLog()
        let store = await makeStore(log)

        _ = await store.send(.load) { _ in }
        _ = await store.receive(.loaded) { $0.count = 3 }

        #expect(log.failures.count == 1)
        let message = log.failures.first?.message ?? ""
        #expect(message.contains("count: 3"))
        #expect(message.contains("count: 10"))
    }

    @Test @MainActor func failureIsRecordedForTheRunningTest() async {
        await withKnownIssue {
            let store = await TestStore(
                initialState: CounterState(),
                reducer: Self.reduce,
                dependencies: Dependencies.test,
                onFailure: { failure in
                    Issue.record(
                        Comment(rawValue: failure.message),
                        sourceLocation: SourceLocation(
                            fileID: String(describing: failure.fileID),
                            filePath: String(describing: failure.filePath),
                            line: Int(failure.line),
                            column: Int(failure.column)
                        )
                    )
                }
            )
            _ = await store.send(.increment) { $0.count = 5 }
        }
    }

    @Test @MainActor func failureReportsTheFileAndLineOfTheFailingCall() async throws {
        let log = FailureLog()
        let store = await makeStore(log)
        let expectedFileID = #fileID
        let expectedLine = #line + 2

        _ = await store.send(.increment) { $0.count = 5 }

        let failure = try #require(log.failures.first)
        #expect(String(describing: failure.fileID) == expectedFileID)
        #expect(failure.line == UInt(expectedLine))
        #expect(failure.column > 0)
    }

    @Test @MainActor func testGoesOnAfterFailure() async {
        let log = FailureLog()
        let store = await makeStore(log)

        _ = await store.send(.increment) { $0.count = 5 }
        #expect(store.state.count == 1)

        _ = await store.send(.increment) { $0.count = 2 }

        #expect(log.failures.count == 1)
        #expect(store.state.count == 2)
        let steps = store.finish().steps
        #expect(steps.count == 2)
        #expect(steps[0].newState.count == 1)
        #expect(steps[1].newState.count == 2)
    }

    @Test @MainActor func failedReceiveLeavesActualStateForTheNextStep() async {
        let log = FailureLog()
        let store = await makeStore(log)

        _ = await store.send(.load) { _ in }
        _ = await store.receive(.loaded) { $0.count = 3 }
        #expect(store.state.count == 10)

        _ = await store.send(.increment) { $0.count = 11 }

        #expect(log.failures.count == 1)
        #expect(store.state.count == 11)
    }

    @Test @MainActor func handlerRunsBeforeTheCallReturns() async {
        let log = FailureLog()
        let store = await makeStore(log)

        _ = await store.send(.increment) { $0.count = 5 }

        // The handler was called by the time send returned, from the same call.
        #expect(log.failures.count == 1)
    }
}
