//  EffectOrderTests.swift
//  tca-kit

import Foundation
import Testing
@testable import TCAKit

/// Actions that are ready when their effect starts reach the reducer in the order the effects started.
/// The order used to depend on a race, so each test repeats its case often enough to lose it.
@Suite struct EffectOrderTests {
    enum OrderAction: Equatable {
        case tap(Int)
        case delivered(Int)
    }

    /// Sends two taps in one main-actor turn, `runs` times, and returns the distinct results.
    @MainActor
    private func results(
        runs: Int = 400,
        count: Int,
        scoped: Bool = false,
        _ makeEffect: @escaping (Int) -> Effect<OrderAction>
    ) async -> Set<[Int]> {
        var results: Set<[Int]> = []
        for _ in 0..<runs {
            let parent = Store<[Int], OrderAction>(
                initialState: [],
                reducer: { state, action, _ in
                    switch action {
                    case .tap(let number):
                        return makeEffect(number)
                    case .delivered(let number):
                        state.append(number)
                        return .none
                    }
                },
                dependencies: .test
            )
            let store = scoped
                ? parent.scope(state: { $0 }, action: { $0 }, toLocalAction: { $0 })
                : parent
            store.send(.tap(1))
            store.send(.tap(2))
            let deadline = Date().addingTimeInterval(5)
            while parent.state.count < count, Date() < deadline { await Task.yield() }
            results.insert(parent.state)
        }
        return results
    }

    @Test @MainActor func backToBackSendsArriveInOrder() async {
        #expect(await results(count: 2) { .send(.delivered($0)) } == [[1, 2]])
    }

    @Test @MainActor func backToBackSequencesArriveInOrder() async {
        let results = await results(count: 4) { .sequence([.delivered($0 * 10), .delivered($0 * 10 + 1)]) }
        #expect(results == [[10, 11, 20, 21]])
    }

    @Test @MainActor func backToBackSendsWithDifferentIDsArriveInOrder() async {
        #expect(await results(count: 2) { .send(.delivered($0)).cancellable(id: $0) } == [[1, 2]])
    }

    @Test @MainActor func backToBackSendsThroughAScopedStoreArriveInOrder() async {
        #expect(await results(count: 2, scoped: true) { .send(.delivered($0)) } == [[1, 2]])
    }

    @Test @MainActor func partsOfACombinedEffectArriveInOrder() async {
        let results = await results(count: 4) { number in
            .combined([.send(.delivered(number * 10)), .send(.delivered(number * 10 + 1))])
        }
        #expect(results == [[10, 11, 20, 21]])
    }

    @Test @MainActor func aReadyActionIsNotSentAfterItsIDIsCancelledInTheSameTurn() async {
        let store = Store<[Int], OrderAction>(
            initialState: [],
            reducer: { state, action, _ in
                switch action {
                case .tap(1): return .sequence([.delivered(1), .delivered(2)]).cancellable(id: "work")
                case .tap: return .cancel(id: "work")
                case .delivered(let number): state.append(number); return .none
                }
            },
            dependencies: .test
        )
        store.send(.tap(1))
        store.send(.tap(2))

        let deadline = Date().addingTimeInterval(5)
        while store.runningEffectCount > 0, Date() < deadline { await Task.yield() }
        #expect(store.runningEffectCount == 0)
        #expect(store.state.isEmpty)
    }
}
