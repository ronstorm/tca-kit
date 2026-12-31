//  TestStoreRealActionTests.swift
//  tca-kit

import Foundation
import Testing
@testable import TCAKit

/// Actions for these tests. The state records the name of each action applied to it.
private enum RealAction: Equatable {
    case start, restart, next, cancel, other, alpha, beta, gamma, extra
}

/// Records the messages of the failures that a TestStore reports, in order
@MainActor
private final class RealFailureLog {
    private(set) var messages: [String] = []

    func record(_ failure: TestStoreFailure) {
        messages.append(failure.message)
    }
}

/// A one-shot gate that the test opens, so that an effect waits for something the test controls
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// Lets a test check whether a main-actor task ran
@MainActor
private final class RealProbe {
    var didRun = false
}

/// A reducer that appends the name of each action to the state, and returns the effect `effect` gives
private func recording(
    _ effect: @escaping (RealAction) -> Effect<RealAction>
) -> Reducer<[String], RealAction> {
    { state, action, _ in
        state.append(String(describing: action))
        return effect(action)
    }
}

@MainActor
private func makeStore(
    failures: RealFailureLog,
    reducer: @escaping Reducer<[String], RealAction>
) -> TestStore<[String], RealAction> {
    TestStore(
        initialState: [],
        reducer: reducer,
        dependencies: Dependencies.test,
        onFailure: { failures.record($0) }
    )
}

/// Waits until the store holds `count` actions. It checks every millisecond, for up to five seconds,
/// and returns as soon as the count is reached, so the wait is a condition, not a fixed delay.
@MainActor
private func waitUntilHeld<State, Action>(_ store: TestStore<State, Action>, count: Int) async {
    var attempts = 0
    while store.heldActionCount < count && attempts < 5_000 {
        attempts += 1
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
}

@Suite struct TestStoreRealActionTests {

    @Test @MainActor func receiveFailsOnceWhenNoEffectSendsAnAction() async {
        let failures = RealFailureLog()
        let store = makeStore(failures: failures, reducer: recording { _ in .none })

        _ = await store.send(.alpha) { $0 = ["alpha"] }
        _ = await store.receive(.beta, timeout: 0.05) { _ in }

        #expect(failures.messages.count == 1)
        #expect(store.state == ["alpha"])
        #expect(store.currentTranscript.steps.count == 1)
    }

    @Test @MainActor func receiveOfADifferentActionFailsOnceNamingBothActions() async {
        let failures = RealFailureLog()
        let store = makeStore(failures: failures, reducer: recording { action in
            if action == .start { return .send(.beta) }
            return .none
        })

        _ = await store.send(.start) { $0 = ["start"] }
        _ = await store.receive(.gamma) { $0 = ["start", "beta"] }

        #expect(failures.messages == ["Expected to receive gamma, but received beta"])
        #expect(store.state == ["start", "beta"])
        let steps = store.currentTranscript.steps
        #expect(steps.count == 2)
        #expect(steps[1].type == .receive)
        #expect(steps[1].action == .beta)
    }

    @Test @MainActor func actionFromEffectWithIDIsAppliedOnce() async {
        let failures = RealFailureLog()
        let store = makeStore(failures: failures, reducer: recording { action in
            if action == .start { return Effect.send(.alpha).cancellable(id: "work") }
            return .none
        })

        _ = await store.send(.start) { $0 = ["start"] }
        _ = await store.receive(.alpha) { $0 = ["start", "alpha"] }
        _ = await store.receive(.alpha, timeout: 0.05) { _ in }

        #expect(failures.messages.count == 1)
        #expect(store.state == ["start", "alpha"])
    }

    @Test @MainActor func actionDeliveredBeforeReceiveIsAppliedOnce() async {
        let failures = RealFailureLog()
        let store = makeStore(failures: failures, reducer: recording { action in
            if action == .start { return .send(.alpha) }
            return .none
        })

        _ = await store.send(.start) { $0 = ["start"] }
        await waitUntilHeld(store, count: 1)
        #expect(store.heldActionCount == 1)
        #expect(store.state == ["start"])

        _ = await store.receive(.alpha) { $0 = ["start", "alpha"] }
        _ = await store.receive(.alpha, timeout: 0.05) { _ in }

        #expect(store.state == ["start", "alpha"])
        #expect(failures.messages.count == 1)
    }

    @Test @MainActor func everyActionOfASequenceIsReceivedOnce() async {
        let failures = RealFailureLog()
        let store = makeStore(failures: failures, reducer: recording { action in
            if action == .start { return .sequence([.alpha, .beta, .gamma]) }
            return .none
        })

        _ = await store.send(.start) { $0 = ["start"] }
        // The effect itself delivers all three actions, and none is applied before it is received
        await waitUntilHeld(store, count: 3)
        #expect(store.heldActionCount == 3)
        #expect(store.state == ["start"])

        _ = await store.receive(.alpha) { $0 = ["start", "alpha"] }
        _ = await store.receive(.beta) { $0 = ["start", "alpha", "beta"] }
        _ = await store.receive(.gamma) { $0 = ["start", "alpha", "beta", "gamma"] }

        #expect(store.heldActionCount == 0)
        #expect(store.state == ["start", "alpha", "beta", "gamma"])
        #expect(store.currentTranscript.steps.count == 4)
        #expect(failures.messages.isEmpty)
    }

    @Test @MainActor func everyActionOfACombinedEffectIsReceivedOnce() async {
        let failures = RealFailureLog()
        let gate = Gate()
        let sendsA: Reducer<[String], RealAction> = { _, action, _ in
            action == .start ? Effect.send(.alpha) : .none
        }
        // Its action waits for the gate, so the order of the two parts' actions is fixed
        let sendsBLater: Reducer<[String], RealAction> = { _, action, _ in
            guard action == .start else { return .none }
            return Effect { await gate.wait(); return RealAction.beta }
        }
        let store = makeStore(
            failures: failures,
            reducer: ReducerUtilities.combine(recording { _ in .none }, sendsA, sendsBLater)
        )

        _ = await store.send(.start) { $0 = ["start"] }
        // Each part's action is delivered and held, not applied, before it is received
        await waitUntilHeld(store, count: 1)
        #expect(store.heldActionCount == 1)
        #expect(store.state == ["start"])
        _ = await store.receive(.alpha) { $0 = ["start", "alpha"] }
        #expect(store.heldActionCount == 0)

        await gate.open()
        await waitUntilHeld(store, count: 1)
        #expect(store.heldActionCount == 1)
        #expect(store.state == ["start", "alpha"])
        _ = await store.receive(.beta) { $0 = ["start", "alpha", "beta"] }

        #expect(store.heldActionCount == 0)
        #expect(store.state == ["start", "alpha", "beta"])
        #expect(failures.messages.isEmpty)
    }

    @Test @MainActor func heldActionIsNotReceivedAfterItsEffectIsCancelledByID() async {
        let failures = RealFailureLog()
        let store = makeStore(failures: failures, reducer: recording { action in
            switch action {
            case .start: return Effect.sequence([.alpha, .beta]).cancellable(id: "seq")
            case .alpha: return Effect.cancel(id: "seq")
            default: return .none
            }
        })

        _ = await store.send(.start) { $0 = ["start"] }
        _ = await store.receive(.alpha) { $0 = ["start", "alpha"] }
        _ = await store.receive(.beta, timeout: 0.05) { _ in }

        #expect(failures.messages.count == 1)
        #expect(store.state == ["start", "alpha"])
        #expect(store.currentTranscript.steps.count == 2)
    }

    @Test @MainActor func heldActionsAreDroppedWhenTheirIDIsRestarted() async {
        let failures = RealFailureLog()
        let store = makeStore(failures: failures, reducer: recording { action in
            switch action {
            case .start: return Effect.sequence([.alpha, .beta]).cancellable(id: "seq")
            case .restart: return Effect.send(.gamma).cancellable(id: "seq", cancelInFlight: true)
            default: return .none
            }
        })

        _ = await store.send(.start) { $0 = ["start"] }
        await waitUntilHeld(store, count: 2)
        #expect(store.heldActionCount == 2)

        _ = await store.send(.restart) { $0 = ["start", "restart"] }
        _ = await store.receive(.gamma) { $0 = ["start", "restart", "gamma"] }
        _ = await store.receive(.alpha, timeout: 0.05) { _ in }

        #expect(failures.messages.count == 1)
        #expect(store.state == ["start", "restart", "gamma"])
    }

    @Test @MainActor func heldActionOfAnEffectWithoutIDSurvivesTheNextOne() async {
        let failures = RealFailureLog()
        let store = makeStore(failures: failures, reducer: recording { action in
            switch action {
            case .start: return .send(.alpha)
            case .next: return .send(.beta)
            default: return .none
            }
        })

        _ = await store.send(.start) { $0 = ["start"] }
        await waitUntilHeld(store, count: 1)
        _ = await store.send(.next) { $0 = ["start", "next"] }
        _ = await store.receive(.alpha) { $0 = ["start", "next", "alpha"] }
        _ = await store.receive(.beta) { $0 = ["start", "next", "alpha", "beta"] }

        #expect(store.state == ["start", "next", "alpha", "beta"])
        #expect(failures.messages.isEmpty)
    }

    @Test @MainActor func sendWhileActionIsHeldExcludesTheHeldChange() async {
        let failures = RealFailureLog()
        let store = makeStore(failures: failures, reducer: recording { action in
            action == .start ? Effect.send(.extra) : .none
        })

        _ = await store.send(.start) { $0 = ["start"] }
        await waitUntilHeld(store, count: 1)
        _ = await store.send(.other) { $0 = ["start", "other"] }
        _ = await store.receive(.extra) { $0 = ["start", "other", "extra"] }

        #expect(store.state == ["start", "other", "extra"])
        #expect(failures.messages.isEmpty)
    }

    @Test @MainActor func sendWhileReceiveIsWaitingIsPartOfTheStateBeforeTheAction() async {
        let failures = RealFailureLog()
        let gate = Gate()
        let store = makeStore(failures: failures, reducer: recording { action in
            if action == .start {
                return Effect { await gate.wait(); return RealAction.extra }.cancellable(id: "work")
            }
            return .none
        })

        _ = await store.send(.start) { $0 = ["start"] }

        // Runs while receive is waiting, so this send comes before the action arrives
        Task { @MainActor in
            _ = await store.send(.other) { $0.append("other") }
            await gate.open()
        }
        _ = await store.receive(.extra) { $0.append("extra") }

        #expect(store.state == ["start", "other", "extra"])
        #expect(store.currentTranscript.steps.last?.previousState == ["start", "other"])
        #expect(failures.messages.isEmpty)
    }

    @Test @MainActor func receiveReturnsWhenTheActionArrivesWithoutBlockingTheMainActor() async {
        let failures = RealFailureLog()
        let gate = Gate()
        let probe = RealProbe()
        let store = makeStore(failures: failures, reducer: recording { action in
            if action == .start {
                return Effect { await gate.wait(); return RealAction.extra }
            }
            return .none
        })

        _ = await store.send(.start) { $0 = ["start"] }

        // This task can run on the main actor only while receive is waiting. It opens the gate,
        // so the action arrives. If receive blocked the main actor, the gate would never open.
        Task { @MainActor in
            probe.didRun = true
            await gate.open()
        }
        let started = Date()
        _ = await store.receive(.extra, timeout: 10) { $0 = ["start", "extra"] }
        let elapsed = Date().timeIntervalSince(started)

        #expect(probe.didRun)
        #expect(elapsed < 5)
        #expect(failures.messages.isEmpty)
    }
}
