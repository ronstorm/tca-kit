//  StateChangesPublisher.swift
//  tca-kit
//
//  © 2024 Coding With Amit. All rights reserved.

import Foundation
import Combine

/// What a store reports to its state-change subscriptions: each state once it is stored, then its release
enum StoreStateEvent<State> {
    case state(State)
    case released
}

/// A Combine publisher that sends a store's state at subscription, then every later state change
///
/// It holds the store's state feed, not the store, so it does not keep the store alive. See
/// `Store.stateChangesPublisher` for the rules that subscriptions follow.
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
struct StateChangesPublisher<State>: Publisher {
    typealias Output = State
    typealias Failure = Never

    private let feed: CurrentValueSubject<StoreStateEvent<State>, Never>

    init(feed: CurrentValueSubject<StoreStateEvent<State>, Never>) {
        self.feed = feed
    }

    func receive<S>(subscriber: S) where S: Subscriber, Failure == S.Failure, Output == S.Input {
        let subscription = StateChangesSubscription(subscriber: subscriber)
        subscriber.receive(subscription: subscription)
        subscription.attach(feed: feed)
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
/// The feed replays the store's state when this subscription attaches, and then reports each change once
/// the store holds it. Changes are queued here and sent later on the main actor, so a subscriber may
/// send actions from its callbacks. Changes that arrive without demand stay queued. All mutable state is
/// guarded by `lock`, and the subscriber is called without it.
///
/// The feed subscription keeps this subscription alive until it is cancelled or completes, so a subscriber
/// need not retain the subscription it receives. The feed subscription is released by `cancel()` and once
/// the subscriber has received `.finished`. Both break the reference cycle through the feed closure.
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
    private var feedCancellable: AnyCancellable?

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
        let subscription = feedCancellable
        feedCancellable = nil
        lock.unlock()

        cancelSubscription(subscription)
    }

    /// Subscribes to the store's feed. Called once, right after the subscriber has received the
    /// subscription. Subscribing on the main thread happens at once; from another thread it happens on
    /// the main actor, where the store's state is written.
    func attach(feed: CurrentValueSubject<StoreStateEvent<State>, Never>) {
        if Thread.isMainThread {
            attachOnMainActor(feed: feed)
        } else {
            let source = MainActorBox(feed)
            // Captures self strongly, so the subscription is not released before it attaches.
            Task { @MainActor in
                self.attachOnMainActor(feed: source.value)
            }
        }
    }

    private func attachOnMainActor(feed: CurrentValueSubject<StoreStateEvent<State>, Never>) {
        lock.lock()
        let cancelled = isCancelled
        lock.unlock()
        guard !cancelled else { return }

        // The feed replays its current event at once: the state, or the release of a store that is gone.
        // The closure keeps this subscription alive until feedCancellable is cleared in cancel() or drain().
        let subscription = feed.sink { event in
            switch event {
            case .state(let state): self.stateChanged(state)
            case .released: self.storeWasReleased()
            }
        }

        lock.lock()
        guard !isCancelled else {
            lock.unlock()
            cancelSubscription(subscription)
            return
        }
        feedCancellable = subscription
        lock.unlock()
    }

    /// Queues a state change, reported by the feed once the store holds it.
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
        Task { @MainActor in
            self.drain()
        }
    }

    /// Sends queued changes while there is demand. Once the store is gone and nothing is queued, it
    /// sends `.finished`. Runs on the main actor, and returns when there is no demand or nothing is left
    /// to send.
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
                let subscription = feedCancellable
                feedCancellable = nil
                isDrainScheduled = false
                lock.unlock()

                cancelSubscription(subscription)
                current.receive(completion: .finished)
                return
            } else {
                isDrainScheduled = false
                lock.unlock()
                return
            }
        }
    }

    /// Cancels the feed subscription on the main actor, as the other store state is.
    private func cancelSubscription(_ subscription: AnyCancellable?) {
        let box = MainActorBox(subscription)
        if Thread.isMainThread {
            box.value?.cancel()
        } else {
            Task { @MainActor in
                box.value?.cancel()
            }
        }
    }
}
