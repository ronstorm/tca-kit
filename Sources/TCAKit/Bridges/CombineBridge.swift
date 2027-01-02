//  CombineBridge.swift
//  tca-kit
//
//  Created by Amit Sen on 2024-12-19.
//  © 2024 Coding With Amit. All rights reserved.

import Foundation
import Combine

// MARK: - Publisher to Effect Conversion

/// Extension to convert Combine publishers to TCAKit effects
///
/// This module provides seamless integration between Combine publishers and TCAKit effects,
/// allowing you to use existing Combine-based code with TCAKit stores.
///
/// ## Usage
///
/// ```swift
/// // Convert a Combine publisher to a TCAKit effect
/// let effect = dataPublisher
///     .map { data in AppAction.dataLoaded(data) }
///     .eraseToEffect()
///
/// // Use in reducer
/// func appReducer(state: inout AppState, action: AppAction, dependencies: Dependencies) -> Effect<AppAction> {
///     switch action {
///     case .loadData:
///         return loadDataPublisher
///             .map { .dataLoaded($0) }
///             .eraseToEffect()
///     }
/// }
/// ```
///
/// ## Store to Publisher Bridge
///
/// ```swift
/// // Receive the current state, then every later change. Equal states are sent too,
/// // so removeDuplicates() keeps only the changes that alter the count.
/// store.stateChangesPublisher
///     .map { $0.count }
///     .removeDuplicates()
///     .sink { count in
///         print("Count is now: \(count)")
///     }
///     .store(in: &cancellables)
///
/// // Read the current state once, then finish
/// store.statePublisher
///     .sink { state in
///         print("Current count: \(state.count)")
///     }
///     .store(in: &cancellables)
/// ```
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
public extension Publisher where Failure == Never {
    /// Converts a Combine publisher to a TCAKit effect
    ///
    /// The effect sends only the publisher's first value as an action; later values are ignored.
    /// If the publisher finishes before sending a value, the effect sends no action.
    /// If the effect's task is cancelled, the subscription is cancelled. The effect then ends at once
    /// with no action if it is waiting for a value. A value sent while the subscription is being set up
    /// is still returned, even if the task was cancelled before or during that subscription.
    /// An effect cancelled by its id (`cancellable(id:)` with `Effect.cancel(id:)`) sends nothing,
    /// because the store drops its action, even if a value has arrived.
    ///
    /// - Returns: A TCAKit effect that sends the publisher's first value as an action
    func eraseToEffect() -> Effect<Output> {
        let publisher = self
        return Effect { await firstValue(of: publisher) }
    }
}

/// Resumes its continuation at most once, whichever event arrives first.
///
/// A cancellation that arrives before the subscription is set up only waits: the subscription
/// still runs, so a value it sends is kept. The effect then ends with nil once the subscription
/// is set up, unless a value has arrived.
private final class SingleResume<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value?, Never>?
    private var cancellable: AnyCancellable?
    private var isDone = false
    /// Set once the subscription is set up and the effect is waiting for a value.
    private var isWaiting = false
    /// A cancellation that arrived before `isWaiting` was set.
    private var cancelRequested = false

    func install(_ continuation: CheckedContinuation<Value?, Never>) {
        lock.lock()
        if isDone {
            lock.unlock()
            continuation.resume(returning: nil)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func setCancellable(_ newValue: AnyCancellable) {
        lock.lock()
        if isDone {
            lock.unlock()
            newValue.cancel()
            return
        }
        cancellable = newValue
        isWaiting = true
        let endNow = cancelRequested
        lock.unlock()
        if endNow {
            finish(with: nil)
        }
    }

    /// Handles cancellation of the task: ends the wait now, or once the subscription is set up.
    func cancel() {
        lock.lock()
        if isDone {
            lock.unlock()
        } else if isWaiting {
            lock.unlock()
            finish(with: nil)
        } else {
            cancelRequested = true
            lock.unlock()
        }
    }

    func finish(with value: Value?) {
        lock.lock()
        if isDone {
            lock.unlock()
            return
        }
        isDone = true
        let continuation = self.continuation
        let cancellable = self.cancellable
        self.continuation = nil
        self.cancellable = nil
        lock.unlock()
        cancellable?.cancel()
        continuation?.resume(returning: value)
    }
}

/// Returns the first value of a publisher, or nil if it finishes, fails or is cancelled while waiting.
/// A value sent during the subscription is returned even if the task was cancelled before or during it.
/// Dropping the action of an effect cancelled by its id is left to the store.
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
private func firstValue<P: Publisher>(of publisher: P) async -> P.Output? {
    let box = SingleResume<P.Output>()
    return await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<P.Output?, Never>) in
            box.install(continuation)
            let cancellable = publisher.sink(
                receiveCompletion: { _ in box.finish(with: nil) },
                receiveValue: { box.finish(with: $0) }
            )
            box.setCancellable(cancellable)
        }
    } onCancel: {
        box.cancel()
    }
}

/// Extension to convert Combine publishers that can fail to TCAKit effects
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
public extension Publisher where Failure: Error {
    /// Converts a Combine publisher that can fail to a TCAKit effect
    ///
    /// The effect sends only the publisher's first value as an action; later values are ignored.
    /// If the publisher fails or finishes before sending a value, the error is discarded and the
    /// effect sends no action.
    /// If the effect's task is cancelled, the subscription is cancelled. The effect then ends at once
    /// with no action if it is waiting for a value. A value sent while the subscription is being set up
    /// is still returned, even if the task was cancelled before or during that subscription.
    /// An effect cancelled by its id (`cancellable(id:)` with `Effect.cancel(id:)`) sends nothing,
    /// because the store drops its action, even if a value has arrived.
    ///
    /// - Returns: A TCAKit effect that sends the publisher's first value as an action
    func eraseToEffect() -> Effect<Output> {
        let publisher = self
        return Effect { await firstValue(of: publisher) }
    }
}

// MARK: - Store to Publisher Bridge

/// Extension to convert TCAKit stores to Combine publishers
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
public extension Store {
    /// Creates a Combine publisher that emits the current state once, then finishes
    ///
    /// The state is read on the main actor shortly after the subscriber requests the value, not at the
    /// moment of subscription, so an action sent in between is included. To keep receiving changes, use
    /// `stateChangesPublisher`.
    ///
    /// - Returns: A publisher that emits the store's current state once, then finishes
    var statePublisher: AnyPublisher<State, Never> {
        return StatePublisher(store: self)
            .eraseToAnyPublisher()
    }

    /// Creates a Combine publisher that emits the current state, then every later state change
    ///
    /// The first value is the state at the time of subscription. Each later change is then sent once, in
    /// order, after the store holds the new state. So the first value of a subscription made inside a
    /// state change (for example in a `$state` sink) is the state before that change, and the change
    /// follows. A subscriber may send actions from its closures, and no change is lost.
    ///
    /// Changes beyond the subscriber's demand are buffered, in order, and sent as more is requested. The
    /// buffer is not limited, so a subscriber that never requests keeps every change until it cancels.
    ///
    /// Every action sends a value, even one that leaves the state equal to what it was, because State
    /// need not be `Equatable` and the publisher cannot tell. A scoped store also sends a value each time
    /// it copies its parent's state. Use `removeDuplicates()` where a subscriber needs only actual changes.
    ///
    /// Once the store is deallocated, the subscriber gets the buffered values it still has demand for, in
    /// order, and then `.finished`. When its demand runs out first, it gets `.finished` at once and the
    /// buffered values it did not request are dropped. Subscribing after the store is gone sends only `.finished`.
    /// Neither the publisher nor a subscription keeps the store alive. After the subscription is
    /// cancelled, nothing more is sent.
    ///
    /// Values are delivered on the main thread. Subscribing, requesting and cancelling may happen on any
    /// thread. A subscription made on another thread still gets the state at the moment it subscribed,
    /// even if the main actor sends actions right after.
    ///
    /// - Returns: A publisher that emits the store's current state, then each later state change
    var stateChangesPublisher: AnyPublisher<State, Never> {
        return StateChangesPublisher(feed: stateFeed)
            .eraseToAnyPublisher()
    }
}

// MARK: - Internal Publishers

/// A Combine publisher that emits the current state of a TCAKit store
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
private struct StatePublisher<State, Action>: Publisher {
    typealias Output = State
    typealias Failure = Never

    private let store: Store<State, Action>

    init(store: Store<State, Action>) {
        self.store = store
    }

    func receive<S>(subscriber: S) where S: Subscriber, Failure == S.Failure, Output == S.Input {
        let subscription = StateSubscription(store: store, subscriber: subscriber)
        subscriber.receive(subscription: subscription)
    }
}

// MARK: - Internal Subscriptions

/// A Combine subscription that provides the current state of a TCAKit store
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
private final class StateSubscription<State, Action, S: Subscriber>: Subscription
where S.Input == State, S.Failure == Never {
    private let store: Store<State, Action>
    private let subscriber: S
    private var isCancelled = false

    init(store: Store<State, Action>, subscriber: S) {
        self.store = store
        self.subscriber = subscriber
    }

    func request(_ demand: Subscribers.Demand) {
        guard !isCancelled, demand > 0 else { return }

        Task { @MainActor in
            let currentState = await store.state
            _ = subscriber.receive(currentState)
            subscriber.receive(completion: .finished)
        }
    }

    func cancel() {
        isCancelled = true
    }
}

// MARK: - Utility Extensions

/// Extension to create effects from async operations
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
public extension Effect {
    /// Creates an effect from a Combine publisher
    ///
    /// The effect sends only the publisher's first value as an action; later values are ignored.
    /// If the publisher finishes before sending a value, the effect sends no action.
    /// If the effect's task is cancelled, the subscription is cancelled. The effect then ends at once
    /// with no action if it is waiting for a value. A value sent while the subscription is being set up
    /// is still returned, even if the task was cancelled before or during that subscription.
    /// An effect cancelled by its id (`cancellable(id:)` with `Effect.cancel(id:)`) sends nothing,
    /// because the store drops its action, even if a value has arrived.
    ///
    /// - Parameter publisher: The Combine publisher to convert
    /// - Returns: A TCAKit effect that sends the publisher's first value as an action
    static func fromPublisher<PublisherType: Publisher>(
        _ publisher: PublisherType
    ) -> Effect<PublisherType.Output> where PublisherType.Failure == Never {
        return publisher.eraseToEffect()
    }

    /// Creates an effect from a Combine publisher that can fail
    ///
    /// The effect sends only the publisher's first value as an action; later values are ignored.
    /// If the publisher fails or finishes before sending a value, the error is discarded and the
    /// effect sends no action.
    /// If the effect's task is cancelled, the subscription is cancelled. The effect then ends at once
    /// with no action if it is waiting for a value. A value sent while the subscription is being set up
    /// is still returned, even if the task was cancelled before or during that subscription.
    /// An effect cancelled by its id (`cancellable(id:)` with `Effect.cancel(id:)`) sends nothing,
    /// because the store drops its action, even if a value has arrived.
    ///
    /// - Parameter publisher: The Combine publisher to convert
    /// - Returns: A TCAKit effect that sends the publisher's first value as an action
    static func fromPublisher<PublisherType: Publisher>(
        _ publisher: PublisherType
    ) -> Effect<PublisherType.Output> where PublisherType.Failure: Error {
        return publisher.eraseToEffect()
    }
}

// MARK: - Action Sending Bridge

/// Extension to send actions to a store from Combine publishers
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
public extension Publisher where Output: Sendable, Failure == Never {
    /// Sends the publisher's output as actions to the given store
    ///
    /// - Parameter store: The store to send actions to
    /// - Returns: A cancellable for the subscription
    func send(to store: Store<Output, Output>) -> AnyCancellable {
        return self
            .sink { action in
                Task { @MainActor in
                    store.send(action)
                }
            }
    }
}

/// Extension to send actions to a store from Combine publishers with action mapping
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
public extension Publisher where Failure == Never {
    /// Sends the publisher's output as actions to the given store after mapping
    ///
    /// - Parameters:
    ///   - store: The store to send actions to
    ///   - transform: A closure to transform the output to an action
    /// - Returns: A cancellable for the subscription
    func send<Action>(
        to store: Store<Action, Action>,
        transform: @escaping (Output) -> Action
    ) -> AnyCancellable {
        return self
            .map(transform)
            .sink { action in
                Task { @MainActor in
                    store.send(action)
                }
            }
    }
}
