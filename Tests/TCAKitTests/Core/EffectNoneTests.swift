//  EffectNoneTests.swift
//  tca-kit

import Testing
import Foundation
@testable import TCAKit

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
@Test func testNoneIsNone() {
    #expect(Effect<CounterAction>.none.isNone)
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
@Test func testNonNoneEffectsAreNotNone() {
    #expect(!Effect<CounterAction>.send(.increment).isNone)
    #expect(!Effect<CounterAction> { nil }.isNone)
    #expect(!Effect<CounterAction>.none.cancellable(id: "a").isNone)
    #expect(!Effect<CounterAction>.cancel(id: "a").isNone)
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
@Test func testNoneEquality() {
    #expect(Effect<CounterAction>.none == Effect<CounterAction>.none)
    #expect(Effect<CounterAction>.send(.increment) != Effect<CounterAction>.none)
    #expect(Effect<CounterAction>.send(.increment) != Effect<CounterAction>.send(.increment))
    #expect(Effect<CounterAction>.none.cancellable(id: "a") != Effect<CounterAction>.none)
}
