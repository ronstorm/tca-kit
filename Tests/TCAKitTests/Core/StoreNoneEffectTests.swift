//  StoreNoneEffectTests.swift
//  tca-kit

import Testing
import Foundation
@testable import TCAKit

@Suite struct StoreNoneEffectTests {
    enum Act: Equatable {
        case start
        case noop
        case replace
        case delivered(String)
    }

    struct LogState: Equatable {
        var log: [String] = []
    }

    final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    @MainActor
    private func makeStore(flag: CancelFlag = CancelFlag()) -> Store<LogState, Act> {
        Store<LogState, Act>(
            initialState: LogState(),
            reducer: { state, action, _ in
                switch action {
                case .start:
                    return Effect<Act> {
                        do { try await Task.sleep(nanoseconds: 300_000_000) } catch { flag.set(); return nil }
                        return .delivered("long")
                    }
                case .noop:
                    return .none
                case .replace:
                    return Effect<Act> {
                        do { try await Task.sleep(nanoseconds: 10_000_000) } catch { return nil }
                        return .delivered("replacement")
                    }
                case .delivered(let name):
                    state.log.append(name)
                    return .none
                }
            },
            dependencies: Dependencies()
        )
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    @Test @MainActor func noneEffectDoesNotCancelRunningEffect() async {
        let flag = CancelFlag()
        let store = makeStore(flag: flag)
        store.send(.start)
        store.send(.noop)
        let delivered = await waitUntil { store.state.log.contains("long") }
        #expect(delivered)
        #expect(!flag.isSet)
        #expect(store.state.log == ["long"])
    }

    @Test @MainActor func realEffectWithoutIdStillCancelsRunningEffect() async {
        let flag = CancelFlag()
        let store = makeStore(flag: flag)
        store.send(.start)
        store.send(.replace)
        let cancelled = await waitUntil(timeout: 2) { flag.isSet }
        #expect(cancelled)
        let delivered = await waitUntil { store.state.log.contains("replacement") }
        #expect(delivered)
        #expect(store.state.log == ["replacement"])
    }
}
