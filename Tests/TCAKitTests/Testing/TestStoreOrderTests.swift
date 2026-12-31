//  TestStoreOrderTests.swift
//  tca-kit

import Foundation
import Testing
@testable import TCAKit

private enum OrderedAction: Equatable {
    case start, alpha, beta, gamma
}

/// Counts and keeps the failures that a TestStore reports
@MainActor
private final class OrderFailureLog {
    private(set) var messages: [String] = []
    func record(_ failure: TestStoreFailure) { messages.append(failure.message) }
}

/// A reducer that returns `effect` for `.start`, and records every other action
private func starting(_ effect: Effect<OrderedAction>) -> Reducer<[OrderedAction], OrderedAction> {
    { _, action, _ in action == .start ? effect : .none }
}

private let recordAction: Reducer<[OrderedAction], OrderedAction> = { state, action, _ in
    if action != .start { state.append(action) }
    return .none
}

private func task(_ action: OrderedAction, seconds: Double = 0) -> Effect<OrderedAction> {
    Effect {
        if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        return action
    }
}

@MainActor
private func makeStore(
    _ failures: OrderFailureLog, _ effects: Effect<OrderedAction>...
) -> TestStore<[OrderedAction], OrderedAction> {
    let combined: Reducer<[OrderedAction], OrderedAction> = { state, action, dependencies in
        Effect.combined(effects.map { starting($0)(&state, action, dependencies) })
    }
    return TestStore(
        initialState: [],
        reducer: ReducerUtilities.combine(recordAction, combined),
        dependencies: .test,
        onFailure: { failures.record($0) }
    )
}

/// `receive` must not depend on the order in which concurrent effects happen to finish.
@Suite struct TestStoreOrderTests {

    /// The order of the parts' actions used to be a race, so each case is repeated often enough to lose it.
    @Test(arguments: [false, true])
    @MainActor func actionsOfCombinedEffectsAreReceivedInReducerOrder(areReady: Bool) async {
        let failures = OrderFailureLog()
        for _ in 0..<150 {
            let store = makeStore(
                failures,
                areReady ? .send(.alpha) : task(.alpha),
                areReady ? .send(.beta) : task(.beta)
            )
            _ = await store.send(.start) { _ in }
            _ = await store.receive(.alpha) { $0 = [.alpha] }
            _ = await store.receive(.beta) { $0 = [.alpha, .beta] }
        }
        #expect(failures.messages.isEmpty)
    }

    @Test @MainActor func aSlowerEffectCanBeReceivedFirst() async {
        let failures = OrderFailureLog()
        let store = makeStore(failures, task(.alpha, seconds: 0.1), .send(.beta))

        _ = await store.send(.start) { _ in }
        _ = await store.receive(.alpha) { $0 = [.alpha] }
        _ = await store.receive(.beta) { $0 = [.alpha, .beta] }

        #expect(failures.messages.isEmpty)
    }

    @Test @MainActor func actionsOfOneSequenceMustBeReceivedInOrder() async {
        let failures = OrderFailureLog()
        let store = makeStore(failures, .sequence([.alpha, .beta]))

        _ = await store.send(.start) { _ in }
        _ = await store.receive(.beta) { _ in }

        #expect(failures.messages == ["Expected to receive beta, but received alpha"])
        #expect(store.state == [.alpha])
    }

    @Test @MainActor func readyActionsOfCombinedEffectsMustBeReceivedInOrder() async {
        let failures = OrderFailureLog()
        let store = makeStore(failures, .send(.alpha), .send(.beta))

        _ = await store.send(.start) { _ in }
        _ = await store.receive(.beta) { _ in }

        #expect(failures.messages == ["Expected to receive beta, but received alpha"])
    }

    @Test @MainActor func aDifferentActionIsReportedOnceEveryEffectHasEnded() async {
        let failures = OrderFailureLog()
        let store = makeStore(failures, .send(.alpha), task(.beta, seconds: 0.1))

        _ = await store.send(.start) { _ in }
        let started = Date()
        _ = await store.receive(.gamma, timeout: 10) { _ in }

        // It names the oldest action, and does not wait for the timeout
        #expect(failures.messages == ["Expected to receive gamma, but received alpha"])
        #expect(Date().timeIntervalSince(started) < 5)
        _ = await store.receive(.beta) { $0 = [.alpha, .beta] }
        #expect(failures.messages.count == 1)
    }

    @Test @MainActor func aDifferentActionIsReportedAtTheTimeoutWhileAnEffectRuns() async {
        let failures = OrderFailureLog()
        let store = makeStore(failures, .send(.alpha), task(.beta, seconds: 1))

        _ = await store.send(.start) { _ in }
        _ = await store.receive(.gamma, timeout: 0.05) { _ in }

        #expect(failures.messages == ["Expected to receive gamma, but received alpha"])
    }

    @Test @MainActor func anActionThatArrivesAsTheTimeRunsOutIsTaken() async {
        let store = Store<[OrderedAction], OrderedAction>(
            initialState: [], reducer: recordAction, dependencies: .test
        )
        let held = HeldEffectAction(action: OrderedAction.alpha, origin: TaskBox(cancellationId: nil), part: nil)
        let taken = Task { @MainActor in
            await store.takeHeldAction(timeout: 60) { $0 == .alpha }
        }
        while store.arrivalWaiters.isEmpty { await Task.yield() }

        // Resumes the caller as its timer does. The action arrives before the caller gets to run again.
        store.arrivalWaiters[0].finish()
        store.holdEffectAction(held)

        #expect(await taken.value == .alpha)
        #expect(store.heldActions.isEmpty)

        // A held action is also taken when there is no time left
        store.holdEffectAction(held)
        #expect(await store.takeHeldAction(timeout: 0) { $0 == .alpha } == .alpha)
    }
}
