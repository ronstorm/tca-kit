//  StateChangesPublisherTests.swift
//  tca-kit
//
//  © 2024 Coding With Amit. All rights reserved.

import Foundation
import Combine
import Testing
@testable import TCAKit

/// Records what a subscription sends. Its methods may run on any thread, so its state is locked.
/// With `retainsSubscription` false it drops the subscription it receives, as Apple's sample subscribers do.
private final class RecordingSubscriber<Value>: Subscriber, @unchecked Sendable {
    typealias Input = Value
    typealias Failure = Never

    private let lock = NSLock()
    private var subscription: Subscription?
    private var receivedValues: [Value] = []
    private var completionCount = 0
    private let initialDemand: Subscribers.Demand
    private let returnedDemand: Subscribers.Demand
    private let retainsSubscription: Bool
    private let onValue: ((Value) -> Void)?

    init(
        initialDemand: Subscribers.Demand = .unlimited, returnedDemand: Subscribers.Demand = .none,
        retainsSubscription: Bool = true, onValue: ((Value) -> Void)? = nil
    ) {
        self.initialDemand = initialDemand
        self.returnedDemand = returnedDemand
        self.retainsSubscription = retainsSubscription
        self.onValue = onValue
    }

    var values: [Value] { locked { receivedValues } }

    var completions: Int { locked { completionCount } }

    func receive(subscription: Subscription) {
        locked { if retainsSubscription { self.subscription = subscription } }
        subscription.request(initialDemand)
    }

    func receive(_ input: Value) -> Subscribers.Demand {
        locked { receivedValues.append(input) }
        onValue?(input)
        return returnedDemand
    }

    func receive(completion: Subscribers.Completion<Never>) {
        locked { completionCount += 1 }
    }

    func request(_ demand: Subscribers.Demand) {
        locked { subscription }?.request(demand)
    }

    func cancel() {
        locked { subscription }?.cancel()
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// The only strong holder of `store`. It hands its subscription to `onSubscription` once, then drops the
/// callback, so it keeps no reference to the subscription that keeps it alive.
private final class StoreHoldingSubscriber: Subscriber {
    typealias Input = Int
    typealias Failure = Never

    private let store: Store<Int, ChangeCounterAction>
    private var onSubscription: ((Subscription) -> Void)?
    init(store: Store<Int, ChangeCounterAction>, onSubscription: @escaping (Subscription) -> Void) {
        self.store = store
        self.onSubscription = onSubscription
    }

    func receive(subscription: Subscription) {
        onSubscription?(subscription)
        onSubscription = nil
        subscription.request(.unlimited)
    }

    func receive(_ input: Int) -> Subscribers.Demand { .none }

    func receive(completion: Subscribers.Completion<Never>) {}
}

/// Actions of the counter store used by these tests
private enum ChangeCounterAction {
    case increment
}

/// Waits until `condition` holds, checking every few milliseconds, and gives up after `timeout` seconds.
/// Returns whether the condition held.
@MainActor
private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() >= deadline { return false }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return true
}

/// Sends an action synchronously from a callback that runs on the main actor.
private func sendFromCallback(_ store: Store<Int, ChangeCounterAction>, _ action: ChangeCounterAction) {
    if #available(macOS 14.0, iOS 17.0, tvOS 17.0, watchOS 10.0, *) {
        MainActor.assumeIsolated { store.send(action) }
    } else {
        Task { @MainActor in store.send(action) }
    }
}

/// Runs `work` on a background thread, and returns true if it returns by the deadline.
/// The main actor is blocked meanwhile, so `work` must not need it.
private func runOffMain(_ work: @escaping () -> Void) -> Bool {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        work()
        done.signal()
    }
    return done.wait(timeout: .now() + 5) == .success
}

@MainActor
private func makeChangeCounterStore() -> Store<Int, ChangeCounterAction> {
    Store<Int, ChangeCounterAction>(
        initialState: 0,
        reducer: { count, _, _ in
            count += 1
            return .none
        },
        dependencies: Dependencies()
    )
}

@Suite struct StateChangesPublisherTests {
    @Test @MainActor
    func subscriptionThatSubscriberDoesNotRetainKeepsSendingUntilStoreIsGone() async {
        var store: Store<Int, ChangeCounterAction>? = makeChangeCounterStore()
        weak var weakStore = store
        let subscriber = RecordingSubscriber<Int>(retainsSubscription: false)
        store!.stateChangesPublisher.subscribe(subscriber)

        // Nothing but the feed holds the subscription, so the initial value must still arrive.
        #expect(await waitUntil { subscriber.values == [0] })
        store!.send(.increment)
        store!.send(.increment)
        #expect(await waitUntil { subscriber.values == [0, 1, 2] })

        store = nil
        #expect(weakStore == nil)
        #expect(await waitUntil { subscriber.completions == 1 })
        #expect(subscriber.values == [0, 1, 2])
    }

    @Test @MainActor
    func subscriptionSendsStateBeforeAndAfterEachActionInOrder() async {
        let store = makeChangeCounterStore()
        let subscriber = RecordingSubscriber<Int>()
        store.stateChangesPublisher.subscribe(subscriber)

        store.send(.increment)
        store.send(.increment)
        store.send(.increment)

        #expect(await waitUntil { subscriber.values.count == 4 })
        #expect(subscriber.values == [0, 1, 2, 3])
    }

    @Test @MainActor
    func limitedSubscriberGetsBufferedValuesOnlyWhenRequested() async {
        let store = makeChangeCounterStore()
        let publisher = store.stateChangesPublisher
        let limited = RecordingSubscriber<Int>(initialDemand: .max(1))
        publisher.subscribe(limited)
        let everything = RecordingSubscriber<Int>()
        publisher.subscribe(everything)

        #expect(await waitUntil { limited.values.count == 1 && everything.values.count == 1 })

        store.send(.increment)
        store.send(.increment)
        store.send(.increment)
        #expect(await waitUntil { everything.values.count == 4 })
        #expect(limited.values == [0])

        limited.request(.max(3))
        #expect(await waitUntil { limited.values.count == 4 })
        #expect(limited.values == [0, 1, 2, 3])
    }

    @Test @MainActor
    func demandReturnedFromReceiveIsHonoured() async {
        let store = makeChangeCounterStore()
        // Each value returns demand for one more, so the subscriber never requests again.
        let subscriber = RecordingSubscriber<Int>(initialDemand: .max(1), returnedDemand: .max(1))
        store.stateChangesPublisher.subscribe(subscriber)
        #expect(await waitUntil { subscriber.values.count == 1 })

        store.send(.increment)
        store.send(.increment)
        store.send(.increment)

        #expect(await waitUntil { subscriber.values.count == 4 })
        #expect(subscriber.values == [0, 1, 2, 3])
    }

    @Test @MainActor
    func subscribingInsideAStateChangeStillSendsTheChange() async {
        let store = makeChangeCounterStore()
        var got: [Int] = []
        var late: AnyCancellable?
        // This sink runs inside the willSet of the change to 1, when store.state still holds 0.
        let outer = store.$state.sink { value in
            guard value == 1, late == nil else { return }
            late = store.stateChangesPublisher.sink { got.append($0) }
        }
        store.send(.increment)
        #expect(await waitUntil { got.last == 1 })

        store.send(.increment)
        #expect(await waitUntil { got.last == 2 })
        #expect(got.suffix(2) == [1, 2])
        withExtendedLifetime((outer, late)) {}
    }

    @Test @MainActor
    func releasingStoreWithDemandLeftSendsBufferedValuesThenFinishes() async {
        var store: Store<Int, ChangeCounterAction>? = makeChangeCounterStore()
        weak var weakStore = store
        let publisher = store!.stateChangesPublisher
        let subscriber = RecordingSubscriber<Int>(initialDemand: .max(2))
        publisher.subscribe(subscriber)

        // The change and the release happen in one turn, so the change is still buffered when the store goes.
        store!.send(.increment)
        store = nil

        #expect(weakStore == nil)
        #expect(await waitUntil { subscriber.completions == 1 })
        #expect(subscriber.values == [0, 1])
        withExtendedLifetime(publisher) {}
    }

    @Test @MainActor
    func releasingStoreWithoutDemandFinishesAndDropsBufferedValues() async {
        var store: Store<Int, ChangeCounterAction>? = makeChangeCounterStore()
        weak var weakStore = store
        let publisher = store!.stateChangesPublisher
        let subscriber = RecordingSubscriber<Int>(initialDemand: .max(1))
        publisher.subscribe(subscriber)
        #expect(await waitUntil { subscriber.values.count == 1 })

        store!.send(.increment)
        store!.send(.increment)
        store = nil

        // No demand is left, so the subscriber gets .finished now, without the two buffered changes.
        #expect(weakStore == nil)
        #expect(await waitUntil { subscriber.completions == 1 })
        #expect(subscriber.values == [0])

        subscriber.request(.max(2))
        await Task { @MainActor in }.value
        #expect(subscriber.values == [0])
        #expect(subscriber.completions == 1)
        withExtendedLifetime(publisher) {}
    }

    @Test @MainActor
    func cancelReleasingTheLastStoreReferenceDoesNotDeadlock() async {
        var store: Store<Int, ChangeCounterAction>? = makeChangeCounterStore()
        weak var weakStore = store
        let publisher = store!.stateChangesPublisher
        // Only the subscriber holds the store, and only the subscription holds the subscriber.
        var subscription: Subscription?
        publisher.subscribe(StoreHoldingSubscriber(store: store!) { subscription = $0 })
        store = nil
        #expect(weakStore != nil)

        // Cancelling releases the store inside cancel(). It runs off the main thread, so a deadlock
        // fails the test at the deadline instead of hanging it.
        #expect(runOffMain { subscription?.cancel() })
        #expect(weakStore == nil)
    }

    @Test @MainActor
    func subscribingAfterStoreIsGoneFinishesWithoutValue() async {
        var store: Store<Int, ChangeCounterAction>? = makeChangeCounterStore()
        let publisher = store!.stateChangesPublisher
        store = nil

        let subscriber = RecordingSubscriber<Int>()
        publisher.subscribe(subscriber)

        #expect(await waitUntil { subscriber.completions == 1 })
        #expect(subscriber.values.isEmpty)
    }

    @Test @MainActor
    func nothingIsSentAfterCancel() async {
        let store = makeChangeCounterStore()
        let publisher = store.stateChangesPublisher
        var cancelled: RecordingSubscriber<Int>? = RecordingSubscriber<Int>()
        weak var weakCancelled = cancelled
        publisher.subscribe(cancelled!)
        let everything = RecordingSubscriber<Int>()
        publisher.subscribe(everything)
        #expect(await waitUntil { cancelled?.values.count == 1 && everything.values.count == 1 })

        cancelled?.cancel()
        store.send(.increment)
        store.send(.increment)

        #expect(await waitUntil { everything.values.count == 3 })
        #expect(cancelled?.values == [0])

        cancelled = nil
        #expect(await waitUntil { weakCancelled == nil })
    }

    @Test @MainActor
    func subscriberThatSendsActionsFromReceiveLosesNoChange() async {
        let store = makeChangeCounterStore()
        let subscriber = RecordingSubscriber<Int>(onValue: { value in
            if value < 3 { sendFromCallback(store, .increment) }
        })
        store.stateChangesPublisher.subscribe(subscriber)

        #expect(await waitUntil { subscriber.values.count == 4 })
        #expect(subscriber.values == [0, 1, 2, 3])
    }

    @Test @MainActor
    func subscriptionMadeOffMainSendsStateAtSubscribeThenEveryLaterChange() async {
        let store = makeChangeCounterStore()
        let subscriber = RecordingSubscriber<Int>()
        let publisher = store.stateChangesPublisher
        // The subscribe returns before this turn sends anything, so the state at subscription is 0.
        #expect(runOffMain { publisher.subscribe(subscriber) })

        store.send(.increment)
        store.send(.increment)
        store.send(.increment)

        #expect(await waitUntil { subscriber.values.count == 4 })
        #expect(subscriber.values == [0, 1, 2, 3])
    }

    @Test @MainActor
    func scopedStoreSeesChangeMadeThroughParent() async {
        let parent = makeChangeCounterStore()
        let child = parent.scope(state: { $0 }, action: { $0 })
        // Scope observation copies the parent state into the child in a task queued at creation. Let
        // that task run first, so its copy of the unchanged state is not sent to the subscriber.
        await Task { @MainActor in }.value
        let subscriber = RecordingSubscriber<Int>()
        child.stateChangesPublisher.subscribe(subscriber)
        #expect(await waitUntil { subscriber.values.count == 1 })

        parent.send(.increment)

        #expect(await waitUntil { subscriber.values.count == 2 })
        #expect(subscriber.values == [0, 1])
    }

    @Test @MainActor
    func statePublisherSendsCurrentStateOnceThenFinishes() async {
        let store = makeChangeCounterStore()
        let subscriber = RecordingSubscriber<Int>()
        store.statePublisher.subscribe(subscriber)
        #expect(await waitUntil { subscriber.completions == 1 })
        #expect(subscriber.values == [0])

        store.send(.increment)
        #expect(subscriber.values == [0])
        #expect(subscriber.completions == 1)
    }

    @Test func eraseToEffectReturnsValueSentDuringSubscriptionWhenTaskIsCancelled() async {
        let effect = Just(7).eraseToEffect()
        let task = Task { await effect.run() }
        task.cancel()
        #expect(await task.value == 7)
    }

    @Test func fromPublisherReturnsValueSentDuringSubscriptionWhenTaskIsCancelled() async {
        let effect = Effect<Int>.fromPublisher(Just(7))
        let task = Task { await effect.run() }
        task.cancel()
        #expect(await task.value == 7)
    }
}
