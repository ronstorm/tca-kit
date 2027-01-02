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

/// The store's event feed. It keeps the current event, and sends each later event to the listeners attached.
///
/// A lock guards it, so a listener may attach from any thread. Attaching replays the current event to the
/// new listener and registers it in the same step, so the listener sees the state at the time it attached,
/// then each later event in order, and never a mix of the two. Events are sent under the lock, so listeners
/// receive them in the order they were sent. A listener must therefore not call back into the feed: the
/// subscriptions only queue the event and schedule work on the main actor.
final class StateFeed<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var current: StoreStateEvent<State>
    private var listeners: [UUID: (StoreStateEvent<State>) -> Void] = [:]

    init(_ initial: StoreStateEvent<State>) {
        self.current = initial
    }

    /// Makes `event` the current event and delivers it to every listener.
    func send(_ event: StoreStateEvent<State>) {
        lock.lock()
        // Kept until the lock is released. Releasing the old state can release a subscription to this
        // feed that the state owned, and cancelling that subscription locks `lock` again.
        let previous = current
        current = event
        for listener in listeners.values {
            listener(event)
        }
        lock.unlock()
        withExtendedLifetime(previous) {}
    }

    /// Delivers the current event to `listener` now, then each later event, until the returned cancellable
    /// is cancelled. Callable from any thread.
    func subscribe(_ listener: @escaping (StoreStateEvent<State>) -> Void) -> AnyCancellable {
        let id = UUID()
        lock.lock()
        listeners[id] = listener
        listener(current)
        lock.unlock()
        return AnyCancellable { [weak self] in
            self?.remove(id)
        }
    }

    private func remove(_ id: UUID) {
        lock.lock()
        listeners[id] = nil
        lock.unlock()
    }
}

/// A Combine publisher that sends a store's state at subscription, then every later state change
///
/// It holds the store's state feed, not the store, so it does not keep the store alive. See
/// `Store.stateChangesPublisher` for the rules that subscriptions follow.
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
struct StateChangesPublisher<State>: Publisher {
    typealias Output = State
    typealias Failure = Never

    private let feed: StateFeed<State>

    init(feed: StateFeed<State>) {
        self.feed = feed
    }

    func receive<S>(subscriber: S) where S: Subscriber, Failure == S.Failure, Output == S.Input {
        let subscription = StateChangesSubscription(subscriber: subscriber)
        subscriber.receive(subscription: subscription)
        subscription.attach(feed: feed)
    }
}

/// A Combine subscription that sends the state changes of a store, in order, within its demand
///
/// Attaching to the feed replays the store's state at that moment, and then reports each change once the
/// store holds it. Changes are queued here and sent later on the main actor, so a subscriber may send
/// actions from its callbacks. Changes that arrive without demand stay queued. All mutable state is guarded
/// by `lock`, and the subscriber is called without it.
///
/// The feed subscription keeps this subscription alive until it is cancelled or completes, so a subscriber
/// need not retain the subscription it receives. The feed subscription is released by `cancel()` and once
/// the subscriber has received `.finished`.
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
        // Taken out under the lock and released after it. Releasing the subscriber can release the store,
        // whose deinit sends `.released` to the feed, which locks `lock` again.
        let droppedSubscriber = subscriber
        let droppedBuffer = buffer
        subscriber = nil
        buffer = []
        let subscription = feedCancellable
        feedCancellable = nil
        lock.unlock()

        subscription?.cancel()
        withExtendedLifetime((droppedSubscriber, droppedBuffer)) {}
    }

    /// Attaches to the feed. Called once, right after the subscriber has received the subscription.
    /// It is synchronous on any thread, so the first value is the state at the time of subscription.
    func attach(feed: StateFeed<State>) {
        // The listener keeps this subscription alive until feedCancellable is cleared in cancel() or drain().
        let subscription = feed.subscribe { event in
            switch event {
            case .state(let state): self.stateChanged(state)
            case .released: self.storeWasReleased()
            }
        }

        lock.lock()
        guard !isCancelled else {
            lock.unlock()
            subscription.cancel()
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

    /// Sends queued changes while there is demand. Once the store is gone, it sends `.finished` as soon as
    /// there is no demand left or nothing is queued, and drops whatever is still queued. Runs on the main
    /// actor, and returns when there is no demand or nothing is left to send.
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
            } else if storeReleased {
                // Taken out under the lock and released after it, as in cancel().
                let droppedBuffer = buffer
                subscriber = nil
                buffer = []
                let subscription = feedCancellable
                feedCancellable = nil
                isDrainScheduled = false
                lock.unlock()

                subscription?.cancel()
                current.receive(completion: .finished)
                withExtendedLifetime(droppedBuffer) {}
                return
            } else {
                isDrainScheduled = false
                lock.unlock()
                return
            }
        }
    }
}
