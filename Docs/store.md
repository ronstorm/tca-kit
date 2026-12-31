# Store

The Store is the central component of TCAKit. It manages your app's state and processes actions through reducers.

## Overview

The Store:
- Holds the current state
- Processes actions through reducers
- Publishes state changes for SwiftUI observation
- Manages effects and their lifecycle

## Creating a Store

```swift
let dependencies = Dependencies()
let store = Store(
    initialState: AppState(),
    reducer: appReducer,
    dependencies: dependencies
)
```

## Store Properties

### State
The current state of your app:

```swift
let currentCount = store.state.count
```

### Sending Actions
Send actions to update state:

```swift
store.send(.increment)
store.send(.loadData)
```

## SwiftUI Integration

### WithStore
Use `WithStore` to access the store in SwiftUI:

```swift
struct MyView: View {
    @ObservedObject var store: Store<AppState, AppAction>
    
    var body: some View {
        WithStore(store) { store in
            VStack {
                Text("Count: \(store.state.count)")
                Button("Increment") {
                    store.send(.increment)
                }
            }
        }
    }
}
```

### App-Level Store
Use `@StateObject` for app-level store management:

```swift
@main
struct MyApp: App {
    @StateObject private var store: Store<AppState, AppAction>
    
    init() {
        let dependencies = Dependencies()
        self._store = StateObject(wrappedValue: Store(
            initialState: AppState(),
            reducer: appReducer,
            dependencies: dependencies
        ))
    }
    
    var body: some Scene {
        WindowGroup {
            MyView(store: store)
        }
    }
}
```

## Scoping

Create child stores for modular architecture. A scoped store's actions are embedded into parent actions and handled by the parent's reducer, which updates the parent's state. The scoped store starts the returned effects itself. There are two variants of `scope`, which differ in what happens to the actions of those effects.

```swift
// Parent store
let parentStore = Store(
    initialState: AppState(),
    reducer: appReducer,
    dependencies: dependencies
)
```

### With `toLocalAction`

```swift
let childStore = parentStore.scope(
    state: \.counter,
    action: AppAction.counter,
    toLocalAction: { action in
        if case .counter(let counterAction) = action { return counterAction }
        return nil
    }
)
```

Each action of an effect is passed through `toLocalAction` and sent to the child store. If it returns `nil`, only that action is dropped. Cancellation ids, `cancelInFlight` and cancellation requests are preserved.

### Without `toLocalAction`

```swift
let displayStore = parentStore.scope(
    state: \.counter,
    action: AppAction.counter
)
```

The effects still run, but **all of their actions are dropped**. Cancellation metadata is not carried over either, so this store treats every effect other than `.none` as an [effect without an id](effect.md#cancellation-rules): starting it cancels the previous effect this store started. Ids and `cancelInFlight` are ignored. That includes `.cancel(id:)`: the request does not look for its id, but cancels the previous effect, whatever id that effect was given. An unrelated cancellation request can therefore stop work such as a save. Use this variant only when the child needs no actions back from effects and it is safe for each effect to cancel the one before it.

Each store tracks the effects it starts, so cancelling an id in one store does not cancel an effect started by another.

### Lifetime
A scoped store keeps its parent alive, because it needs the parent to handle actions. The parent does not keep the scoped store alive. The observation that copies parent state into the scoped store holds both weakly, so it keeps neither alive, and it ends when the scoped store is deallocated. After a change in the parent, the scoped store's state is updated in a later main-actor task.

## Publishing State Changes

```swift
// The current state, then every later change
store.stateChangesPublisher
    .map { $0.count }
    .removeDuplicates()
    .sink { count in print("Count is now: \(count)") }
    .store(in: &cancellables)

// The current state once, then finishes
store.statePublisher
    .sink { state in print("Current count: \(state.count)") }
    .store(in: &cancellables)
```

`stateChangesPublisher` sends:
- The state at the time of subscription, then each later change in order, after the store holds the new state.
- A value for every action, even if the state is unchanged. A scoped store also sends a value each time it copies the parent's state, so equal values can repeat. Use `removeDuplicates()` if you need only actual changes.
- Values on the main thread. Values beyond the subscriber's demand are buffered without limit.
- `.finished` after the store is deallocated, once the requested buffered values are delivered. Buffered values that were not requested are dropped. Subscribing after the store is gone sends only `.finished`.

The publisher and its subscriptions do not keep the store alive.

`statePublisher` sends a single value and then finishes. It reads the state on the main actor after the value is requested, and sends no later changes.

## Thread Safety

- Store operations are `@MainActor` - always run on the main thread
- State changes automatically trigger SwiftUI updates
- Effects run asynchronously and send actions back to the main thread

## Best Practices

1. **Use `@ObservedObject`** for views that receive stores
2. **Use `@StateObject`** for app-level store management
3. **Keep stores focused** - scope to specific features when needed
4. **Inject dependencies** - use the Dependencies system for services

## Next Steps

- [Reducer](reducer.md) - Learn how reducers work
- [SwiftUI Integration](swiftui-integration.md) - Best practices
