# Effect

Effects represent async side effects in TCAKit. They handle operations like network requests, timers, and other asynchronous work.

## Overview

An `Effect<Action>`:
- Describes async work that a reducer returns and the store starts after the reducer has run
- Sends zero, one or several actions back to the store, each as soon as it is produced
- Can be cancelled by a cancellation id

The store runs on the main actor, and every action an effect sends goes through the reducer there. Where the operation itself runs depends on its isolation: a nonisolated async operation runs off the main actor, while code isolated to the main actor runs on it.

## Basic Effects

### No Effect
Return `.none` when no side effect is needed:

```swift
case .increment:
    state.count += 1
    return .none
```

### Send Action
Send a single action:

```swift
case .reset:
    state.count = 0
    return .send(.countWasReset)
```

## Async Effects

### Task Effect
`.task(operation:transform:)` runs an async operation and turns its result into an action:

```swift
case .loadCachedData:
    return .task(
        operation: { await dependencies.dataService.cachedData() },
        transform: { data in .dataLoaded(data) }
    )
```

### Throwing Operations
The operation can throw. If it does, the error is discarded and the effect sends nothing:

```swift
case .loadUsers:
    return .task(
        operation: {
            try await dependencies.userService.loadUsers()
        },
        transform: { users in
            .usersLoaded(users)
        }
    )
```

To react to a failure, handle the error inside the operation (see [Error Handling](#error-handling)).

## Effect Cancellation

### Cancellable Effects
Give an effect a cancellation id with `.cancellable(id:cancelInFlight:)`:

```swift
case .loadData:
    return .task(
        operation: { await dependencies.dataService.cachedData() },
        transform: { data in .dataLoaded(data) }
    )
    .cancellable(id: "load-data")
```

### Cancel Effects
Cancel the effect with a given id:

```swift
case .cancelLoad:
    return .cancel(id: "load-data")
```

### Cancel In-Flight
Cancel the previous effect with the same id before starting the new one:

```swift
case .reloadData:
    return .task(
        operation: { await dependencies.dataService.cachedData() },
        transform: { data in .dataLoaded(data) }
    )
    .cancellable(id: "load-data", cancelInFlight: true)
```

### Cancellation Rules
These are the rules that `Store.send` follows.

**`.none`** starts nothing and leaves every running effect alone.

**Effects without an id** (any effect other than `.none` that has no cancellation id) share a single slot. Starting one cancels the previous effect without an id. That asks the previous operation to stop; if it produces actions anyway, they are still sent.

**Effects with an id** are tracked under that id, independently of the slot for effects without an id and of other ids.
- With `cancelInFlight: true`, the in-flight effect with the same id is cancelled before the new one starts.
- Otherwise the new effect replaces the tracking entry, and the older one keeps running untracked, so a later cancellation of the id does not reach it.

**Cancellation requests** (`.cancel(id:)`) cancel the in-flight effect with that id and start nothing.

**Effects that send several actions** send them one at a time, in order, and each goes through the reducer before the next is sent.
- With an id: if the effect is cancelled, by the store or by the reducer handling one of its earlier actions, the actions not yet sent are dropped. The effect stays tracked until its last action is sent.
- Without an id: all its actions are still sent, even when the next effect without an id cancels it.

**Combined effects** (see [Combine Reducers](reducer.md#combine-reducers)) are handled as if each of their effects were returned alone, in the order they were combined, and they run concurrently.
- Effects without an id from one combined effect do not cancel each other. They take the single slot together, so the next effect without an id cancels all of them.
- Each effect with an id is tracked under its own id, and its own `cancelInFlight` and cancellation requests apply.
- Effects with the same id from one combined effect are tracked together. They do not cancel each other, and cancelling the id stops all of them. If any of them has `cancelInFlight: true`, the effect that was in flight before is cancelled.
- `.cancellable(id:cancelInFlight:)` applied to the combined effect itself makes it one unit under that id: every part gets this id in place of its own, and a cancellation request inside it no longer cancels anything.

**Order of actions:** the actions of `.send(_:)` and `.sequence(_:)` are ready when the effect starts, so the store sends them in the order it starts the effects. Other effects send their actions when they produce them, so effects that run at the same time can finish in any order, even if they were started one after another.

A running effect keeps its store alive until it ends, so its actions are still sent after you release the store. An effect that has not begun to run when the store is released never runs. So an effect that keeps restarting itself through its own action, such as a poll or a timer, stops soon after its store is released: the wait that is running ends, and the next one doesn't start.

That holds only if nothing else keeps the store alive at that moment. Two repeating effects in one store can keep each other going, and so can a repeating effect and a long one that overlaps each restart. Give such effects a cancellation id, and send an action that cancels them before you release the store.

## Effect Sequences

`.sequence(_:)` takes an array of actions and sends all of them, in order:

```swift
case .loadAllData:
    return .sequence([.loadUsers, .loadPosts, .loadComments])
```

Each action goes through the reducer before the next one is sent. An empty array sends nothing.

If the reducer answers these actions with async effects, give each of those effects its own id. Without ids, each one cancels the one before it.

## Error Handling

A throwing operation that fails sends nothing, so catch the error inside the operation and return a failure action:

```swift
case .loadData:
    return .task(
        operation: { () async -> AppAction in
            do {
                let data = try await dependencies.dataService.loadData()
                return .dataLoaded(data)
            } catch {
                return .loadFailed(error.localizedDescription)
            }
        },
        transform: { action in action }
    )
```

An effect without an id that is cancelled by the next one still sends its actions. If its operation catches the resulting `CancellationError`, it sends the failure action.

## Real Examples

### Network Request
Return a `Result` from the operation and let an action carry it:

```swift
case .loadWeather:
    state.isLoading = true
    return .task(
        operation: { () async -> Result<Weather, Error> in
            do {
                return .success(try await dependencies.weatherService.getCurrentWeather())
            } catch {
                return .failure(error)
            }
        },
        transform: { result in .weatherResponse(result) }
    )
    .cancellable(id: "weather", cancelInFlight: true)
```

### Debounced Search
`cancelInFlight: true` cancels the previous wait on every keystroke. The cancelled sleep throws, so only the last wait sends `.performSearch`:

```swift
case .searchTextChanged(let text):
    state.searchText = text
    return .task(
        operation: {
            try await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds
        },
        transform: { _ in .performSearch }
    )
    .cancellable(id: "search", cancelInFlight: true)
```

## Best Practices

1. **Use `.task`** for async operations
2. **Add cancellation IDs** for effects that can be cancelled
3. **Handle errors** appropriately
4. **Use `cancelInFlight: true`** for search/refresh operations
5. **Keep effects focused** - one effect per action when possible

## Next Steps

- [Store](store.md) - Learn how stores manage effects
- [Dependencies](dependencies.md) - Inject services into effects
- [TestStore](teststore.md) - Test effects and their outcomes
