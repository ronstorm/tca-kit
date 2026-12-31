# Reducer

Reducers are pure functions that handle actions and update state. They're the heart of TCAKit's unidirectional data flow.

## Overview

Reducers:
- Are pure functions (no side effects)
- Take current state, action, and dependencies
- Return effects for side effects
- Update state by modifying the `inout` parameter

## Basic Reducer

```swift
func counterReducer(
    state: inout CounterState,
    action: CounterAction,
    dependencies: Dependencies
) -> Effect<CounterAction> {
    switch action {
    case .increment:
        state.count += 1
    case .decrement:
        state.count -= 1
    case .reset:
        state.count = 0
    }
    return .none
}
```

## Reducer Signature

```swift
func myReducer(
    state: inout MyState,        // Current state (modified in place)
    action: MyAction,            // Action to handle
    dependencies: Dependencies   // Available services
) -> Effect<MyAction>           // Effect to run (or .none)
```

## State Updates

### Simple Updates
```swift
case .setName(let name):
    state.name = name
    return .none
```

### Array Updates
```swift
case .addItem(let item):
    state.items.append(item)
    return .none

case .removeItem(let id):
    state.items.removeAll { $0.id == id }
    return .none

case .toggleItem(let id):
    if let index = state.items.firstIndex(where: { $0.id == id }) {
        state.items[index].isCompleted.toggle()
    }
    return .none
```

### Complex Updates
```swift
case .updateUser(let user):
    state.user = user
    state.isAuthenticated = true
    state.lastLoginDate = dependencies.date()
    return .none
```

## Effects in Reducers

### No Effect
```swift
case .increment:
    state.count += 1
    return .none
```

### Send Action
```swift
case .reset:
    state.count = 0
    return .send(.dataSaved)
```

### Async Effect
```swift
case .loadData:
    state.isLoading = true
    return .task(
        operation: { () async -> AppAction in
            do {
                return .dataLoaded(try await dependencies.dataService.loadData())
            } catch {
                return .loadFailed(error)
            }
        },
        transform: { action in action }
    )
```

If a throwing operation passed to `.task` fails, nothing is sent, so catch errors inside the operation. See [Effect](effect.md#error-handling).

## Using Dependencies

Access services through the dependencies parameter:

```swift
case .createUser(let name):
    let user = User(
        id: dependencies.uuid(),
        name: name,
        createdAt: dependencies.date()
    )
    state.users.append(user)
    return .none
```

## Reducer Composition

### Combine Reducers
`ReducerUtilities.combine` runs reducers that share one `State` and one `Action` type. Each reducer runs in order on the same state:

```swift
let usersReducer: Reducer<AppState, AppAction> = { state, action, dependencies in
    switch action {
    case .refresh:
        return .task(
            operation: { () async -> Result<[User], Error> in
                do {
                    return .success(try await dependencies.userService.loadUsers())
                } catch {
                    return .failure(error)
                }
            },
            transform: { result in .usersResponse(result) }
        )
        .cancellable(id: "users", cancelInFlight: true)
    case .cancelUsers:
        return .cancel(id: "users")
    default:
        return .none
    }
}

let postsReducer: Reducer<AppState, AppAction> = { state, action, dependencies in
    switch action {
    case .refresh:
        return .task(
            operation: { () async -> Result<[Post], Error> in
                do {
                    return .success(try await dependencies.postService.loadPosts())
                } catch {
                    return .failure(error)
                }
            },
            transform: { result in .postsResponse(result) }
        )
        .cancellable(id: "posts")
    default:
        return .none
    }
}

let appReducer = ReducerUtilities.combine(usersReducer, postsReducer)
```

The effects of all reducers run, concurrently; none is dropped in favor of another. Each keeps its own cancellation id, `cancelInFlight` flag and cancellation request: on `.refresh` both loads start, and `.cancelUsers` stops only the users load. If two reducers use the same id for the same action, their effects still both run, and cancelling that id stops both. See the [cancellation rules](effect.md#cancellation-rules).

Reducers for different child states and actions, such as a `Reducer<CounterState, CounterAction>` and a `Reducer<UserState, UserAction>`, can't be passed to `combine` directly. `Effect` has no public way to convert its actions to another type, so write the reducers you combine against the parent's `State` and `Action`.

### Action Filtering
```swift
func counterReducer(
    state: inout CounterState,
    action: CounterAction,
    dependencies: Dependencies
) -> Effect<CounterAction> {
    switch action {
    case .increment:
        state.count += 1
    case .decrement:
        state.count -= 1
    case .reset:
        state.count = 0
    }
    return .none
}
```

## Best Practices

1. **Keep reducers pure** - no side effects, only state updates
2. **Handle all actions** - use exhaustive switch statements
3. **Use dependencies** for external services
4. **Return appropriate effects** - `.none` for simple updates
5. **Keep reducers focused** - one reducer per feature/domain

## Common Patterns

### Loading States
```swift
case .loadData:
    state.isLoading = true
    state.error = nil
    return .task(
        operation: { () async -> AppAction in
            do {
                return .dataLoaded(try await dependencies.dataService.loadData())
            } catch {
                return .loadFailed(error)
            }
        },
        transform: { action in action }
    )

case .dataLoaded(let data):
    state.data = data
    state.isLoading = false
    return .none

case .loadFailed(let error):
    state.error = error.localizedDescription
    state.isLoading = false
    return .none
```

### Form Handling
```swift
case .nameChanged(let name):
    state.name = name
    state.isValid = !name.isEmpty
    return .none

case .submit:
    guard state.isValid else { return .none }
    state.isSubmitting = true
    let name = state.name  // An effect can't capture the inout state
    return .task(
        operation: { () async -> FormAction in
            do {
                try await dependencies.userService.createUser(name)
                return .submitSucceeded
            } catch {
                return .submitFailed(error.localizedDescription)
            }
        },
        transform: { action in action }
    )
```

## Next Steps

- [Effect](effect.md) - Learn about effects in detail
- [Store](store.md) - See how reducers work with stores
- [TestStore](teststore.md) - Test your reducers
