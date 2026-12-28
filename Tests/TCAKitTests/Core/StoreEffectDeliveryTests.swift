//  StoreEffectDeliveryTests.swift
//  tca-kit

import Foundation
import Testing
@testable import TCAKit

/// Which effect actions reach the store, and when a cancelled effect's action doesn't.
@Suite struct StoreEffectDeliveryTests {
    // MARK: - Actions sent back to back

    enum TapAction: Equatable {
        case tapFirst
        case tapSecond
        case delivered(String)
    }

    /// Two actions in one main-actor turn, each returning an effect without an id.
    @MainActor
    private func deliveries(
        _ makeEffect: @escaping (String) -> Effect<TapAction>
    ) async -> [String] {
        let store = Store<[String], TapAction>(
            initialState: [],
            reducer: { state, action, _ in
                switch action {
                case .tapFirst:
                    return makeEffect("first")
                case .tapSecond:
                    return makeEffect("second")
                case .delivered(let name):
                    state.append(name)
                    return .none
                }
            },
            dependencies: Dependencies()
        )
        store.send(.tapFirst)
        store.send(.tapSecond)
        _ = await waitUntil { store.state.count == 2 }
        return store.state.sorted()
    }

    @Test @MainActor func backToBackSendEffectsAreBothDelivered() async {
        #expect(await deliveries { .send(.delivered($0)) } == ["first", "second"])
    }

    @Test @MainActor func backToBackTaskEffectsAreBothDelivered() async {
        let delivered = await deliveries { name in
            .task(operation: { name }, transform: { .delivered($0) })
        }
        #expect(delivered == ["first", "second"])
    }

    // MARK: - Cancelling while the action is on its way

    enum RaceAction {
        case start(Int)
        case cancel(Int)
        case delivered(Int)
    }

    struct RaceState {
        var cancelled: Set<Int> = []
        var late: [Int] = []
    }

    /// The effect finishes at about the moment it is cancelled. Whichever comes first, its
    /// action must not arrive after the cancellation.
    @Test @MainActor func aCancelledEffectNeverDeliversAfterTheCancellation() async {
        let store = Store<RaceState, RaceAction>(
            initialState: RaceState(),
            reducer: { state, action, _ in
                switch action {
                case .start(let run):
                    return Effect<RaceAction> { .delivered(run) }.cancellable(id: run)
                case .cancel(let run):
                    state.cancelled.insert(run)
                    return .cancel(id: run)
                case .delivered(let run):
                    if state.cancelled.contains(run) { state.late.append(run) }
                    return .none
                }
            },
            dependencies: Dependencies()
        )
        for run in 0..<3_000 {
            store.send(.start(run))
            for _ in 0..<(run % 6) { await Task.yield() }
            store.send(.cancel(run))
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(store.state.late.isEmpty, "\(store.state.late.count) of 3000 arrived late")
    }

    // MARK: - Scoped stores

    struct ParentState {
        var child = ChildState()
    }

    struct ChildState: Equatable {
        var loaded = 0
        var cancelled = false
    }

    enum ParentAction {
        case child(ChildAction)
    }

    enum ChildAction {
        case load
        case noop
        case loaded
    }

    /// Records that the running effect was cancelled, which the scope without an extractor
    /// can't show through its state.
    final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    @MainActor
    private func makeParent(_ cancelled: CancelFlag, _ finished: CancelFlag) -> Store<ParentState, ParentAction> {
        Store(
            initialState: ParentState(),
            reducer: { state, action, _ in
                switch action {
                case .child(.load):
                    return Effect {
                        do { try await Task.sleep(nanoseconds: 50_000_000) } catch { cancelled.set(); return nil }
                        finished.set()
                        return .child(.loaded)
                    }
                case .child(.noop):
                    return .none
                case .child(.loaded):
                    state.child.loaded += 1
                    return .none
                }
            },
            dependencies: Dependencies()
        )
    }

    @Test @MainActor func aNoneEffectLeavesAScopedStoresEffectRunning() async {
        let cancelled = CancelFlag()
        let parent = makeParent(cancelled, CancelFlag())
        let child = parent.scope(
            state: \.child,
            action: ParentAction.child,
            toLocalAction: { if case .child(let action) = $0 { return action } else { return nil } }
        )
        child.send(.load)
        await Task.yield()
        child.send(.noop)
        #expect(await waitUntil { parent.state.child.loaded == 1 })
        #expect(!cancelled.isSet)
    }

    @Test @MainActor func aNoneEffectLeavesAScopedStoresEffectRunningWithoutAnExtractor() async {
        let cancelled = CancelFlag()
        let finished = CancelFlag()
        let parent = makeParent(cancelled, finished)
        let child = parent.scope(state: \.child, action: ParentAction.child)
        child.send(.load)
        await Task.yield()
        child.send(.noop)
        #expect(await waitUntil { finished.isSet || cancelled.isSet })
        #expect(finished.isSet && !cancelled.isSet)
        #expect(parent.state.child.loaded == 0) // this variant drops the effect's action
    }

    // MARK: - Helpers

    @MainActor
    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }
}
