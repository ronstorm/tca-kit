//  StateChangesPublisher.swift
//  tca-kit
//
//  © 2024 Coding With Amit. All rights reserved.

import Foundation
import Combine

/// A Combine publisher that sends a store's state at subscription, then every later state change
///
/// It holds the store's `$state` publisher and release signal, not the store, so it does not keep the
/// store alive. See `Store.stateChangesPublisher` for the rules that subscriptions follow.
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
struct StateChangesPublisher<State>: Publisher {
    typealias Output = State
    typealias Failure = Never

    private let statePublisher: Published<State>.Publisher
    private let releaseSignal: CurrentValueSubject<Bool, Never>

    init(statePublisher: Published<State>.Publisher, releaseSignal: CurrentValueSubject<Bool, Never>) {
        self.statePublisher = statePublisher
        self.releaseSignal = releaseSignal
    }

    func receive<S>(subscriber: S) where S: Subscriber, Failure == S.Failure, Output == S.Input {
        let subscription = StateChangesSubscription(subscriber: subscriber)
        subscriber.receive(subscription: subscription)
        subscription.attach(statePublisher: statePublisher, releaseSignal: releaseSignal)
    }
}

/// Carries a value that is not Sendable to the main actor. The value is only used there.
private final class MainActorBox<Value>: @unchecked Sendable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}

/// A Combine subscription that sends the state changes of a store, in order, within its demand
///
/// Each change is queued when `@Published` reports it in `willSet`, and sent later on the main actor,
/// once the store's state holds it. Changes that arrive without demand stay queued. All mutable state is
/// guarded by `lock`, and the subscriber is called without it, so the subscriber may request, cancel or
/// send actions from its callbacks.
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
private final class StateChangesSubscription<State, S: Subscriber>: Subscription, @unchecked Sendable
where S.Input == State, S.Failure == Never {
    private let lock = NSLock()
    /// The subscriber. Released once the subscription is cancelled or has finished.
    private var subscriber: S?
    /// Changes that have not been sent yet, oldest first.
    private var buffer: [State] = []
    private var demand: Subscribers.Demand = .none
    /// Set once the store has been deallocated.
    private var storeReleased = false
    private var isCancelled = false
    /// True while a drain is scheduled or running, so that only one runs at a time.
    private var isDrainScheduled = false
    private var stateCancellable: AnyCancellable?
    private var releaseCancellable: AnyCancellable?

    init(subscriber: S) {
        self.subscriber = subscriber
    }

    func request(_ newDemand: Subscribers.Demand) {
        guard newDemand > 0 else { return }

        lock.lock()
        guard !isCancelled else {
            lock.unlock()
            return
        }
        demand += newDemand
        let shouldSchedule = claimDrainLocked()
        lock.unlock()

        if shouldSchedule { scheduleDrain() }
    }

    func cancel() {
        lock.lock()
        guard !isCancelled else {
            lock.unlock()
            return
        }
        isCancelled = true
        subscriber = nil
        buffer = []
        let stateSubscription = stateCancellable
        let releaseSubscription = releaseCancellable
        stateCancellable = nil
        releaseCancellable = nil
        lock.unlock()

        cancelSubscriptions(stateSubscription, releaseSubscription)
    }

    /// Subscribes to the store's state and release signal. Called once, right after the subscriber
    /// has received the subscription. Subscribing on the main thread happens at once; from another
    /// thread it happens on the main actor, which owns the store's state.
    func attach(statePublisher: Published<State>.Publisher, releaseSignal: CurrentValueSubject<Bool, Never>) {
        if Thread.isMainThread {
            attachOnMainActor(statePublisher: statePublisher, releaseSignal: releaseSignal)
        } else {
            let source = MainActorBox((statePublisher, releaseSignal))
            Task { @MainActor [weak self] in
                self?.attachOnMainActor(statePublisher: source.value.0, releaseSignal: source.value.1)
            }
        }
    }

    private func attachOnMainActor(
        statePublisher: Published<State>.Publisher,
        releaseSignal: CurrentValueSubject<Bool, Never>
    ) {
        lock.lock()
        let cancelled = isCancelled
        lock.unlock()
        guard !cancelled else { return }

        // The release signal replays its current value, so a store that is already gone is noticed here
        // and no state is sent for it.
        let releaseSubscription = releaseSignal.sink { [weak self] released in
            if released { self?.storeWasReleased() }
        }

        lock.lock()
        let released = storeReleased
        lock.unlock()

        let stateSubscription: AnyCancellable? = released ? nil : statePublisher.sink { [weak self] state in
            self?.stateChanged(state)
        }

        lock.lock()
        guard !isCancelled else {
            lock.unlock()
            cancelSubscriptions(stateSubscription, releaseSubscription)
            return
        }
        stateCancellable = stateSubscription
        releaseCancellable = releaseSubscription
        lock.unlock()
    }

    /// Queues a state change reported by `@Published` (in its `willSet`).
    private func stateChanged(_ state: State) {
        lock.lock()
        guard !isCancelled else {
            lock.unlock()
            return
        }
        buffer.append(state)
        let shouldSchedule = claimDrainLocked()
        lock.unlock()

        if shouldSchedule { scheduleDrain() }
    }

    /// Records that the store was deallocated. Called on whichever thread released the store.
    private func storeWasReleased() {
        lock.lock()
        guard !isCancelled else {
            lock.unlock()
            return
        }
        storeReleased = true
        let shouldSchedule = claimDrainLocked()
        lock.unlock()

        if shouldSchedule { scheduleDrain() }
    }

    /// Marks a drain as scheduled. Returns false if one is already scheduled or running, which
    /// will then send the new entry too. Call with `lock` held.
    private func claimDrainLocked() -> Bool {
        if isDrainScheduled { return false }
        isDrainScheduled = true
        return true
    }

    private func scheduleDrain() {
        Task { @MainActor [weak self] in
            self?.drain()
        }
    }

    /// Sends queued changes while there is demand, then `.finished` once the store is gone and nothing
    /// is queued. Runs on the main actor, and returns when there is no demand or nothing is left to send.
    private func drain() {
        while true {
            lock.lock()
            guard !isCancelled, let current = subscriber else {
                isDrainScheduled = false
                lock.unlock()
                return
            }

            if !buffer.isEmpty, demand > 0 {
                let value = buffer.removeFirst()
                if demand != .unlimited { demand -= 1 }
                lock.unlock()

                let more = current.receive(value)

                lock.lock()
                demand += more
                lock.unlock()
            } else if buffer.isEmpty, storeReleased {
                subscriber = nil
                let stateSubscription = stateCancellable
                let releaseSubscription = releaseCancellable
                stateCancellable = nil
                releaseCancellable = nil
                isDrainScheduled = false
                lock.unlock()

                cancelSubscriptions(stateSubscription, releaseSubscription)
                current.receive(completion: .finished)
                return
            } else {
                isDrainScheduled = false
                lock.unlock()
                return
            }
        }
    }

    /// Cancels the store subscriptions on the main actor, where `@Published` is written.
    private func cancelSubscriptions(_ first: AnyCancellable?, _ second: AnyCancellable?) {
        let box = MainActorBox((first, second))
        if Thread.isMainThread {
            box.value.0?.cancel()
            box.value.1?.cancel()
        } else {
            Task { @MainActor in
                box.value.0?.cancel()
                box.value.1?.cancel()
            }
        }
    }
}
