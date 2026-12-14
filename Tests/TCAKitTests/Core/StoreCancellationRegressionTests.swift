//  StoreCancellationRegressionTests.swift
//  tca-kit

import Foundation
import Testing
@testable import TCAKit

@Suite struct StoreCancellationRegressionTests {
    enum Action: Equatable {
        case start(Int)
        case cancel
        case delivered(Int)
    }

    struct State {
        var delivered: [Int] = []
    }

    @MainActor
    private func makeStore() -> Store<State, Action> {
        Store<State, Action>(
            initialState: State(),
            reducer: { state, action, _ in
                switch action {
                case .start(let n):
                    return Effect<Action> {
                        // Deliberately ignores cancellation.
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        return .delivered(n)
                    }
                    .cancellable(id: "work", cancelInFlight: true)
                case .cancel:
                    return Effect<Action>.cancel(id: "work")
                case .delivered(let n):
                    state.delivered.append(n)
                    return .none
                }
            },
            dependencies: Dependencies()
        )
    }

    @Test @MainActor func cancelledEffectsDeliverNothing() async throws {
        let store = makeStore()
        store.send(.start(1))
        store.send(.start(2))
        store.send(.cancel)

        try? await Task.sleep(nanoseconds: 400_000_000)
        #expect(store.state.delivered.isEmpty)
    }
}
