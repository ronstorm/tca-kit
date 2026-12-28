//  StoreCancellationTests.swift
//  tca-kit

import Testing
@testable import TCAKit

// MARK: - Helpers

/// Lets the test decide when effects may finish, and records which effects exited.
private actor Gate {
    private(set) var isOpen = false
    private(set) var exited: Set<Int> = []

    func open() { isOpen = true }
    func markExited(_ id: Int) { exited.insert(id) }
}

private struct CancelState {
    var delivered: [Int] = []
}

private enum CancelAction {
    case start(Int)
    case cancel(Int)
    case finished(Int)
}

@MainActor
private func makeStore(gate: Gate) -> Store<CancelState, CancelAction> {
    Store<CancelState, CancelAction>(
        initialState: CancelState(),
        reducer: { state, action, _ in
            switch action {
            case .start(let id):
                return Effect<CancelAction>.task(
                    operation: {
                        defer { Task { await gate.markExited(id) } }
                        // Honours cancellation: Task.sleep throws when cancelled.
                        while await !gate.isOpen {
                            try await Task.sleep(nanoseconds: 5_000_000)
                        }
                        return id
                    },
                    transform: { CancelAction.finished($0) }
                )
                .cancellable(id: id)
            case .cancel(let id):
                return Effect<CancelAction>.cancel(id: id)
            case .finished(let id):
                state.delivered.append(id)
                return .none
            }
        },
        dependencies: Dependencies()
    )
}

/// Polls `condition` until it is true or the deadline passes.
@MainActor
private func waitUntil(timeout: Double = 5, _ condition: @MainActor () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await condition()
}

// MARK: - Tests

@Suite struct StoreCancellationTests {
    @Test @MainActor func cancelledEffectNeverDeliversItsAction() async throws {
        let gate = Gate()
        let store = makeStore(gate: gate)

        store.send(.start(1))
        // Let the effect begin waiting, then cancel it.
        try await Task.sleep(nanoseconds: 20_000_000)
        store.send(.cancel(1))

        // Release the gate: a non-cancelled effect would now finish and deliver.
        await gate.open()
        // Wait for the effect's operation to have exited.
        let exited = await waitUntil { await gate.exited.contains(1) }
        #expect(exited, "cancelled effect's operation should exit")
        // Brief grace period for a late delivery to reach the main actor.
        try await Task.sleep(nanoseconds: 50_000_000)

        #expect(store.state.delivered.isEmpty)
    }

    @Test @MainActor func cancellingOneIdLeavesOtherIdRunning() async throws {
        let gate = Gate()
        let store = makeStore(gate: gate)

        store.send(.start(1))
        store.send(.start(2))
        try await Task.sleep(nanoseconds: 20_000_000)
        store.send(.cancel(1))

        await gate.open()

        let delivered = await waitUntil { store.state.delivered.contains(2) }
        #expect(delivered, "effect with a different id should still deliver")

        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(store.state.delivered == [2])
    }
}
