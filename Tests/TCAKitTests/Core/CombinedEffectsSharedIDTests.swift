//  CombinedEffectsSharedIDTests.swift
//  tca-kit

import Foundation
import Testing
@testable import TCAKit

private enum SharedIDAction: Equatable {
    case start, restart, cancel, end
    case loaded(String)
}

/// Runs until the task is cancelled or `seconds` pass, then yields `.loaded(name)` anyway.
private func load(_ name: String, seconds: Double = 0.1) -> Effect<SharedIDAction> {
    Effect {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        return SharedIDAction.loaded(name)
    }
}

private func on(
    _ trigger: SharedIDAction, _ effect: Effect<SharedIDAction>
) -> Reducer<[String], SharedIDAction> {
    { _, action, _ in action == trigger ? effect : .none }
}

private let recordLoaded: Reducer<[String], SharedIDAction> = { state, action, _ in
    if case .loaded(let name) = action { state.append(name) }
    return .none
}

@MainActor
private func makeStore(_ reducer: @escaping Reducer<[String], SharedIDAction>) -> Store<[String], SharedIDAction> {
    Store(initialState: [], reducer: ReducerUtilities.combine(recordLoaded, reducer), dependencies: .test)
}

/// Waits until `condition` holds, or five seconds have passed.
@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline, !condition() { try? await Task.sleep(nanoseconds: 2_000_000) }
    return condition()
}

/// Effects of one combined effect that share a cancellation id are tracked together.
@Suite struct CombinedEffectsSharedIDTests {

    @Test(arguments: [false, true])
    @MainActor func effectsWithTheSameIDAllDeliver(cancelInFlight: Bool) async {
        let store = makeStore(ReducerUtilities.combine(
            on(.start, load("users").cancellable(id: "refresh", cancelInFlight: cancelInFlight)),
            on(.start, load("posts").cancellable(id: "refresh", cancelInFlight: cancelInFlight))
        ))

        store.send(.start)

        #expect(await waitUntil { store.state.count == 2 })
        #expect(store.state.sorted() == ["posts", "users"])
        #expect(await waitUntil { store.inflightTasksByID.isEmpty })
    }

    @Test @MainActor func cancellingTheIDStopsEveryEffectWithIt() async {
        let store = makeStore(ReducerUtilities.combine(
            on(.start, load("users").cancellable(id: "refresh")),
            on(.start, load("posts").cancellable(id: "refresh")),
            on(.start, load("other", seconds: 0.4).cancellable(id: "other")),
            on(.cancel, .cancel(id: "refresh"))
        ))

        store.send(.start)
        store.send(.cancel)

        // "other" is the slowest, so the cancelled loads would have arrived before it
        #expect(await waitUntil { store.state.contains("other") })
        #expect(store.state == ["other"])
    }

    @Test @MainActor func oneEffectThatCancelsInFlightReplacesTheEarlierEffect() async {
        let store = makeStore(ReducerUtilities.combine(
            on(.start, load("old").cancellable(id: "refresh")),
            on(.restart, load("users", seconds: 0.4).cancellable(id: "refresh")),
            on(.restart, load("posts", seconds: 0.4).cancellable(id: "refresh", cancelInFlight: true))
        ))

        store.send(.start)
        store.send(.restart)

        #expect(await waitUntil { store.state.count == 2 })
        #expect(store.state.sorted() == ["posts", "users"])
    }

    @Test @MainActor func aCancellationRequestStopsOnlyTheEffectsBeforeIt() async {
        let store = makeStore(ReducerUtilities.combine(
            on(.start, load("before").cancellable(id: "refresh")),
            on(.start, .cancel(id: "refresh")),
            on(.start, load("after", seconds: 0.4).cancellable(id: "refresh"))
        ))

        store.send(.start)

        #expect(await waitUntil { store.state.contains("after") })
        #expect(store.state == ["after"])
    }
}
