//  Store.swift
//  tca-kit
//
//  Created by Amit Sen on 2024-12-19.
//  © 2024 Coding With Amit. All rights reserved.

import Foundation
import Combine

/// A store that manages state and handles actions using a reducer
///
/// The Store is the central component of the TCA architecture. It holds the current state,
/// processes actions through a reducer, and publishes state changes for UI observation.
///
/// - State: The type of state managed by this store
/// - Action: The type of actions this store can handle
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
@MainActor
public final class Store<State, Action>: ObservableObject {
    /// The current state of the store
    @Published public private(set) var state: State

    /// The reducer function that handles actions and updates state
    private let reducer: Reducer<State, Action>

    /// The dependencies available to the reducer
    private let dependencies: Dependencies

    /// The unfinished effects that have no cancellation id, oldest first. All but the last
    /// were cancelled when the next one started, but may still produce an action.
    private var effectBoxes: [TaskBox] = []

    /// In-flight tasks keyed by cancellation id
    private var inflightTasksByID: [AnyHashable: Task<Void, Never>] = [:]

    /// Creates a new store with initial state and a reducer
    ///
    /// - Parameters:
    ///   - initialState: The initial state of the store
    ///   - reducer: The reducer function that handles actions
    ///   - dependencies: The dependencies available to the reducer
    public init(
        initialState: State,
        reducer: @escaping Reducer<State, Action>,
        dependencies: Dependencies
    ) {
        self.state = initialState
        self.reducer = reducer
        self.dependencies = dependencies
    }

    /// Sends an action to the store for processing
    ///
    /// The action is run through the reducer immediately, then the returned effect is started.
    /// Effects are managed as follows:
    /// - A `.none` effect starts nothing and leaves every running effect alone.
    /// - Any other effect without a cancellation id shares a single slot: it cancels the
    ///   previous effect that has no cancellation id before it starts. That asks the previous
    ///   operation to stop; if it produces actions anyway, they are still sent.
    /// - An effect with a cancellation id is tracked under that id, independently of
    ///   the id-less slot and of other ids. If `cancelInFlight` is true, any in-flight
    ///   effect with the same id is cancelled before the new one starts; otherwise the
    ///   new effect replaces the tracking entry and the older task keeps running untracked.
    /// - A cancellation request effect cancels the in-flight effect with its id and
    ///   starts nothing new.
    ///
    /// An effect can produce several actions (see `Effect.sequence(_:)`). They are sent back to
    /// the store one at a time, in order, each going through the reducer before the next is sent.
    /// If the effect has a cancellation id and is cancelled, whether by the store or by the reducer
    /// handling one of its earlier actions, the actions not yet sent are dropped. Until its last
    /// action is sent, such an effect stays tracked under its id. An effect without a cancellation
    /// id still sends all its actions, even when it is cancelled by the next id-less effect.
    /// After `discardEffectsWithoutID()`, no further action of a discarded effect is sent.
    ///
    /// - Parameter action: The action to send
    @MainActor
    public func send(_ action: Action) {
        let effect = reducer(&state, action, dependencies)

        // Handle cancellation request effects
        if effect.isCancellationRequest, let id = effect.cancellationId {
            inflightTasksByID[id]?.cancel()
            inflightTasksByID[id] = nil
            return
        }

        // If the effect is associated with a cancellation id and requires cancelling in-flight
        if let id = effect.cancellationId, effect.cancelInFlight {
            inflightTasksByID[id]?.cancel()
            inflightTasksByID[id] = nil
        }

        // A .none effect leaves any running effect alone and starts no task
        if effect.isNone {
            return
        }

        // Cancel previous single task behavior when no cancellation id is provided
        if effect.cancellationId == nil {
            effectBoxes.last?.task?.cancel()
        }

        // Run the new effect
        // The task's own handle, so it can tell whether its action is still wanted
        // and whether the dictionary entry still belongs to it.
        let box = TaskBox()
        let task = Task { [weak self] in
            guard let self = self else { return }

            let actions = await effect.runAll()

            for action in actions {
                // Checked before each action, because the reducer may have cancelled this id while
                // handling an earlier one. Only a cancellation by id drops the rest. An effect
                // without an id is also cancelled by the next one, and its actions must still arrive.
                let cancelledByID = effect.cancellationId != nil && Task.isCancelled
                if cancelledByID || box.isDiscarded { break }

                // The task is on the main actor here, so nothing can cancel it between the
                // check and the send.
                self.send(action)
            }

            self.effectBoxes.removeAll { $0 === box }

            // Cleanup when finished, only if the entry is still this task
            if let id = effect.cancellationId, let mine = box.task,
               self.inflightTasksByID[id] == mine {
                self.inflightTasksByID[id] = nil
            }
        }
        box.task = task

        if let id = effect.cancellationId {
            inflightTasksByID[id] = task
        } else {
            effectBoxes.append(box)
        }
    }

    /// Cancels every unfinished effect that has no cancellation id and drops its action, even
    /// if its operation ignores the cancellation. For `TestStore`, which sends those actions itself.
    func discardEffectsWithoutID() {
        for box in effectBoxes {
            box.task?.cancel()
            box.isDiscarded = true
        }
        effectBoxes = []
    }

    /// Creates a scoped store that only sees a portion of the parent state and actions
    ///
    /// This variant has no way to map parent actions back to local actions, so every
    /// action of the parent effect is dropped: the whole effect still runs, but nothing
    /// is fed back into the scoped store. Cancellation metadata is also not carried over.
    /// Use `scope(state:action:toLocalAction:)` to localize effect output.
    ///
    /// - Parameters:
    ///   - toLocalState: A function that extracts local state from parent state
    ///   - fromLocalAction: A function that embeds local actions into parent actions
    /// - Returns: A new store scoped to the local state and actions
    public func scope<LocalState, LocalAction>(
        state toLocalState: @escaping (State) -> LocalState,
        action fromLocalAction: @escaping (LocalAction) -> Action
    ) -> Store<LocalState, LocalAction> {
        let localStore = Store<LocalState, LocalAction>(
            initialState: toLocalState(state),
            reducer: { localState, localAction, dependencies in
                // Update the parent state with the local state changes
                let parentAction = fromLocalAction(localAction)
                let effect = self.reducer(&self.state, parentAction, dependencies)

                // Update the local state to match the parent state
                localState = toLocalState(self.state)

                // Stay .none, so that it leaves the local store's running effect alone
                if effect.isNone { return .none }

                // Transform the effect to work with local actions
                return Effect<LocalAction> {
                    // Without an extractor, we drop every parent action; the whole effect still runs
                    _ = await effect.runAll()
                    return nil
                }
            },
            dependencies: dependencies
        )

        // Observe parent state changes and update local state
        Task { [weak self, weak localStore] in
            guard let self = self, let localStore = localStore else { return }

            for await _ in self.$state.values {
                await MainActor.run {
                    localStore.state = toLocalState(self.state)
                }
            }
        }

        return localStore
    }

    /// Creates a scoped store that maps parent effects back into local actions using an extractor
    ///
    /// Each action of the parent effect is passed through `toLocalAction` in order; if it
    /// returns nil, only that action is dropped and the others are still sent. The effect's
    /// cancellation id, `cancelInFlight` flag and cancellation-request status are preserved.
    ///
    /// - Parameters:
    ///   - toLocalState: Extracts local state from parent state
    ///   - fromLocalAction: Embeds local actions into parent actions
    ///   - toLocalAction: Extracts local actions from parent actions (used to localize effect outputs)
    /// - Returns: A new store scoped to the local state and actions with effect localization
    public func scope<LocalState, LocalAction>(
        state toLocalState: @escaping (State) -> LocalState,
        action fromLocalAction: @escaping (LocalAction) -> Action,
        toLocalAction: @escaping (Action) -> LocalAction?
    ) -> Store<LocalState, LocalAction> {
        let localStore = Store<LocalState, LocalAction>(
            initialState: toLocalState(state),
            reducer: { localState, localAction, dependencies in
                let parentAction = fromLocalAction(localAction)
                let parentEffect = self.reducer(&self.state, parentAction, dependencies)

                // Sync local state with parent
                localState = toLocalState(self.state)

                // Stay .none, so that it leaves the local store's running effect alone
                if parentEffect.isNone { return .none }

                // Map parent effect's output back to a local action while preserving cancellation metadata
                return Effect<LocalAction>(
                    operation: {
                        // Map each parent action in order; a nil mapping drops only that action
                        let nextParents = await parentEffect.runAll()
                        return nextParents.compactMap(toLocalAction)
                    },
                    cancellationId: parentEffect.cancellationId,
                    cancelInFlight: parentEffect.cancelInFlight,
                    isCancellationRequest: parentEffect.isCancellationRequest,
                    isNoneMarker: false
                )
            },
            dependencies: dependencies
        )

        // Observe parent state changes and update local state
        Task { [weak self, weak localStore] in
            guard let self = self, let localStore = localStore else { return }

            for await _ in self.$state.values {
                await MainActor.run {
                    localStore.state = toLocalState(self.state)
                }
            }
        }

        return localStore
    }

    deinit {
        effectBoxes.forEach { $0.task?.cancel() }
        inflightTasksByID.values.forEach { $0.cancel() }
    }
}

/// Holds a reference to a task so the task body can refer to itself.
private final class TaskBox {
    var task: Task<Void, Never>?
    /// The task's action must not be sent, whether or not its operation stops.
    var isDiscarded = false
}

// MARK: - Store Utilities

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
extension Store {
    /// Creates a store with a simple reducer that only updates state
    ///
    /// - Parameters:
    ///   - initialState: The initial state
    ///   - reduce: A closure that updates state based on actions
    ///   - dependencies: The dependencies available to the reducer
    /// - Returns: A store with the specified reducer
    public static func simple(
        initialState: State,
        reduce: @escaping (inout State, Action) -> Void,
        dependencies: Dependencies
    ) -> Store<State, Action> {
        return Store(
            initialState: initialState,
            reducer: { state, action, _ in
                reduce(&state, action)
                return .none
            },
            dependencies: dependencies
        )
    }
}
