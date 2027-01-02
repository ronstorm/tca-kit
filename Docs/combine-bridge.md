# CombineBridge

`CombineBridge` connects Combine and TCAKit in two directions:

- `eraseToEffect()` turns a publisher into an effect that sends the publisher's **first** value as an action.
- `statePublisher` and `stateChangesPublisher` turn a store's state into publishers.

## Basic Usage

```swift
import Combine
import Foundation
import TCAKit

struct User: Codable, Equatable {
    let name: String
}

enum UserAction: Equatable {
    case userLoaded(User)
    case userLoadFailed
}

func loadUserEffect(url: URL) -> Effect<UserAction> {
    return URLSession.shared
        .dataTaskPublisher(for: url)
        .map(\.data)
        .decode(type: User.self, decoder: JSONDecoder())
        .map(UserAction.userLoaded)
        .catch { _ in Just(UserAction.userLoadFailed) }
        .eraseToEffect()
}
```

## Converting Publishers to Effects

`eraseToEffect()` works on any publisher whose output is the action type. `Effect<UserAction>.fromPublisher(publisher)` does the same.

- Only the first value is sent. Later values are ignored.
- A publisher that finishes without a value sends no action.
- A publisher that fails before sending a value sends no action, and the error is discarded. Use `catch` to turn errors into actions.

### Cancellation

When the effect's task is cancelled, the subscription is cancelled, and an effect that is still waiting for a value ends with no action. A value sent while the subscription is being set up is still returned by the effect.

- **Without a cancellation id**, the store cancels the effect's task when it starts another effect without an id. An effect still waiting for a value then sends nothing. A value that the publisher already sent, or sends during subscription, is still delivered.
- **With a cancellation id** (`cancellable(id:cancelInFlight:)`), `Effect.cancel(id:)` or a new effect with the same id and `cancelInFlight: true` cancels the effect, and it sends nothing, even if a value has arrived.

A running effect keeps its store alive. So give a publisher that may never send a value a cancellation id, and cancel it when you no longer need it.

### Delayed Search

To debounce, delay the search and cancel the previous one. Each new query cancels the effect that is still waiting:

```swift
enum SearchAction {
    case queryChanged(String)
    case resultsReceived([String])
    case searchFailed(Error)
}

enum SearchEffectID: Hashable {
    case search
}

protocol SearchService {
    func search(query: String) -> AnyPublisher<[String], Error>
}

func delayedSearchEffect(query: String, service: SearchService) -> Effect<SearchAction> {
    return Just(query)
        .delay(for: .milliseconds(300), scheduler: DispatchQueue.main)
        .flatMap { query in
            service.search(query: query)
                .map(SearchAction.resultsReceived)
                .catch { error in
                    Just(SearchAction.searchFailed(error))
                }
        }
        .eraseToEffect()
        .cancellable(id: SearchEffectID.search, cancelInFlight: true)
}
```

### Retry Logic

`retry` subscribes again after a failure, so it helps only with publishers that repeat their work for each subscription:

```swift
enum DataAction {
    case dataLoaded(Data)
    case dataLoadFailed(Error)
}

func retryableEffect(url: URL) -> Effect<DataAction> {
    return URLSession.shared
        .dataTaskPublisher(for: url)
        .map(\.data)
        .retry(3)
        .map(DataAction.dataLoaded)
        .catch { error in
            Just(DataAction.dataLoadFailed(error))
        }
        .eraseToEffect()
}
```

### Combining Multiple Publishers

The effect sends the first combined value, once both publishers have sent one:

```swift
struct Settings {}

enum AppAction {
    case dataLoaded(user: User, settings: Settings)
    case dataLoadFailed(Error)
}

func combinedEffect(
    user: AnyPublisher<User, Error>,
    settings: AnyPublisher<Settings, Error>
) -> Effect<AppAction> {
    return Publishers.CombineLatest(user, settings)
        .map { user, settings in
            AppAction.dataLoaded(user: user, settings: settings)
        }
        .catch { error in
            Just(AppAction.dataLoadFailed(error))
        }
        .eraseToEffect()
}
```

## Repeating Publishers

A timer or a stream of locations sends many values, but one effect sends only the first. To get the next one, return a new effect each time you handle a value.

### Timer Effects

This reducer ticks every second until `stop`:

```swift
struct TimerState: Equatable {
    var ticks = 0
}

enum TimerAction: Equatable {
    case start
    case tick
    case stop
}

enum TimerEffectID: Hashable {
    case timer
}

/// Sends one `tick`, after one second
func nextTickEffect() -> Effect<TimerAction> {
    return Timer.publish(every: 1, on: .main, in: .common)
        .autoconnect()
        .map { _ in TimerAction.tick }
        .eraseToEffect()
        .cancellable(id: TimerEffectID.timer, cancelInFlight: true)
}

func timerReducer(
    state: inout TimerState,
    action: TimerAction,
    dependencies: Dependencies
) -> Effect<TimerAction> {
    switch action {
    case .start:
        return nextTickEffect()
    case .tick:
        state.ticks += 1
        return nextTickEffect()
    case .stop:
        return .cancel(id: TimerEffectID.timer)
    }
}
```

### Location Updates

Subscribing again for each value misses the values sent in between. To get every value, subscribe outside the reducer, send each value to the store, and keep the cancellable for as long as you want updates:

```swift
struct Location: Equatable {
    let latitude: Double
    let longitude: Double
}

struct LocationState: Equatable {
    var location: Location?
}

enum LocationAction: Equatable {
    case locationUpdated(Location)
}

@MainActor
func observeLocations(
    _ locations: AnyPublisher<Location, Never>,
    store: Store<LocationState, LocationAction>
) -> AnyCancellable {
    return locations.sink { location in
        Task { @MainActor in
            store.send(.locationUpdated(location))
        }
    }
}
```

## Publishing Store State

A `Store` is isolated to the main actor, so read these properties there.

### statePublisher

`statePublisher` sends one state, then finishes. It reads the state on the main actor after the subscriber asks for a value, not at the moment of subscription, so an action sent in between is included. It keeps the store alive as long as the publisher is retained.

### stateChangesPublisher

`stateChangesPublisher` sends the current state, then every later change:

- **First value:** the state at the time of subscription.
- **Later changes:** each is sent once, in order, after the store holds the new state. Every action sends a value, even if the state stays equal, and a scoped store also sends one each time it copies its parent's state. Use `removeDuplicates()` if you need only actual changes. A subscriber may send actions from its closures.
- **Demand and buffering:** changes beyond the subscriber's demand are buffered in order and sent as more is requested. The buffer has no limit, so a subscriber that never requests keeps every change until it cancels.
- **Finishing:** once the store is deallocated, the subscriber gets the buffered values it has demand for, then `.finished`. When its demand runs out first, the rest are dropped. A subscription made after the store is gone gets only `.finished`.
- **Lifetime:** neither the publisher nor a subscription keeps the store alive. Nothing more is sent after cancellation.
- **Threads:** values are delivered on the main thread. You may subscribe, request and cancel on any thread.

```swift
struct CounterState: Equatable {
    var count = 0
}

enum CounterAction: Equatable {
    case increment
}

@MainActor
func observeCount(
    of store: Store<CounterState, CounterAction>,
    storingIn cancellables: inout Set<AnyCancellable>
) {
    store.stateChangesPublisher
        .map(\.count)
        .removeDuplicates()
        .sink { count in
            print("Count is now: \(count)")
        }
        .store(in: &cancellables)

    store.statePublisher
        .sink { state in
            print("Current count: \(state.count)")
        }
        .store(in: &cancellables)
}
```

## Integration with Dependencies

`Dependencies` has a fixed set of properties: `date`, `uuid` and `httpClient`. Pass your own services to a function that builds the reducer:

```swift
protocol UserService {
    func loadUser() -> AnyPublisher<User, Error>
}

struct LiveUserService: UserService {
    let url: URL

    func loadUser() -> AnyPublisher<User, Error> {
        return URLSession.shared
            .dataTaskPublisher(for: url)
            .map(\.data)
            .decode(type: User.self, decoder: JSONDecoder())
            .eraseToAnyPublisher()
    }
}

struct ProfileState: Equatable {
    var isLoading = false
    var user: User?
}

enum ProfileAction: Equatable {
    case load
    case loaded(User)
    case loadFailed
}

func makeProfileReducer(service: UserService) -> Reducer<ProfileState, ProfileAction> {
    return { state, action, _ in
        switch action {
        case .load:
            state.isLoading = true
            return service.loadUser()
                .map(ProfileAction.loaded)
                .catch { _ in Just(ProfileAction.loadFailed) }
                .eraseToEffect()
        case .loaded(let user):
            state.isLoading = false
            state.user = user
            return .none
        case .loadFailed:
            state.isLoading = false
            return .none
        }
    }
}
```

## Testing Publisher Effects

Give the reducer a mock service, and use [`TestStore`](teststore.md) to receive the action of the effect:

```swift
import Testing

final class MockUserService: UserService {
    var loadUserCalled = false

    func loadUser() -> AnyPublisher<User, Error> {
        loadUserCalled = true
        return Just(User(name: "Ada"))
            .setFailureType(to: Error.self)
            .eraseToAnyPublisher()
    }
}

@Test @MainActor
func loadingTheProfile() async {
    let service = MockUserService()
    let store = TestStore(
        initialState: ProfileState(),
        reducer: makeProfileReducer(service: service),
        dependencies: Dependencies.test,
        onFailure: { failure in
            Issue.record(Comment(rawValue: failure.message))
        }
    )

    _ = await store
        .send(.load) { $0.isLoading = true }
        .receive(.loaded(User(name: "Ada"))) {
            $0.isLoading = false
            $0.user = User(name: "Ada")
        }

    #expect(service.loadUserCalled)
}
```

## Best Practices

1. **Expect one value per effect** - Return a new effect, or subscribe outside the reducer, to get more
2. **Handle errors** - Use `catch` to convert errors to actions
3. **Use cancellation ids** - Cancel publishers that may run for a long time
4. **Test with mocks** - Pass mock services to your reducer
