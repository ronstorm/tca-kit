//  PublisherEffectDeliveryTests.swift
//  tca-kit

import Foundation
import Combine
import Testing
@testable import TCAKit

/// Publisher effects sent back to back both deliver their action, and a cancelled
/// publisher effect ends with nil instead of hanging.
@Suite struct PublisherEffectDeliveryTests {
    struct TestError: Error {}

    enum TapAction: Equatable {
        case tapFirst
        case tapSecond
        case sentinel
        case delivered(String)
    }

    /// Lock-protected state shared between a test and the task that runs an effect.
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var ended = false
        private var result: Int?
        private var subscribed = false

        func end(with value: Int?) {
            lock.lock()
            defer { lock.unlock() }
            ended = true
            result = value
        }

        func markSubscribed() {
            lock.lock()
            defer { lock.unlock() }
            subscribed = true
        }

        var hasEnded: Bool {
            lock.lock()
            defer { lock.unlock() }
            return ended
        }

        var endedValue: Int? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }

        var isSubscribed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return subscribed
        }
    }

    /// Polls until the condition holds or the deadline passes. Returns whether it held.
    @MainActor
    private func waitUntil(timeout: Double = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    /// A store whose `.delivered` actions are appended to its state; other actions use `effect`.
    @MainActor
    private func makeStore(
        _ effect: @escaping (TapAction) -> Effect<TapAction>
    ) -> Store<[String], TapAction> {
        Store(
            initialState: [],
            reducer: { state, action, _ in
                if case .delivered(let name) = action {
                    state.append(name)
                    return .none
                }
                return effect(action)
            },
            dependencies: Dependencies()
        )
    }

    /// Runs the effect in a task that records its result in `probe`.
    /// The task inherits the main actor, so it cannot start until the caller suspends.
    @MainActor
    private func run(_ effect: Effect<Int>, into probe: Probe) -> Task<Void, Never> {
        Task {
            let value = await effect.run()
            probe.end(with: value)
        }
    }

    // MARK: - Actions sent back to back

    @Test @MainActor func backToBackJustEffectsBothDeliver() async {
        let store = makeStore { action in
            switch action {
            case .tapFirst: return Just(.delivered("first")).eraseToEffect()
            case .tapSecond: return Just(.delivered("second")).eraseToEffect()
            case .sentinel: return .send(.delivered("sentinel"))
            case .delivered: return .none
            }
        }
        store.send(.tapFirst)
        store.send(.tapSecond)
        let arrived = await waitUntil { store.state.count == 2 }
        #expect(arrived)
        #expect(store.state.sorted() == ["first", "second"])
    }

    @Test @MainActor func backToBackFailableEffectsBothDeliver() async {
        let store = makeStore { action in
            switch action {
            case .tapFirst:
                return Just(.delivered("first")).setFailureType(to: TestError.self).eraseToEffect()
            case .tapSecond:
                return Just(.delivered("second")).setFailureType(to: TestError.self).eraseToEffect()
            case .sentinel: return .send(.delivered("sentinel"))
            case .delivered: return .none
            }
        }
        store.send(.tapFirst)
        store.send(.tapSecond)
        let arrived = await waitUntil { store.state.count == 2 }
        #expect(arrived)
        #expect(store.state.sorted() == ["first", "second"])
    }

    @Test @MainActor func backToBackFromPublisherBothDeliver() async {
        let store = makeStore { action in
            switch action {
            case .tapFirst: return Effect<TapAction>.fromPublisher(Just(.delivered("first")))
            case .tapSecond: return Effect<TapAction>.fromPublisher(Just(.delivered("second")))
            case .sentinel: return .send(.delivered("sentinel"))
            case .delivered: return .none
            }
        }
        store.send(.tapFirst)
        store.send(.tapSecond)
        let arrived = await waitUntil { store.state.count == 2 }
        #expect(arrived)
        #expect(store.state.sorted() == ["first", "second"])
    }

    @Test @MainActor func backToBackFailableFromPublisherBothDeliver() async {
        let store = makeStore { action in
            switch action {
            case .tapFirst:
                return Effect<TapAction>.fromPublisher(Just(.delivered("first")).setFailureType(to: TestError.self))
            case .tapSecond:
                return Effect<TapAction>.fromPublisher(Just(.delivered("second")).setFailureType(to: TestError.self))
            case .sentinel: return .send(.delivered("sentinel"))
            case .delivered: return .none
            }
        }
        store.send(.tapFirst)
        store.send(.tapSecond)
        let arrived = await waitUntil { store.state.count == 2 }
        #expect(arrived)
        #expect(store.state.sorted() == ["first", "second"])
    }

    @Test @MainActor func backToBackThroughScopedStoreBothDeliver() async {
        let parent = makeStore { action in
            switch action {
            case .tapFirst: return Just(.delivered("first")).eraseToEffect()
            case .tapSecond: return Just(.delivered("second")).eraseToEffect()
            case .sentinel: return .send(.delivered("sentinel"))
            case .delivered: return .none
            }
        }
        let local = parent.scope(state: { $0 }, action: { $0 }, toLocalAction: { $0 })
        local.send(.tapFirst)
        local.send(.tapSecond)
        let arrived = await waitUntil { parent.state.count == 2 }
        #expect(arrived)
        #expect(parent.state.sorted() == ["first", "second"])
    }

    // MARK: - Cancellation by id

    @Test @MainActor func effectCancelledByIdBeforeItRunsDeliversNothing() async {
        let store = makeStore { action in
            switch action {
            case .tapFirst:
                return Just(.delivered("first")).eraseToEffect().cancellable(id: "slow")
            case .tapSecond:
                return .cancel(id: "slow")
            case .sentinel: return .send(.delivered("sentinel"))
            case .delivered: return .none
            }
        }
        store.send(.tapFirst)
        store.send(.tapSecond)
        store.send(.sentinel)
        let arrived = await waitUntil { store.state.contains("sentinel") }
        #expect(arrived)
        #expect(store.state == ["sentinel"])
    }

    // MARK: - Effects that end without a value

    @Test @MainActor func neverSendingPublisherEndsWhenCancelledBeforeItStarts() async {
        let probe = Probe()
        let effect = PassthroughSubject<Int, Never>().eraseToEffect()
        let task = run(effect, into: probe)
        task.cancel()
        let ended = await waitUntil { probe.hasEnded }
        #expect(ended)
        #expect(probe.endedValue == nil)
    }

    @Test @MainActor func neverSendingPublisherEndsWhenCancelledWhileWaiting() async {
        let probe = Probe()
        let subject = PassthroughSubject<Int, Never>()
        let effect = subject
            .handleEvents(receiveSubscription: { _ in probe.markSubscribed() })
            .eraseToEffect()
        let task = run(effect, into: probe)
        let subscribed = await waitUntil { probe.isSubscribed }
        #expect(subscribed)
        task.cancel()
        let ended = await waitUntil { probe.hasEnded }
        #expect(ended)
        #expect(probe.endedValue == nil)
    }

    @Test @MainActor func valueSentAfterCancellationWhileWaitingIsIgnored() async {
        let probe = Probe()
        let subject = PassthroughSubject<Int, Never>()
        let effect = subject
            .handleEvents(receiveSubscription: { _ in probe.markSubscribed() })
            .eraseToEffect()
        let task = run(effect, into: probe)
        let subscribed = await waitUntil { probe.isSubscribed }
        #expect(subscribed)
        task.cancel()
        let ended = await waitUntil { probe.hasEnded }
        #expect(ended)
        // The subscription was cancelled, so this value must not resume the effect a second time.
        subject.send(1)
        #expect(probe.endedValue == nil)
    }

    @Test @MainActor func emptyPublisherCancelledDuringSubscriptionEndsWithNil() async {
        let probe = Probe()
        let effect = Empty<Int, Never>(completeImmediately: false)
            .handleEvents(receiveSubscription: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            })
            .eraseToEffect()
        _ = run(effect, into: probe)
        let ended = await waitUntil { probe.hasEnded }
        #expect(ended)
        #expect(probe.endedValue == nil)
    }

    // MARK: - Values during subscription

    @Test @MainActor func valueSentDuringCancelledSubscriptionIsReturned() async {
        let probe = Probe()
        let effect = Just(7)
            .handleEvents(receiveSubscription: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            })
            .eraseToEffect()
        _ = run(effect, into: probe)
        let ended = await waitUntil { probe.hasEnded }
        #expect(ended)
        #expect(probe.endedValue == 7)
    }

    @Test @MainActor func onlyTheFirstValueIsReturned() async {
        let probe = Probe()
        let effect = [1, 2, 3].publisher.eraseToEffect()
        _ = run(effect, into: probe)
        let ended = await waitUntil { probe.hasEnded }
        #expect(ended)
        #expect(probe.endedValue == 1)
    }

    @Test @MainActor func failingPublisherWithoutValueEndsWithNil() async {
        let probe = Probe()
        let effect = Fail<Int, TestError>(error: TestError()).eraseToEffect()
        _ = run(effect, into: probe)
        let ended = await waitUntil { probe.hasEnded }
        #expect(ended)
        #expect(probe.endedValue == nil)
    }
}
