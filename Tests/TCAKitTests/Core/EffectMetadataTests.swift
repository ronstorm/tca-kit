//  EffectMetadataTests.swift
//  tca-kit

import Testing
import Foundation
@testable import TCAKit

// MARK: - Effect cancellation metadata and builders

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
@Test func initHasNoCancellationMetadata() async {
    let effect = Effect<Int> { 1 }
    #expect(effect.cancellationId == nil)
    #expect(effect.cancelInFlight == false)
    #expect(effect.isCancellationRequest == false)
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
@Test func cancellableDefaultsCancelInFlightToFalseAndKeepsOperation() async {
    let effect = Effect<Int> { 42 }.cancellable(id: "id")
    #expect(effect.cancellationId == AnyHashable("id"))
    #expect(effect.cancelInFlight == false)
    #expect(effect.isCancellationRequest == false)
    #expect(await effect.run() == 42)
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
@Test func cancellableCancelInFlightSetsBothFields() async {
    let effect = Effect<Int> { 7 }.cancellable(id: 5, cancelInFlight: true)
    #expect(effect.cancellationId == AnyHashable(5))
    #expect(effect.cancelInFlight == true)
    #expect(effect.isCancellationRequest == false)
    #expect(await effect.run() == 7)
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
@Test func cancelProducesNilWhenRun() async {
    let effect = Effect<Int>.cancel(id: "id")
    #expect(effect.cancellationId == AnyHashable("id"))
    #expect(effect.isCancellationRequest == true)
    #expect(await effect.run() == nil)
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
@Test func nonThrowingTaskPassesOperationValueToTransform() async {
    let effect = Effect<String>.task(
        operation: { () async -> Int in 21 },
        transform: { "value:\($0 * 2)" }
    )
    #expect(await effect.run() == "value:42")
}
