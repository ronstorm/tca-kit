//  EffectSequenceTests.swift
//  tca-kit

import Testing
@testable import TCAKit

// MARK: - Helpers

private enum SeqAction: Equatable {
    case start
    case item(Int)
    case skip
    case cancel
    case ping
    case pong
    case other
}

private struct SeqState: Equatable {
    /// Every action the reducer has handled, in order
    var seen: [SeqAction] = []
}

/// Records that a side-effecting operation ran.
private actor RunRecorder {
    private(set) var ran = false

    func markRan() { ran = true }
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

/// An effect that yields one action after a suspension. Used as a sentinel.
private func pongEffect() -> Effect<SeqAction> {
    .task(operation: { await Task.yield(); return 1 }, transform: { _ in .pong })
}

// MARK: - Tests

@Suite struct EffectSequenceTests {
    @Test @MainActor func plainStoreSendsEveryActionInOrder() async {
        let store = Store<SeqState, SeqAction>(
            initialState: SeqState(),
            reducer: { state, action, _ in
                state.seen.append(action)
                switch action {
                case .start: return .sequence([.item(1), .item(2), .item(3)])
                default: return .none
                }
            },
            dependencies: Dependencies()
        )

        store.send(.start)

        let delivered = await waitUntil { store.state.seen.count == 4 }
        #expect(delivered, "all three sequenced actions should arrive")
        #expect(store.state.seen == [.start, .item(1), .item(2), .item(3)])
    }

    @Test @MainActor func scopedStoreSkipsOnlyTheNilMappedActionInTheMiddle() async {
        let parent = Store<SeqState, SeqAction>(
            initialState: SeqState(),
            reducer: { state, action, _ in
                state.seen.append(action)
                switch action {
                case .start: return .sequence([.item(1), .skip, .item(2)])
                default: return .none
                }
            },
            dependencies: Dependencies()
        )
        let local: Store<SeqState, SeqAction> = parent.scope(
            state: { (state: SeqState) in state },
            action: { (action: SeqAction) in action },
            toLocalAction: { (action: SeqAction) -> SeqAction? in action == .skip ? nil : action }
        )

        local.send(.start)

        let delivered = await waitUntil { local.state.seen.count == 3 }
        #expect(delivered, "the actions after the skipped one should still arrive")
        #expect(local.state.seen == [.start, .item(1), .item(2)])
    }

    @Test @MainActor func emptySequenceSendsNothing() async {
        let store = Store<SeqState, SeqAction>(
            initialState: SeqState(),
            reducer: { state, action, _ in
                state.seen.append(action)
                switch action {
                case .start: return .sequence([])
                case .ping: return pongEffect()
                default: return .none
                }
            },
            dependencies: Dependencies()
        )

        store.send(.start)
        // The sentinel is sent after the empty sequence; its arrival means the sequence has been handled.
        store.send(.ping)

        let delivered = await waitUntil { store.state.seen.contains(.pong) }
        #expect(delivered, "the sentinel should arrive")
        #expect(store.state.seen == [.start, .ping, .pong])
    }

    @Test @MainActor func cancellingFromTheFirstActionDropsTheLaterActions() async {
        let store = Store<SeqState, SeqAction>(
            initialState: SeqState(),
            reducer: { state, action, _ in
                state.seen.append(action)
                switch action {
                case .start:
                    return .sequence([.item(1), .item(2), .item(3)]).cancellable(id: "seq")
                case .item(1):
                    return .cancel(id: "seq")
                case .ping:
                    return pongEffect()
                default:
                    return .none
                }
            },
            dependencies: Dependencies()
        )

        store.send(.start)
        let reachedFirst = await waitUntil { store.state.seen.contains(.item(1)) }
        #expect(reachedFirst, "the first action should be sent before the cancellation")

        // The sentinel is sent after the cancelled sequence; its arrival means nothing later can follow.
        store.send(.ping)
        let sentinel = await waitUntil { store.state.seen.contains(.pong) }
        #expect(sentinel, "the sentinel should arrive")
        #expect(store.state.seen == [.start, .item(1), .ping, .pong])
    }

    @Test @MainActor func restOfIdlessSequenceArrivesWhenFirstActionAnswersWithIdlessEffect() async {
        let store = Store<SeqState, SeqAction>(
            initialState: SeqState(),
            reducer: { state, action, _ in
                state.seen.append(action)
                switch action {
                case .start:
                    return .sequence([.item(1), .item(2), .item(3)])
                case .item(1):
                    return .send(.other)
                default:
                    return .none
                }
            },
            dependencies: Dependencies()
        )

        store.send(.start)

        let delivered = await waitUntil {
            store.state.seen.contains(.item(3)) && store.state.seen.contains(.other)
        }
        #expect(delivered, "the rest of the sequence and the replacing effect should arrive")
        #expect(store.state.seen.contains(.item(2)))
        #expect(store.state.seen.contains(.item(3)))
    }

    @Test @MainActor func scopeWithoutExtractorSendsNoActionOfASequenceBack() async {
        let parent = Store<SeqState, SeqAction>(
            initialState: SeqState(),
            reducer: { state, action, _ in
                state.seen.append(action)
                switch action {
                case .start: return .sequence([.item(1), .item(2), .item(3)])
                case .ping: return pongEffect()
                default: return .none
                }
            },
            dependencies: Dependencies()
        )
        let local: Store<SeqState, SeqAction> = parent.scope(
            state: { (state: SeqState) in state },
            action: { (action: SeqAction) in action }
        )

        local.send(.start)
        // The sentinel is sent to the parent directly; its arrival shows the scoped effect has been handled.
        parent.send(.ping)

        let sentinel = await waitUntil { parent.state.seen.contains(.pong) }
        #expect(sentinel, "the sentinel should arrive")
        #expect(parent.state.seen == [.start, .ping, .pong], "no sequenced action should reach the parent")
    }

    @Test @MainActor func scopeWithoutExtractorStillRunsTheEffect() async {
        let recorder = RunRecorder()
        let parent = Store<SeqState, SeqAction>(
            initialState: SeqState(),
            reducer: { state, action, _ in
                state.seen.append(action)
                switch action {
                case .start:
                    return .task(
                        operation: { await recorder.markRan(); return 1 },
                        transform: { _ in .item(1) }
                    )
                case .ping: return pongEffect()
                default: return .none
                }
            },
            dependencies: Dependencies()
        )
        let local: Store<SeqState, SeqAction> = parent.scope(
            state: { (state: SeqState) in state },
            action: { (action: SeqAction) in action }
        )

        local.send(.start)
        parent.send(.ping)

        let sentinel = await waitUntil { parent.state.seen.contains(.pong) }
        #expect(sentinel, "the sentinel should arrive")
        let ran = await waitUntil { await recorder.ran }
        #expect(ran, "the scoped effect's operation should run")
        #expect(parent.state.seen == [.start, .ping, .pong], "the dropped action should not reach the parent")
    }

    @Test func effectRunReturnsTheFirstActionOfASequence() async {
        let first: Int? = await Effect<Int>.sequence([1, 2, 3]).run()
        #expect(first == 1)
    }

    @Test func emptySequenceEffectIsNotNoneAndRunsToNil() async {
        let effect = Effect<Int>.sequence([])
        #expect(effect.isNone == false)
        #expect(await effect.run() == nil)
    }
}
