//  StoreEffectLifetimeTests.swift
//  tca-kit

import Foundation
import Testing
@testable import TCAKit

private enum LifetimeAction: Equatable {
    case start, tick
}

/// Counts what the effects and the reducer did, and outlives the store
private final class LifetimeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var runs = 0
    private var ticks = 0
    var effectRuns: Int { lock.lock(); defer { lock.unlock() }; return runs }
    var ticksReduced: Int { lock.lock(); defer { lock.unlock() }; return ticks }
    func effectRan() { lock.lock(); runs += 1; lock.unlock() }
    func tickReduced() { lock.lock(); ticks += 1; lock.unlock() }
}

/// A store whose effect sends `.tick`. If `repeats` is set, `.tick` starts the effect again.
@MainActor
private func makeStore(
    _ log: LifetimeLog, repeats: Bool, _ effect: Effect<LifetimeAction>
) -> Store<Int, LifetimeAction> {
    Store(
        initialState: 0,
        reducer: { state, action, _ in
            if action == .tick {
                state += 1
                log.tickReduced()
                return repeats ? effect : .none
            }
            return effect
        },
        dependencies: .test
    )
}

/// Notes that it ran, waits a while, then sends `.tick`.
private func delayedTick(_ log: LifetimeLog, seconds: Double) -> Effect<LifetimeAction> {
    Effect {
        log.effectRan()
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        return LifetimeAction.tick
    }
}

@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline, !condition() { try? await Task.sleep(nanoseconds: 2_000_000) }
    return condition()
}

/// How long effects keep their store alive, and what happens to them once it is released.
@Suite struct StoreEffectLifetimeTests {

    @Test @MainActor func aRunningEffectKeepsItsStoreUntilItsActionIsSent() async {
        let log = LifetimeLog()
        var store: Store<Int, LifetimeAction>? = makeStore(log, repeats: false, delayedTick(log, seconds: 0.1))
        weak var weakStore: Store<Int, LifetimeAction>?
        weakStore = store

        store?.send(.start)
        #expect(await waitUntil { log.effectRuns == 1 })
        store = nil

        #expect(weakStore != nil)
        #expect(await waitUntil { log.ticksReduced == 1 })
        #expect(await waitUntil { weakStore == nil })
    }

    @Test @MainActor func anEffectThatHasNotBegunNeverRunsOnceItsStoreIsReleased() async {
        let log = LifetimeLog()
        var store: Store<Int, LifetimeAction>? = makeStore(log, repeats: false, delayedTick(log, seconds: 0))
        let later = makeStore(log, repeats: false, .send(.tick))
        weak var weakStore: Store<Int, LifetimeAction>?
        weakStore = store

        store?.send(.start)
        store = nil
        #expect(weakStore == nil)

        // This effect was started after the dropped one, so the dropped one would have begun before it
        later.send(.start)
        #expect(await waitUntil { later.state == 1 })
        #expect(log.effectRuns == 0)
        #expect(log.ticksReduced == 1)
    }

    enum Chain: CaseIterable { case poll, ready, combined, combinedAsOneUnit }

    /// Each action starts the next effect, so only releasing the store ends the chain. Nothing else is
    /// running when the next effect is due, which would keep the store alive.
    @Test(arguments: Chain.allCases, [false, true])
    @MainActor func aRepeatingEffectStopsWhenItsStoreIsReleased(chain: Chain, scoped: Bool) async {
        let log = LifetimeLog()
        let poll = delayedTick(log, seconds: 0.005)
        let effect: Effect<LifetimeAction>
        switch chain {
        case .poll: effect = poll
        case .ready: effect = .send(.tick)
        case .combined: effect = .combined([poll.cancellable(id: "poll"), Effect { nil }])
        case .combinedAsOneUnit: effect = .combined([Effect { nil }, poll])
        }
        var parent: Store<Int, LifetimeAction>? = makeStore(log, repeats: true, effect)
        var store = scoped ? parent?.scope(state: { $0 }, action: { $0 }, toLocalAction: { $0 }) : parent
        weak var weakStore: Store<Int, LifetimeAction>?
        weakStore = store

        store?.send(.start)
        #expect(await waitUntil { log.ticksReduced >= 3 })
        parent = nil
        store = nil

        #expect(await waitUntil { weakStore == nil })
    }
}
