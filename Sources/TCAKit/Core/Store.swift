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
    ///
    /// Each new value is also sent to `stateFeed` from this `didSet`, after it is stored.
    @Published public private(set) var state: State {
        didSet { stateFeed.send(.state(state)) }
    }

    /// The reducer function that handles actions and updates state
    private let reducer: Reducer<State, Action>

    /// The dependencies available to the reducer
    private let dependencies: Dependencies

    /// The unfinished effects that have no cancellation id, oldest first. All but the last
    /// were cancelled when the next one started, but may still produce an action.
    var effectBoxes: [TaskBox] = []

    /// In-flight effects keyed by cancellation id
    var inflightTasksByID: [AnyHashable: TaskBox] = [:]

    /// Set by `TestStore`. When true, an action an effect produces is appended to `heldActions`
    /// instead of being sent, so it is applied only when `takeHeldAction` takes it.
    var holdsEffectActions = false

    /// Actions produced by effects while `holdsEffectActions` is set, in order of arrival and not yet taken
    var heldActions: [HeldEffectAction<Action>] = []

    /// The number of started effects that have not ended, tracked or not
    var runningEffectCount = 0

    /// Callers of `takeHeldAction` that are waiting for the held actions to change, oldest first
    var arrivalWaiters: [ArrivalWaiter] = []

    /// The observation of the parent store's state, kept by the scoped store that it updates.
    /// Deallocating the scoped store cancels it.
    private var parentObservation: AnyCancellable?

    /// The state after each change, and the release of the store. It replays the current event to a
    /// new subscriber, from any thread. `state` sends each new value from its `didSet`, once it is stored, so a
    /// subscription that starts during a `@Published` willSet still gets the change. `deinit` sends
    /// `.released`, since `@Published` does not complete when its object goes away. It does not refer
    /// to the store, so subscribers that keep it do not keep the store alive.
    let stateFeed: StateFeed<State>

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
        self.stateFeed = StateFeed(.state(initialState))
        self.reducer = reducer
        self.dependencies = dependencies
    }

    /// Sends an action to the store for processing
    ///
    /// The action is run through the reducer immediately, then the returned effect is started.
    /// A combined effect (see `ReducerUtilities.combine`) is handled as if each of its effects
    /// were returned alone, in the order they were combined. Effects are managed as follows:
    /// - A `.none` effect starts nothing and leaves every running effect alone.
    /// - Any other effect without a cancellation id shares a single slot: it cancels the
    ///   previous effect that has no cancellation id before it starts. That asks the previous
    ///   operation to stop; if it produces actions anyway, they are still sent. The effects
    ///   without an id from one combined effect start together and take the slot together.
    /// - An effect with a cancellation id is tracked under that id, independently of
    ///   the id-less slot and of other ids. If `cancelInFlight` is true, any in-flight
    ///   effect with the same id is cancelled before the new one starts; otherwise the
    ///   new effect replaces the tracking entry and the older task keeps running untracked.
    ///   A combined effect with an id is one unit under that id.
    ///   Effects with the same id from one combined effect are also one unit: they do not
    ///   cancel each other, and cancelling the id stops all of them.
    /// - A cancellation request effect cancels the in-flight effect with its id and
    ///   starts nothing new.
    ///
    /// Actions that are ready when an effect starts (`Effect.send(_:)` and `Effect.sequence(_:)`)
    /// are sent in the order the effects were started. The order in which other effects send
    /// their actions depends on how long they run.
    ///
    /// The parts of a combined effect run concurrently, so one that never ends does not hold up
    /// another. An effect can produce several actions (see `Effect.sequence(_:)`). They are sent
    /// back to the store one at a time, in order, each going through the reducer before the next
    /// is sent. If the effect has a cancellation id and is cancelled, whether by the store or by
    /// the reducer handling one of its earlier actions, the actions not yet sent are dropped. Until
    /// its last action is sent, such an effect stays tracked under its id. An effect without a
    /// cancellation id still sends all its actions, even when it is cancelled by the next id-less
    /// effect.
    ///
    /// A running effect keeps the store alive until it ends, so its actions are still sent after the
    /// caller drops its last reference to the store. An effect that has not begun to run by then never
    /// runs: one started in the same main-actor turn, or the next one of a chain in which each effect's
    /// action starts another, such as a poll. So such a chain ends soon after its store is released,
    /// unless other effects of the store that are still running keep it alive when the next one is due.
    /// Give a chain that runs beside others a cancellation id, and cancel it.
    ///
    /// While `holdsEffectActions` is set (by `TestStore`), an action an effect produces is held
    /// instead of sent, and it is applied only when `takeHeldAction` takes it. An effect with an
    /// id stays tracked until its held actions are taken, and cancelling its id drops them.
    ///
    /// - Parameter action: The action to send
    @MainActor
    public func send(_ action: Action) {
        let effect = reducer(&state, action, dependencies)
        for unit in effect.storeUnits() {
            startUnit(unit)
        }
    }

    /// Creates a scoped store that only sees a portion of the parent state and actions
    ///
    /// This variant has no way to map parent actions back to local actions, so every
    /// action of the parent effect is dropped: every effect of it still runs, concurrently
    /// if it is a combined effect, but nothing is fed back into the scoped store.
    /// Cancellation metadata is also not carried over.
    /// Use `scope(state:action:toLocalAction:)` to localize effect output.
    ///
    /// The scoped store keeps its parent alive, because its reducer needs the parent to handle
    /// actions. The observation of parent state does not keep either store alive: it holds both
    /// weakly and ends when the scoped store is deallocated.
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
                    await effect.deliver { _ in }
                    return nil
                }
            },
            dependencies: dependencies
        )

        observeState(of: localStore, toLocalState: toLocalState)
        return localStore
    }

    /// Creates a scoped store that maps parent effects back into local actions using an extractor
    ///
    /// Each action of the parent effect is passed through `toLocalAction` in order; if it
    /// returns nil, only that action is dropped and the others are still sent. The effect's
    /// structure is kept, so a combined effect's parts still run concurrently. `toLocalAction` runs
    /// on the main actor, one action at a time, so it may use main-actor state even when parts emit
    /// together. Each effect's cancellation id, `cancelInFlight` flag and cancellation-request status
    /// are preserved.
    ///
    /// The scoped store keeps its parent alive, because its reducer needs the parent to handle
    /// actions. The observation of parent state does not keep either store alive: it holds both
    /// weakly and ends when the scoped store is deallocated.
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

                // Map each parent action in order, keeping the effect's structure and metadata
                return parentEffect.mapActions(toLocalAction)
            },
            dependencies: dependencies
        )

        observeState(of: localStore, toLocalState: toLocalState)
        return localStore
    }

    /// Keeps `localStore.state` in step with this store's state, without keeping either store alive.
    ///
    /// The subscription is stored on `localStore`, so deallocating it ends the observation. It holds
    /// both stores weakly, and nothing waits on this store's state once the observation ends.
    /// `@Published` delivers the new value in `willSet`, while `state` still holds the old one, and
    /// possibly during a `send` on `localStore`. So each delivery, including the initial one made
    /// when the subscription starts (which can be inside a change of this store's state), schedules
    /// a main-actor task that reads this store's current state when it runs. Each such task copies
    /// the newest state, so a task never writes an older state than one already applied.
    private func observeState<LocalState, LocalAction>(
        of localStore: Store<LocalState, LocalAction>,
        toLocalState: @escaping (State) -> LocalState
    ) {
        localStore.parentObservation = $state
            .sink { [weak self, weak localStore] _ in
                Task { @MainActor [weak self, weak localStore] in
                    guard let self, let localStore else { return }
                    localStore.state = toLocalState(self.state)
                }
            }
    }

    deinit {
        effectBoxes.forEach { $0.cancelAll() }
        inflightTasksByID.values.forEach { $0.cancelAll() }
        stateFeed.send(.released)
    }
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
