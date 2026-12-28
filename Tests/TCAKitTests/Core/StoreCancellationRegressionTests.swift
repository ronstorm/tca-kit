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
                case .start(let number):
                    return Effect<Action> {
                        // Deliberately ignores cancellation.
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        return .delivered(number)
                    }
                    .cancellable(id: "work", cancelInFlight: true)
                case .cancel:
                    return Effect<Action>.cancel(id: "work")
                case .delivered(let number):
                    state.delivered.append(number)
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

final class FinishFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

extension StoreCancellationRegressionTests {
    @Test @MainActor func finishedOlderTaskDoesNotRemoveNewerEntry() async throws {
        let shortDone = FinishFlag()
        let store = Store<State, Action>(
            initialState: State(),
            reducer: { state, action, _ in
                switch action {
                case .start(let number):
                    let isShort = number == 1
                    return Effect<Action> {
                        // Deliberately ignores cancellation.
                        try? await Task.sleep(nanoseconds: isShort ? 50_000_000 : 600_000_000)
                        if isShort { shortDone.set() }
                        return .delivered(number)
                    }
                    .cancellable(id: "work", cancelInFlight: number == 2)
                case .cancel:
                    return Effect<Action>.cancel(id: "work")
                case .delivered(let number):
                    state.delivered.append(number)
                    return .none
                }
            },
            dependencies: Dependencies()
        )

        store.send(.start(1))
        store.send(.start(2))

        let deadline = Date().addingTimeInterval(5)
        while !shortDone.isSet && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(shortDone.isSet)
        // Let the short task's cleanup run.
        try? await Task.sleep(nanoseconds: 100_000_000)

        store.send(.cancel)
        try? await Task.sleep(nanoseconds: 900_000_000)
        #expect(store.state.delivered.isEmpty)
    }
}
