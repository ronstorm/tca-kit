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
    /// Runs the operation of a single effect and passes each action it produces, in order,
    /// to the closure it is given. A combined effect has no operation of its own.
    private let operation: (@escaping (Action) async -> Void) async -> Void

    /// The effects a combined effect runs concurrently, in the order they were combined.
    /// Empty for a single effect.
    let parts: [Effect<Action>]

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
        self.operation = { emit in
            if let action = await operation() {
                await emit(action)
            }
        }
        self.parts = []
        self.cancellationId = nil
        self.cancelInFlight = false
        self.isCancellationRequest = false
        self.isNoneMarker = false
    }

    /// Executes the whole effect and returns one action, or nil if it produces none.
    ///
    /// For an effect built with `sequence(_:)`, the first action is returned. For a combined
    /// effect (see `ReducerUtilities.combine`), every part runs until it finishes, and the
    /// result is the first action of the first part, in the order they were combined, that
    /// produces an action. The other actions are not returned by any method.
    /// `Store.send` sends every action of the effect.
    ///
    /// - Returns: The action described above, or nil if no part produces one
    public func run() async -> Action? {
        await collectAll().first
    }

    // MARK: - Internal helpers (for Store integration)

    /// Executes the whole effect and returns every action it produces. A combined effect's
    /// parts run concurrently, and their actions are returned grouped by part, in order.
    func collectAll() async -> [Action] {
        if !parts.isEmpty {
            var results = [[Action]](repeating: [], count: parts.count)
            await withTaskGroup(of: (Int, [Action]).self) { group in
                for (index, part) in parts.enumerated() {
                    group.addTask {
                        let actions = await part.collectAll()
                        return (index, actions)
                    }
                }
                for await (index, actions) in group {
                    results[index] = actions
                }
            }
            return results.flatMap { $0 }
        }
        var collected: [Action] = []
        await operation { collected.append($0) }
        return collected
    }

    /// Runs the whole effect, passing each action to `emit` as soon as it is produced.
    /// The parts of a combined effect run concurrently; each part's actions arrive in order.
    func deliver(_ emit: @escaping (Action) async -> Void) async {
        if parts.isEmpty {
            await operation(emit)
            return
        }
        await withTaskGroup(of: Void.self) { group in
            for part in parts {
                group.addTask {
                    await part.deliver(emit)
                }
            }
        }
    }

    /// Creates a copy of this effect whose actions go through `transform`, dropping those mapped to nil.
    /// The structure and the cancellation metadata of the effect are kept. `transform` runs on the
    /// main actor, one action at a time, so it may read and write main-actor state, even when the
    /// parts of a combined effect emit at the same time.
    func mapActions<LocalAction>(_ transform: @escaping (Action) -> LocalAction?) -> Effect<LocalAction> {
        if !parts.isEmpty {
            return Effect<LocalAction>(
                operation: { _ in },
                parts: parts.map { $0.mapActions(transform) },
                cancellationId: cancellationId,
                cancelInFlight: cancelInFlight,
                isCancellationRequest: isCancellationRequest,
                isNoneMarker: false
            )
        }
        return Effect<LocalAction>(
            operation: { emit in
                await self.operation { action in
                    let local = await MainActor.run { transform(action) }
                    if let local = local {
                        await emit(local)
                    }
                }
            },
            parts: [],
            cancellationId: cancellationId,
            cancelInFlight: cancelInFlight,
            isCancellationRequest: isCancellationRequest,
            isNoneMarker: isNoneMarker
        )
    }

    /// The units the Store starts or applies, in order. Effects without an id that come from
    /// one combined effect are merged into one unit, so they take the single id-less slot together.
    /// A combined effect with an id is one unit. `.none` gives no units.
    func storeUnits() -> [Effect<Action>] {
        if isNone { return [] }
        if parts.isEmpty || cancellationId != nil { return [self] }

        var units: [Effect<Action>] = []
        var slotIndex: Int?
        var slotParts: [Effect<Action>] = []
        for part in parts {
            for unit in part.storeUnits() {
                if unit.cancellationId == nil {
                    if slotIndex == nil {
                        slotIndex = units.count
                        units.append(Effect.none)
                    }
                    slotParts.append(unit)
                } else {
                    units.append(unit)
                }
            }
        }
        if let index = slotIndex {
            units[index] = Effect(operation: { _ in }, parts: slotParts)
        }
        return units
    }

    /// Combines effects into one. `.none` effects are left out. With no effects left the result is
    /// `.none`, and with exactly one it is that effect itself.
    static func combined(_ effects: [Effect<Action>]) -> Effect<Action> {
        let live = effects.filter { !$0.isNone }
        if live.count < 2 {
            return live.first ?? Effect.none
        }
        return Effect(operation: { _ in }, parts: live)
    }
}

// MARK: - Effect Builders

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
extension Effect {
    /// Creates an effect that sends no action (useful for fire-and-forget operations)
    public static var none: Effect {
        Effect(
            operation: { _ in },
            parts: [],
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
            operation: { emit in
                for action in actions {
                    await emit(action)
                }
            },
            parts: [],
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
    /// For a combined effect, the id and `cancelInFlight` apply to all of it as one unit: every
    /// part gets this id in place of its own, and the parts do not cancel or untrack each other.
    /// Cancelling the id stops all of them. A cancellation request inside it becomes a plain effect.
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
        operation: @escaping (@escaping (Action) async -> Void) async -> Void,
        parts: [Effect<Action>],
        cancellationId: AnyHashable? = nil,
        cancelInFlight: Bool = false,
        isCancellationRequest: Bool = false,
        isNoneMarker: Bool = false
    ) {
        self.operation = operation
        self.parts = parts
        self.cancellationId = cancellationId
        self.cancelInFlight = cancelInFlight
        self.isCancellationRequest = isCancellationRequest
        self.isNoneMarker = isNoneMarker
    }

    /// Attaches cancellation metadata to an effect. For a combined effect, the id is attached to every part too.
    func attachCancellation(id: AnyHashable, cancelInFlight: Bool) -> Effect {
        Effect(
            operation: operation,
            parts: parts.map { $0.attachCancellation(id: id, cancelInFlight: cancelInFlight) },
            cancellationId: id,
            cancelInFlight: cancelInFlight,
            isCancellationRequest: false,
            isNoneMarker: false
        )
    }

    /// Converts this effect into a cancellation request for the given id.
    func asCancellationRequest(id: AnyHashable) -> Effect {
        Effect(
            operation: operation,
            parts: parts,
            cancellationId: id,
            cancelInFlight: true,
            isCancellationRequest: true,
            isNoneMarker: false
        )
    }
}
