# TestStore

`TestStore` tests a reducer and its effects step by step. You send an action and assert how the state changed, then receive each action that an effect sent and assert that change too. It also records a transcript of the steps.

`TestStore.init`, `send` and `receive` are isolated to the main actor, and `send` and `receive` are `async`. So call them from an `async` function marked `@MainActor`, and `await` them. Both return the store, so you can chain calls. Discard the last result with `_ =`.

## Basic Usage

This example uses Swift Testing:

```swift
import TCAKit
import Testing

struct CounterState: Equatable {
    var count = 0
}

enum CounterAction: Equatable {
    case increment
    case decrement
    case reset
}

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

/// Reports a failed TestStore assertion to Swift Testing, at the line of the failing call
func recordFailure(_ failure: TestStoreFailure) {
    Issue.record(
        Comment(rawValue: failure.message),
        sourceLocation: SourceLocation(
            fileID: String(describing: failure.fileID),
            filePath: String(describing: failure.filePath),
            line: Int(failure.line),
            column: Int(failure.column)
        )
    )
}

@Test @MainActor
func counterActions() async {
    let store = TestStore(
        initialState: CounterState(),
        reducer: counterReducer,
        dependencies: Dependencies.test,
        onFailure: recordFailure
    )

    _ = await store
        .send(.increment) { $0.count = 1 }
        .send(.decrement) { $0.count = 0 }
        .send(.reset) { _ in } // The count is already 0, so nothing changes
}
```

## Reporting Failures

A `send` or `receive` assertion that fails calls the `onFailure` handler passed to `TestStore.init`, once, from the failing call. The call then returns normally and the test goes on. The handler gets a `TestStoreFailure` with a `message` and the `fileID`, `filePath`, `line` and `column` of the failing call.

**Without `onFailure`, a failed assertion stops the whole test process with `fatalError`**, so pass a handler. `recordFailure` above is the handler for Swift Testing. For XCTest, call `XCTFail`:

```swift
import TCAKit
import XCTest

final class CounterTests: XCTestCase {
    @MainActor
    func testIncrement() async {
        let store = TestStore(
            initialState: CounterState(),
            reducer: counterReducer,
            dependencies: Dependencies.test,
            onFailure: { failure in
                XCTFail(failure.message, file: failure.filePath, line: failure.line)
            }
        )

        _ = await store.send(.increment) { $0.count = 1 }
    }
}
```

The remaining examples use Swift Testing and `recordFailure`.

## State Assertions

Every change that `send` or `receive` makes to the state must be asserted in its closure. The closure gets the state from before the action. Write the values the action changed, and the result must equal the actual state. A change that you leave out fails the test, even if you assert other changes. An empty closure, `{ _ in }`, asserts that nothing changed.

States and actions are compared with `==` when they are `Equatable`, and otherwise by their `String(describing:)` text, which a custom description can leave incomplete.

## Effects and Received Actions

The examples below test this feature, which loads text with the built-in `httpClient` dependency:

```swift
import Foundation
import TCAKit

struct DataState: Equatable {
    var isLoading = false
    var text = ""
    var hasFailed = false
}

enum DataAction: Equatable {
    case load
    case cancelLoad
    case loaded(String)
    case loadFailed
}

enum DataEffectID: Hashable {
    case load
}

let dataURL = URL(string: "https://example.com/data")!

func dataReducer(
    state: inout DataState,
    action: DataAction,
    dependencies: Dependencies
) -> Effect<DataAction> {
    switch action {
    case .load:
        state.isLoading = true
        state.hasFailed = false
        return Effect.task(
            operation: { () async -> DataAction in
                do {
                    let data = try await dependencies.httpClient(dataURL)
                    return .loaded(String(decoding: data, as: UTF8.self))
                } catch {
                    return .loadFailed
                }
            },
            transform: { $0 }
        )
        .cancellable(id: DataEffectID.load, cancelInFlight: true)
    case .cancelLoad:
        state.isLoading = false
        return .cancel(id: DataEffectID.load)
    case .loaded(let text):
        state.isLoading = false
        state.text = text
        return .none
    case .loadFailed:
        state.isLoading = false
        state.hasFailed = true
        return .none
    }
}
```

`Dependencies.test` has an `httpClient` that returns the bytes of `"test data"`:

```swift
@Test @MainActor
func loadingData() async {
    let store = TestStore(
        initialState: DataState(),
        reducer: dataReducer,
        dependencies: Dependencies.test,
        onFailure: recordFailure
    )

    _ = await store
        .send(.load) { $0.isLoading = true }
        .receive(.loaded("test data")) {
            $0.isLoading = false
            $0.text = "test data"
        }
}
```

### Held actions

An action that an effect sends is not applied when the effect produces it. `TestStore` holds it until a `receive` takes it. So a `send` never includes the changes made by the actions of effects, and the state does not depend on how fast an effect runs.

### Order

Effects that run at the same time, such as the loads of two [combined reducers](reducer.md#combine-reducers), can finish in any order. So you can receive their actions in any order.

Where the order is fixed, `receive` checks it:

- The actions of one effect must be received in the order the effect sends them.
- The actions of `.send(_:)` and `.sequence(_:)` must be received in the order the store started those effects. For a combined effect without ids, that is the order of its reducers.

### Waiting and timeouts

`receive` takes the action you name from the held actions. If it is not there, `receive` waits for an effect to really send it, for up to `timeout` seconds, without blocking the main actor. It returns as soon as the action arrives. The default `timeout` is 2 seconds:

```swift
@Test @MainActor
func loadingSlowData() async {
    let store = TestStore(
        initialState: DataState(),
        reducer: dataReducer,
        dependencies: Dependencies.test.with(\.httpClient, { _ in
            try await Task.sleep(nanoseconds: 100_000_000)
            return Data("slow data".utf8)
        }),
        onFailure: recordFailure
    )

    _ = await store
        .send(.load) { $0.isLoading = true }
        .receive(.loaded("slow data"), timeout: 5) {
            $0.isLoading = false
            $0.text = "slow data"
        }
}
```

A `receive` fails in two ways, besides a wrong state:

- **Only different actions arrive.** One failure names the expected action and the oldest one received. It is reported once no effect is running any more, or at the timeout. That oldest action is still applied through the reducer and recorded in the transcript, but your closure is not checked.
- **No action arrives in time.** One failure names the expected action and the timeout. Nothing is applied or recorded.

### Cancellation

Cancelling an effect's id, with `Effect.cancel(id:)` or with `cancelInFlight: true`, stops the effect and drops the actions held from it, so they can no longer be received. An effect with an id stays in flight until its held actions are received, so this works even when the effect has already produced its result. Effects without an id keep their held actions.

`TestStore` has no call that asserts that nothing is held. To check that a cancelled result does not arrive, expect the `receive` of it to fail. Use a separate handler that collects the failures:

```swift
@Test @MainActor
func cancellingALoad() async {
    var failures: [TestStoreFailure] = []
    let store = TestStore(
        initialState: DataState(),
        reducer: dataReducer,
        dependencies: Dependencies.test,
        onFailure: { failures.append($0) }
    )

    _ = await store
        .send(.load) { $0.isLoading = true }
        .send(.cancelLoad) { $0.isLoading = false }

    // This must time out: the result of the cancelled load is dropped
    _ = await store.receive(.loaded("test data"), timeout: 0.1) { _ in }

    #expect(failures.count == 1)
    #expect(failures.first?.message.contains("no action arrived") == true)
    #expect(store.state == DataState())
}
```

## Dependency Testing

Replace a built-in dependency (`date`, `uuid` or `httpClient`) with `with(_:_:)`. This example tests the failure path:

```swift
struct OfflineError: Error {}

@Test @MainActor
func loadingFails() async {
    let store = TestStore(
        initialState: DataState(),
        reducer: dataReducer,
        dependencies: Dependencies.test.with(\.httpClient, { _ in throw OfflineError() }),
        onFailure: recordFailure
    )

    _ = await store
        .send(.load) { $0.isLoading = true }
        .receive(.loadFailed) {
            $0.isLoading = false
            $0.hasFailed = true
        }
}
```

`Effect.task` discards an error thrown by its operation and sends no action. To test a failure, catch the error in the operation and return an action, as `dataReducer` does.

## Transcripts

`state` is the state after the last recorded step. `currentTranscript` and `finish()` both return the steps recorded so far, as a `TestTranscript`.

`finish()` only returns the transcript. It does not wait for effects, and actions that were never received are not failures and are not in the transcript. To test an effect, `receive` each action you expect from it.

```swift
@Test @MainActor
func transcript() async {
    let store = TestStore(
        initialState: CounterState(),
        reducer: counterReducer,
        dependencies: Dependencies.test,
        onFailure: recordFailure
    )

    _ = await store.send(.increment) { $0.count = 1 }

    let transcript = store.finish()
    #expect(transcript.steps.count == 1)
    #expect(store.state.count == 1)
    print(transcript.description)
}
```

## Best Practices

1. **Pass `onFailure`** - Otherwise a failed assertion stops the test process
2. **Receive every action you expect** - `finish()` does not report the ones you skip
3. **Replace dependencies** - Isolate your tests from external services
4. **Test one thing at a time** - Keep tests focused, with descriptive names
