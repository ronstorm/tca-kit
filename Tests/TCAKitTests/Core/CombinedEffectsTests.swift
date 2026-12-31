//  CombinedEffectsTests.swift
//  tca-kit

import Foundation
import Testing
@testable import TCAKit

/// A flag that an operation sets from a background task, and a test waits on.
final class CombinedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

/// Records whether each call happened on the main thread.
final class MainThreadCallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []
    var snapshot: [Bool] { lock.lock(); defer { lock.unlock() }; return values }
    func record() { lock.lock(); values.append(Thread.isMainThread); lock.unlock() }
}

/// Holds a weak reference, so a test can check that the object it pointed to was released.
final class WeakBox<Value: AnyObject> { weak var value: Value?; init(_ value: Value?) { self.value = value } }

enum CombinedStep: Equatable {
    case start
    case next
    case stop
    case record(String)
}

/// Identity mappings for the `scope` calls below, which keep every state and action.
private let keepState: ([String]) -> [String] = { $0 }
private let keepAction: (CombinedStep) -> CombinedStep = { $0 }
private let keepMapped: (CombinedStep) -> CombinedStep? = { $0 }

/// Polls `condition` until it holds or the deadline passes.
@MainActor
private func waitUntil(timeout: Double = 5, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline, !condition() { try? await Task.sleep(nanoseconds: 2_000_000) }
    return condition()
}

/// Appends the name of every `.record` action to the state.
private let recorder: Reducer<[String], CombinedStep> = { state, action, _ in
    if case .record(let name) = action {
        state.append(name)
    }
    return .none
}

/// Returns `effect` when the store receives `trigger`, and `.none` otherwise.
private func onTrigger(_ trigger: CombinedStep, _ effect: Effect<CombinedStep>) -> Reducer<[String], CombinedStep> {
    return { _, action, _ in action == trigger ? effect : .none }
}

/// Waits `delay` milliseconds, then yields `action`. Sets `cancelled` if the wait is cut short by cancellation.
private func delayed(_ action: CombinedStep, cancelled: CombinedFlag? = nil, delay: Int = 300) -> Effect<CombinedStep> {
    return Effect<CombinedStep> {
        do {
            try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
        } catch {
            cancelled?.set()
        }
        return action
    }
}

/// Waits until it is cancelled, sets `flag`, then yields `action` anyway.
private func untilCancelled(_ action: CombinedStep, _ flag: CombinedFlag) -> Effect<CombinedStep> {
    return Effect<CombinedStep> {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        flag.set()
        return action
    }
}

/// Sets `started` when it starts, then runs until it is cancelled, without producing an action.
private func neverEnding(_ started: CombinedFlag) -> Effect<CombinedStep> {
    return Effect<CombinedStep> {
        started.set()
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return nil
    }
}

/// Sets `flag` when run, and produces no action.
private func sideEffect(_ flag: CombinedFlag) -> Effect<CombinedStep> {
    return Effect<CombinedStep> { flag.set(); return nil }
}

@MainActor
private func makeStore(_ reducer: @escaping Reducer<[String], CombinedStep>) -> Store<[String], CombinedStep> {
    return Store(initialState: [], reducer: reducer, dependencies: Dependencies())
}

@Suite struct CombinedEffectsTests {
    @Test @MainActor func effectsWithoutIDFromAllReducersAreDelivered() async {
        let cancelled = CombinedFlag()
        let store = makeStore(ReducerUtilities.combine(
            recorder,
            onTrigger(.start, delayed(.record("first"), cancelled: cancelled)),
            onTrigger(.start, delayed(.record("second"), cancelled: cancelled))
        ))

        store.send(.start)

        #expect(await waitUntil { store.state.count == 2 })
        #expect(store.state.sorted() == ["first", "second"])
        #expect(!cancelled.isSet) // Neither effect was cancelled for taking the id-less slot
    }

    @Test @MainActor func cancellingOneIDStopsOnlyThatEffect() async {
        let cancelledA = CombinedFlag()
        let store = makeStore(ReducerUtilities.combine(
            recorder,
            onTrigger(.start, delayed(.record("a"), cancelled: cancelledA).cancellable(id: "A")),
            // Slower than "a", so "a" would have arrived first if it were not cancelled
            onTrigger(.start, delayed(.record("b"), delay: 600).cancellable(id: "B")),
            onTrigger(.stop, Effect<CombinedStep>.cancel(id: "A"))
        ))

        store.send(.start)
        store.send(.stop)

        #expect(await waitUntil { cancelledA.isSet })
        #expect(await waitUntil { store.state == ["b"] })
    }

    @Test @MainActor func cancellationRequestFromOneReducerStopsRunningEffectOfAnother() async {
        let cancelled = CombinedFlag()
        let store = makeStore(ReducerUtilities.combine(
            recorder,
            onTrigger(.start, delayed(.record("x"), cancelled: cancelled).cancellable(id: "X")),
            onTrigger(.start, Effect<CombinedStep>.cancel(id: "X")),
            // A sentinel that arrives after "x" would have, if "x" had not been cancelled
            onTrigger(.start, delayed(.record("sentinel"), delay: 900))
        ))

        store.send(.start)

        #expect(await waitUntil { cancelled.isSet })
        #expect(await waitUntil { store.state == ["sentinel"] })
    }

    @Test @MainActor func cancelInFlightOfCombinedEffectCancelsEarlierEffectWithSameID() async {
        let oldCancelled = CombinedFlag()
        let replacement = ReducerUtilities.combine(
            onTrigger(.next, .send(.record("new1"))),
            onTrigger(.next, .send(.record("new2")))
        )
        let replaceWithCancelInFlight: Reducer<[String], CombinedStep> = { state, action, dependencies in
            guard action == .next else { return .none }
            return replacement(&state, action, dependencies).cancellable(id: "S", cancelInFlight: true)
        }
        let store = makeStore(ReducerUtilities.combine(
            recorder,
            onTrigger(.start, delayed(.record("old"), cancelled: oldCancelled).cancellable(id: "S")),
            replaceWithCancelInFlight,
            // A sentinel that arrives after "old" would have, if "old" had not been cancelled
            onTrigger(.next, delayed(.record("sentinel"), delay: 900))
        ))

        store.send(.start)
        store.send(.next)

        #expect(await waitUntil { oldCancelled.isSet })
        #expect(await waitUntil { store.state.count == 3 })
        #expect(store.state.sorted() == ["new1", "new2", "sentinel"])
    }

    @Test @MainActor func scopedStoreRunsCombinedEffectAndCancelsOneByID() async {
        let cancelledA = CombinedFlag()
        let parent = makeStore(ReducerUtilities.combine(
            recorder,
            onTrigger(.start, delayed(.record("a"), cancelled: cancelledA).cancellable(id: "A")),
            onTrigger(.start, delayed(.record("b"), delay: 600).cancellable(id: "B")),
            onTrigger(.stop, Effect<CombinedStep>.cancel(id: "A"))
        ))
        let local = parent.scope(state: keepState, action: keepAction, toLocalAction: keepMapped)

        local.send(.start)
        local.send(.stop)

        #expect(await waitUntil { cancelledA.isSet })
        #expect(await waitUntil { local.state == ["b"] })
    }

    @Test @MainActor func scopedStoreWithoutExtractorRunsEveryEffect() async {
        let ranFirst = CombinedFlag()
        let ranSecond = CombinedFlag()
        let parent = makeStore(ReducerUtilities.combine(
            recorder,
            onTrigger(.start, sideEffect(ranFirst)),
            onTrigger(.start, sideEffect(ranSecond))
        ))
        let local = parent.scope(state: keepState, action: keepAction)

        local.send(.start)

        #expect(await waitUntil { ranFirst.isSet && ranSecond.isSet })
    }

    @Test @MainActor func localActionMappingRunsOnMainActorForEveryPartAction() async {
        let calls = MainThreadCallLog()
        let parent = makeStore(ReducerUtilities.combine(
            recorder,
            onTrigger(.start, .sequence((1...20).map { CombinedStep.record("a\($0)") })),
            onTrigger(.start, .sequence((1...20).map { CombinedStep.record("b\($0)") }))
        ))
        let local = parent.scope(state: keepState, action: keepAction, toLocalAction: { action in
            calls.record()
            return action
        })

        local.send(.start)

        // Both parts emit 20 actions each, and every one is mapped on the main thread
        #expect(await waitUntil { calls.snapshot.count == 40 })
        #expect(calls.snapshot.allSatisfy { $0 })
    }

    @Test @MainActor func cancellableCombinedEffectStopsEveryPartOnCancel() async {
        let cancelledOne = CombinedFlag()
        let cancelledTwo = CombinedFlag()
        let group = ReducerUtilities.combine(
            onTrigger(.start, delayed(.record("x"), cancelled: cancelledOne)),
            onTrigger(.start, delayed(.record("y"), cancelled: cancelledTwo))
        )
        let grouped: Reducer<[String], CombinedStep> = { state, action, dependencies in
            guard action == .start else { return .none }
            return group(&state, action, dependencies).cancellable(id: "G")
        }
        let store = makeStore(ReducerUtilities.combine(
            recorder,
            grouped,
            onTrigger(.stop, Effect<CombinedStep>.cancel(id: "G")),
            // A sentinel that arrives after both parts would have, if neither had been cancelled
            onTrigger(.start, delayed(.record("sentinel"), delay: 900))
        ))

        store.send(.start)
        store.send(.stop)

        #expect(await waitUntil { cancelledOne.isSet && cancelledTwo.isSet })
        #expect(await waitUntil { store.state == ["sentinel"] })
    }

    @Test @MainActor func combiningOnlyNoneEffectsIsNoneAndLeavesRunningEffectAlone() async {
        let noneOnly = ReducerUtilities.combine(
            onTrigger(.next, .none),
            onTrigger(.next, .none)
        )
        var scratch: [String] = []
        #expect(noneOnly(&scratch, .next, Dependencies()).isNone)

        // The running effect has no id, so it holds the id-less slot that a non-.none result would take
        let cancelled = CombinedFlag()
        let store = makeStore(ReducerUtilities.combine(
            recorder,
            onTrigger(.start, delayed(.record("running"), cancelled: cancelled)),
            noneOnly
        ))

        store.send(.start)
        store.send(.next)

        #expect(await waitUntil { store.state == ["running"] })
        // `delayed` yields its action even when cancelled, so only the flag shows a cancellation
        #expect(!cancelled.isSet)
    }

    @Test @MainActor func nextEffectWithoutIDCancelsEveryIDLessPartOfEarlierCombinedEffect() async {
        let oneCancelled = CombinedFlag()
        let twoCancelled = CombinedFlag()
        let earlier = ReducerUtilities.combine(
            onTrigger(.start, untilCancelled(.record("one"), oneCancelled)),
            onTrigger(.start, untilCancelled(.record("two"), twoCancelled))
        )
        let store = makeStore(ReducerUtilities.combine(
            recorder,
            earlier,
            onTrigger(.next, .send(.record("next")))
        ))

        store.send(.start)
        store.send(.next)

        #expect(await waitUntil { oneCancelled.isSet && twoCancelled.isSet })
        // Cancelling only asks the earlier parts to stop, so their actions still arrive
        #expect(await waitUntil { store.state.count == 3 })
        #expect(store.state.sorted() == ["next", "one", "two"])
    }

    @Test @MainActor func sequenceInsideCombinedEffectDeliversAllActionsInOrder() async {
        let store = makeStore(ReducerUtilities.combine(
            recorder,
            onTrigger(.start, .sequence([.record("s1"), .record("s2"), .record("s3")])),
            onTrigger(.start, delayed(.record("other")))
        ))

        store.send(.start)

        #expect(await waitUntil { store.state.count == 4 })
        #expect(store.state.filter { $0.hasPrefix("s") } == ["s1", "s2", "s3"])
    }

    @Test @MainActor func neverEndingPartDoesNotHoldUpAnotherPart() async {
        let started = CombinedFlag()
        let store = makeStore(ReducerUtilities.combine(
            recorder,
            onTrigger(.start, neverEnding(started).cancellable(id: "N")),
            onTrigger(.start, .send(.record("quick"))),
            onTrigger(.stop, Effect<CombinedStep>.cancel(id: "N"))
        ))

        store.send(.start)

        #expect(await waitUntil { started.isSet })
        #expect(await waitUntil { store.state == ["quick"] })
        store.send(.stop) // Stops the never-ending part so that it does not outlive the test
    }

    @Test @MainActor func runningEffectKeepsStoreAliveUntilItsActionIsSent() async {
        let reduced = CombinedFlag()
        let base = ReducerUtilities.combine(
            recorder,
            onTrigger(.start, delayed(.record("late")))
        )
        let reducer: Reducer<[String], CombinedStep> = { state, action, dependencies in
            if action == .record("late") { reduced.set() }
            return base(&state, action, dependencies)
        }
        var store: Store<[String], CombinedStep>? = makeStore(reducer)
        let weakStore = WeakBox(store)

        store?.send(.start)
        // The caller drops its last reference while the effect is still running
        store = nil

        #expect(await waitUntil { reduced.isSet })
        #expect(await waitUntil { weakStore.value == nil })
    }

    @Test @MainActor func nestedCombineDeliversEveryAction() async {
        let inner = ReducerUtilities.combine(
            onTrigger(.start, .send(.record("n1"))),
            onTrigger(.start, .send(.record("n2")))
        )
        let store = makeStore(ReducerUtilities.combine(
            recorder,
            inner,
            onTrigger(.start, delayed(.record("n3")))
        ))

        store.send(.start)

        #expect(await waitUntil { store.state.count == 3 })
        #expect(store.state.sorted() == ["n1", "n2", "n3"])
    }

    @Test @MainActor func combinedEffectWithOnlyIDsLeavesTheIDLessSlotAlone() async {
        let freeCancelled = CombinedFlag()
        let withIDs = ReducerUtilities.combine(
            onTrigger(.next, delayed(.record("a")).cancellable(id: "A")),
            onTrigger(.next, delayed(.record("b")).cancellable(id: "B"))
        )
        let store = makeStore(ReducerUtilities.combine(
            recorder,
            onTrigger(.start, delayed(.record("free"), cancelled: freeCancelled)),
            withIDs
        ))

        store.send(.start)
        store.send(.next)

        #expect(await waitUntil { store.state.count == 3 })
        #expect(store.state.sorted() == ["a", "b", "free"])
        // The id-less effect that was running holds the slot, and no id-only effect takes it
        #expect(!freeCancelled.isSet)
    }

    @Test @MainActor func runReturnsFirstActionOfFirstPartThatProducesOne() async {
        var scratch: [String] = []
        let effect = ReducerUtilities.combine(
            onTrigger(.start, .none),
            onTrigger(.start, .send(.record("first"))),
            onTrigger(.start, .send(.record("second")))
        )(&scratch, .start, Dependencies())

        #expect(await effect.run() == CombinedStep.record("first"))
    }
}
