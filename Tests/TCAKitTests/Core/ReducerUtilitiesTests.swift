//  ReducerUtilitiesTests.swift
//  tca-kit

import Testing
@testable import TCAKit

private struct RUState: Equatable {
    var log: String = ""
    var value: Int = 0
}

private enum RUAction: Equatable {
    case match
    case other
    case reply
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
@Test("forAction passes the inner effect through for a matching action")
func forActionMatchingRunsInnerEffect() async {
    let reducer: Reducer<RUState, RUAction> = ReducerUtilities.forAction(RUAction.match) { state, _, _ in
        state.value += 1
        return .send(.reply)
    }
    var state = RUState()
    let effect = reducer(&state, .match, Dependencies())
    #expect(state.value == 1)
    let result = await effect.run()
    #expect(result == .reply)
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
@Test("forAction returns an effect producing nil for a non-matching action")
func forActionNonMatchingProducesNil() async {
    let reducer: Reducer<RUState, RUAction> = ReducerUtilities.forAction(RUAction.match) { state, _, _ in
        state.value += 1
        return .send(.reply)
    }
    var state = RUState()
    let effect = reducer(&state, .other, Dependencies())
    #expect(state.value == 0)
    let result = await effect.run()
    #expect(result == nil)
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
@Test("transform returns an effect producing nil when the transform yields nil")
func transformNilProducesNilEffect() async {
    let reducer: Reducer<RUState, RUAction> = ReducerUtilities.transform(
        action: { (action: RUAction) -> Int? in action == .match ? 5 : nil },
        reducer: { (state: inout RUState, transformed: Int, _: Dependencies) -> Effect<RUAction> in
            state.value = transformed
            return .send(.reply)
        }
    )
    var state = RUState()
    let effect = reducer(&state, .other, Dependencies())
    #expect(state.value == 0)
    let result = await effect.run()
    #expect(result == nil)
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
@Test("transform passes the inner effect through when the transform yields a value")
func transformValueRunsInnerEffect() async {
    let reducer: Reducer<RUState, RUAction> = ReducerUtilities.transform(
        action: { (action: RUAction) -> Int? in action == .match ? 5 : nil },
        reducer: { (state: inout RUState, transformed: Int, _: Dependencies) -> Effect<RUAction> in
            state.value = transformed
            return .send(.reply)
        }
    )
    var state = RUState()
    let effect = reducer(&state, .match, Dependencies())
    #expect(state.value == 5)
    let result = await effect.run()
    #expect(result == .reply)
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
@Test("combine runs reducers in the order given")
func combineRunsInOrder() async {
    let first: Reducer<RUState, RUAction> = { state, _, _ in
        state.log += "A"
        state.value = state.value + 1
        return .none
    }
    let second: Reducer<RUState, RUAction> = { state, _, _ in
        state.log += "B"
        state.value = state.value * 10
        return .none
    }
    let third: Reducer<RUState, RUAction> = { state, _, _ in
        state.log += "C"
        return .none
    }
    let combined = ReducerUtilities.combine(first, second, third)
    var state = RUState()
    let effect = combined(&state, .match, Dependencies())
    // (0 + 1) * 10 = 10; reversed order would give 1
    #expect(state.log == "ABC")
    #expect(state.value == 10)
    // Run the effect to make sure it is runnable; which effect is returned is not asserted.
    _ = await effect.run()
}
