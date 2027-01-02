//  TestStoreReceiveTests.swift
//  tca-kit

import Foundation
import Testing
@testable import TCAKit

/// TestStore holds each action that an effect sends until `receive` takes it, and applies it then.
/// So each action is applied exactly once, and the effect does not apply it a second time.
@Suite struct TestStoreReceiveTests {
    struct ItemsState: Equatable {
        var items = 0
        var pings = 0
    }

    enum ItemsAction: Equatable {
        case load
        case loaded
        case ping
    }

    /// Runs send, receive and a wait longer than the effect, then reads the store's own state.
    @MainActor
    private func itemsAfterReceiving(_ effect: Effect<ItemsAction>) async -> Int {
        let store = TestStore<ItemsState, ItemsAction>(
            initialState: ItemsState(),
            reducer: { state, action, _ in
                switch action {
                case .load:
                    return effect
                case .loaded:
                    state.items += 1
                case .ping:
                    state.pings += 1
                }
                return .none
            },
            dependencies: Dependencies.test
        )
        _ = await store.send(.load) { _ in }
        _ = await store.receive(.loaded) { $0.items = 1 }
        try? await Task.sleep(nanoseconds: 150_000_000)
        _ = await store.send(.ping) { $0.pings = 1 }
        return store.state.items
    }

    @Test @MainActor func aReceivedActionIsAppliedOnce() async {
        let effect = Effect<ItemsAction> {
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return nil }
            return .loaded
        }
        #expect(await itemsAfterReceiving(effect) == 1)
    }

    @Test @MainActor func actionsOfSeveralRunningEffectsAreAppliedOnce() async {
        // Both effects are still running when the first `receive` is called.
        let store = TestStore<[String], StoreEffectDeliveryTests.TapAction>(
            initialState: [],
            reducer: { state, action, _ in
                func later(_ name: String) -> Effect<StoreEffectDeliveryTests.TapAction> {
                    Effect {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        return .delivered(name)
                    }
                }
                switch action {
                case .tapFirst:
                    return later("first")
                case .tapSecond:
                    return later("second")
                case .delivered(let name):
                    state.append(name)
                    return .none
                }
            },
            dependencies: Dependencies.test
        )
        _ = await store.send(.tapFirst) { _ in }
        _ = await store.send(.tapSecond) { _ in }
        _ = await store.receive(.delivered("first")) { $0 = ["first"] }
        _ = await store.receive(.delivered("second")) { $0 = ["first", "second"] }
        try? await Task.sleep(nanoseconds: 150_000_000)
        _ = await store.send(.delivered("end")) { $0 = ["first", "second", "end"] }
        #expect(store.state == ["first", "second", "end"])
    }

    @Test @MainActor func aReceivedActionIsAppliedOnceWhenTheEffectIgnoresCancellation() async {
        let effect = Effect<ItemsAction> {
            try? await Task.sleep(nanoseconds: 50_000_000)
            return .loaded
        }
        #expect(await itemsAfterReceiving(effect) == 1)
    }
}
