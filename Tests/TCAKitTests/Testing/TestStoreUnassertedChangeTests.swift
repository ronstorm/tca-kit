//  TestStoreUnassertedChangeTests.swift
//  tca-kit

import Foundation
import Testing
@testable import TCAKit

/// Every change that `send` or `receive` makes must be asserted. A change that the assert closure
/// leaves out is reported to `onFailure`, even when the closure asserts other changes.
@Suite struct TestStoreUnassertedChangeTests {
    /// Two properties, so that a change to one can go unasserted while the other is asserted.
    struct Pair: Equatable {
        var count = 0
        var message = ""
    }

    enum PairAction: Equatable {
        case change
        case noop
        case load
        case loaded
    }

    /// Not Equatable, so states are compared by their descriptions.
    struct Plain {
        var count = 0
    }

    enum PlainAction {
        case bump
    }

    /// Equatable, but its description leaves out `secret`.
    struct Hidden: Equatable, CustomStringConvertible {
        var count = 0
        var secret = 0

        var description: String { "Hidden(count: \(count))" }
    }

    enum HiddenAction: Equatable {
        case bumpSecret
    }

    /// Collects the failures reported by a store.
    final class FailureLog {
        var failures: [TestStoreFailure] = []
    }

    static func reducePair(
        state: inout Pair,
        action: PairAction,
        dependencies: Dependencies
    ) -> Effect<PairAction> {
        switch action {
        case .change, .loaded:
            state.count = 1
            state.message = "x"
        case .load:
            return Effect.send(.loaded)
        case .noop:
            break
        }
        return .none
    }

    @MainActor
    private func makePairStore(_ log: FailureLog) async -> TestStore<Pair, PairAction> {
        await TestStore(
            initialState: Pair(),
            reducer: Self.reducePair,
            dependencies: Dependencies.test,
            onFailure: { log.failures.append($0) }
        )
    }

    // MARK: - send

    @Test @MainActor func sendAssertingOneOfTwoChangesReportsOneFailure() async {
        let log = FailureLog()
        let store = await makePairStore(log)

        _ = await store.send(.change) { $0.count = 1 }

        #expect(log.failures.count == 1)
        let message = log.failures.first?.message ?? ""
        // The expected state starts from the state before the action, with only count changed.
        #expect(message.contains("count: 1, message: \"\")"))
        #expect(message.contains("count: 1, message: \"x\")"))
    }

    @Test @MainActor func sendWithEmptyClosureFailsWhenTheStateChanges() async {
        let log = FailureLog()
        let store = await makePairStore(log)

        _ = await store.send(.change) { _ in }

        #expect(log.failures.count == 1)
    }

    @Test @MainActor func sendWithEmptyClosureFailsWhenANonEquatableStateChanges() async {
        let log = FailureLog()
        let store = await TestStore<Plain, PlainAction>(
            initialState: Plain(),
            reducer: { state, _, _ in
                state.count += 1
                return .none
            },
            dependencies: Dependencies.test,
            onFailure: { log.failures.append($0) }
        )

        _ = await store.send(.bump) { _ in }

        #expect(log.failures.count == 1)
    }

    @Test @MainActor func sendAssertingEveryChangeReportsNoFailure() async {
        let log = FailureLog()
        let store = await makePairStore(log)

        _ = await store.send(.change) { state in
            state.count = 1
            state.message = "x"
        }

        #expect(log.failures.isEmpty)
        #expect(store.state == Pair(count: 1, message: "x"))
    }

    @Test @MainActor func sendWithEmptyClosurePassesWhenNothingChanged() async {
        let log = FailureLog()
        let store = await makePairStore(log)

        _ = await store.send(.noop) { _ in }

        #expect(log.failures.isEmpty)
    }

    // MARK: - receive

    @Test @MainActor func receiveAssertingOneOfTwoChangesReportsOneFailure() async {
        let log = FailureLog()
        let store = await makePairStore(log)

        _ = await store.send(.load) { _ in }
        _ = await store.receive(.loaded) { $0.count = 1 }

        #expect(log.failures.count == 1)
        let message = log.failures.first?.message ?? ""
        #expect(message.contains("count: 1, message: \"\")"))
        #expect(message.contains("count: 1, message: \"x\")"))
    }

    @Test @MainActor func receiveWithEmptyClosureFailsWhenTheStateChanges() async {
        let log = FailureLog()
        let store = await makePairStore(log)

        _ = await store.send(.load) { _ in }
        _ = await store.receive(.loaded) { _ in }

        #expect(log.failures.count == 1)
    }

    @Test @MainActor func receiveAssertingEveryChangeReportsNoFailure() async {
        let log = FailureLog()
        let store = await makePairStore(log)

        _ = await store.send(.load) { _ in }
        _ = await store.receive(.loaded) { state in
            state.count = 1
            state.message = "x"
        }

        #expect(log.failures.isEmpty)
        #expect(store.state == Pair(count: 1, message: "x"))
    }

    // MARK: - Equatable states

    @Test @MainActor func anUnassertedChangeHiddenByTheDescriptionIsReported() async {
        let log = FailureLog()
        let store = await TestStore<Hidden, HiddenAction>(
            initialState: Hidden(),
            reducer: { state, _, _ in
                state.secret += 1
                return .none
            },
            dependencies: Dependencies.test,
            onFailure: { log.failures.append($0) }
        )

        _ = await store.send(.bumpSecret) { _ in }

        #expect(log.failures.count == 1)
    }

    @Test @MainActor func aChangeHiddenByTheDescriptionIsAssertedWithoutFailure() async {
        let log = FailureLog()
        let store = await TestStore<Hidden, HiddenAction>(
            initialState: Hidden(),
            reducer: { state, _, _ in
                state.secret += 1
                return .none
            },
            dependencies: Dependencies.test,
            onFailure: { log.failures.append($0) }
        )

        _ = await store.send(.bumpSecret) { $0.secret = 1 }

        #expect(log.failures.isEmpty)
    }
}
