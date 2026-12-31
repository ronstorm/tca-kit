//  Effect.swift
//  tca-kit
//
//  Created by Amit Sen on 2024-12-19.
//  © 2024 Coding With Amit. All rights reserved.

import Foundation

// MARK: - Effect Equatable Conformance

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
extension Effect: Equatable where Action: Equatable {
    public static func == (lhs: Effect<Action>, rhs: Effect<Action>) -> Bool {
        // Effects are equal only when both are `.none`, because the
        // underlying operations can't be compared.
        return lhs.isNone && rhs.isNone
    }
}

// MARK: - Effect None Check

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
extension Effect {
    /// Whether this effect is `Effect.none`.
    ///
    /// `false` for an effect built any other way, even one that sends no action,
    /// and for `.none` once `cancellable(id:cancelInFlight:)` is applied to it.
    public var isNone: Bool {
        return isNoneMarker
    }
}

/// Represents a side effect that can be performed asynchronously
///
/// Effects are used to handle side effects like network requests, timers,
/// and other asynchronous operations in a testable way.
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
public struct Effect<Action> {
    /// The underlying async operation that produces the actions, in the order they are sent.
    /// An effect built from a single action or operation produces at most one element.
    private let operation: () async -> [Action]

    // MARK: Cancellation metadata

    /// Optional identifier used by the Store to manage cancellation of in-flight effects
    /// If set, the Store may cancel an existing task with the same identifier before starting this one
    let cancellationId: AnyHashable?

    /// Whether a previous in-flight effect with the same `cancellationId` should be cancelled
    /// before starting this effect
    let cancelInFlight: Bool

    /// If true, this effect represents a cancellation request for the provided `cancellationId`
    /// The Store will cancel the task (if any) and not run this effect's operation
    let isCancellationRequest: Bool

    /// Internal marker set only by `Effect.none`
    let isNoneMarker: Bool

    /// Creates a new effect from an async operation
    ///
    /// - Parameter operation: An async closure that returns an optional action
    public init(_ operation: @escaping () async -> Action?) {
        self.operation = {
            if let action = await operation() {
                return [action]
            }
            return []
        }
        self.cancellationId = nil
        self.cancelInFlight = false
        self.isCancellationRequest = false
        self.isNoneMarker = false
    }

    /// Executes the whole effect and returns its first action.
    ///
    /// For an effect built with `sequence(_:)`, only the first action is returned here, and
    /// the others are not returned by any method. `Store.send` sends every action of the effect.
    ///
    /// - Returns: The first action produced by the effect, or nil if it produces none
    public func run() async -> Action? {
        await operation().first
    }

    /// Executes the whole effect and returns every action it produces, in order.
    ///
    /// - Returns: All actions produced by the effect, in the order they should be sent
    func runAll() async -> [Action] {
        await operation()
    }
}

// MARK: - Effect Builders

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
extension Effect {
    /// Creates an effect that sends no action (useful for fire-and-forget operations)
    public static var none: Effect {
        Effect(
            operation: { [] },
            cancellationId: nil,
            cancelInFlight: false,
            isCancellationRequest: false,
            isNoneMarker: true
        )
    }

    /// Creates an effect that immediately sends a single action
    ///
    /// - Parameter action: The action to send
    /// - Returns: An effect that sends the specified action
    public static func send(_ action: Action) -> Effect {
        Effect { action }
    }

    /// Creates an effect that sends every action of the array, one after another, in array order.
    ///
    /// The store sends each action through the reducer before the next one is sent. If the
    /// effect is cancelled by its cancellation id (see `cancellable(id:cancelInFlight:)`), the
    /// actions not yet sent are dropped. An effect without an id keeps sending all its actions
    /// even when the next effect without an id replaces it. If the array is empty, no action
    /// is sent. `run()` returns only the first action.
    ///
    /// - Parameter actions: The actions to send, in order
    /// - Returns: An effect that sends each action of the array, or nothing if the array is empty
    public static func sequence(_ actions: [Action]) -> Effect {
        Effect(
            operation: { actions },
            cancellationId: nil,
            cancelInFlight: false,
            isCancellationRequest: false,
            isNoneMarker: false
        )
    }

    /// Creates an effect that runs a throwing async operation and maps the result to an action
    ///
    /// If the operation throws, the error is swallowed and the effect sends no action (nil).
    /// Errors are not reported or mapped to an action.
    ///
    /// - Parameters:
    ///   - operation: The throwing async operation to run
    ///   - transform: A closure that transforms the result into an action
    /// - Returns: An effect that sends the transformed action, or nothing if the operation throws
    public static func task<T>(
        operation: @escaping () async throws -> T,
        transform: @escaping (T) -> Action
    ) -> Effect {
        Effect {
            do {
                let result = try await operation()
                return transform(result)
            } catch {
                // Errors are discarded and turned into nil (no action).
                return nil
            }
        }
    }

    /// Creates an effect that runs an async operation and maps the result to an action
    ///
    /// - Parameters:
    ///   - operation: The async operation to run
    ///   - transform: A closure that transforms the result into an action
    /// - Returns: An effect that runs the operation and sends the transformed action
    public static func task<T>(
        operation: @escaping () async -> T,
        transform: @escaping (T) -> Action
    ) -> Effect {
        Effect {
            let result = await operation()
            return transform(result)
        }
    }

    // MARK: - Cancellation helpers

    /// Marks this effect as cancellable by the given identifier.
    /// If `cancelInFlight` is true, the store will cancel any in-flight effect with the same id
    /// before starting this one.
    ///
    /// Example:
    /// ```swift
    /// // Restart a search, cancelling any earlier one with the same id:
    /// return .task(operation: { await search(query) }, transform: Action.results)
    ///     .cancellable(id: "search", cancelInFlight: true)
    ///
    /// // Later, cancel whatever is running under that id:
    /// return .cancel(id: "search")
    /// ```
    ///
    /// - Parameters:
    ///   - id: A hashable identifier for this effect.
    ///   - cancelInFlight: Whether to cancel an in-flight effect with the same id.
    /// - Returns: A new effect carrying the cancellation metadata.
    public func cancellable(id: AnyHashable, cancelInFlight: Bool = false) -> Effect {
        attachCancellation(id: id, cancelInFlight: cancelInFlight)
    }

    /// Creates an effect that represents a cancellation request for an in-flight effect with the given identifier.
    /// - Parameter id: The identifier of the effect to cancel.
    /// - Returns: An effect that will instruct the store to cancel the in-flight effect.
    public static func cancel(id: AnyHashable) -> Effect {
        var effect = Effect { nil }
        effect = effect.asCancellationRequest(id: id)
        return effect
    }
}

// MARK: - Internal helpers (for Store integration)

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
extension Effect {
    /// Internal initializer for attaching cancellation metadata.
    /// Not public API; used by the Store.
    init(
        operation: @escaping () async -> [Action],
        cancellationId: AnyHashable?,
        cancelInFlight: Bool,
        isCancellationRequest: Bool,
        isNoneMarker: Bool
    ) {
        self.operation = operation
        self.cancellationId = cancellationId
        self.cancelInFlight = cancelInFlight
        self.isCancellationRequest = isCancellationRequest
        self.isNoneMarker = isNoneMarker
    }

    /// Attaches cancellation metadata to an effect.
    func attachCancellation(id: AnyHashable, cancelInFlight: Bool) -> Effect {
        Effect(
            operation: self.operation,
            cancellationId: id,
            cancelInFlight: cancelInFlight,
            isCancellationRequest: false,
            isNoneMarker: false
        )
    }

    /// Converts this effect into a cancellation request for the given id.
    func asCancellationRequest(id: AnyHashable) -> Effect {
        Effect(
            operation: self.operation,
            cancellationId: id,
            cancelInFlight: true,
            isCancellationRequest: true,
            isNoneMarker: false
        )
    }
}
