# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- `TestStoreFailure`, and the `onFailure` parameter of `TestStore.init` (default `nil`), which is called with a `TestStoreFailure` for each failed `send` or `receive` assertion
- The `timeout` parameter of `TestStore.receive`, in seconds (default `2`)
- The `fileID`, `filePath`, `line` and `column` parameters of `TestStore.send` and `TestStore.receive`, which default to the call site

### Changed
- **Existing tests can start to fail:** `TestStore.send` and `TestStore.receive` fail for every state change the test doesn't assert, even when the closure asserts other changes. An empty closure asserts that nothing changed. States are compared with `==` when they are `Equatable`, and otherwise by their `String(describing:)` text
- **Existing tests can start to fail:** `TestStore.receive` waits for an action that an effect really sends, instead of sending the expected action itself. It fails if a different action arrives, or if none arrives within `timeout`. Actions from effects are held, and don't change the state until `receive` takes them. Actions of effects that run at the same time can be received in any order; those of one effect, and those of `Effect.send` and `Effect.sequence`, must be received in the order they are sent
- A `Store` stays alive from the moment `send` starts an effect until that effect ends. Before, releasing the store in the same main-actor turn as `send` dropped the effect without running it; now the effect runs and its actions are applied. An effect that never ends keeps its store alive unless it is cancelled

### Fixed
- `Store` sends every action of an `Effect.sequence`, in order
- `ReducerUtilities.combine` runs the effects of all reducers. Effects that share a cancellation id are tracked together, so cancelling the id stops all of them
- The actions of `Effect.send` and `Effect.sequence` reach the reducer in the order their effects were started
- Publisher effects without a cancellation id, sent back to back, both deliver their action when each publisher sends its value while being subscribed to, as `Just` does
- `stateChangesPublisher` sends every later state change, respects subscriber demand and doesn't keep the store alive
- The state observation set up by `Store.scope` no longer keeps the parent store alive. The scoped store itself still does
- A failed `TestStore` assertion is reported through `onFailure` instead of ending the process. Without an `onFailure` handler, it still stops the process with `fatalError`
- `TestStore` applies each action it receives exactly once

## [1.0.0] - 2025-09-12

### Added
- **Store Core Implementation**
  - `Store<State, Action>` class with @MainActor publishing
  - ObservableObject conformance for SwiftUI integration
  - Action dispatching with `send(_:)` method
  - State observation through `@Published` property
  - Store scoping for child views with `scope(state:action:)`
  - Simple store creation with `Store.simple(initialState:reduce:)`
- **Effect System**
  - `Effect<Action>` struct for async side effects
  - Async/await support with cancellation
  - Effect builders: `.none`, `.send()`, `.task()`, `.sequence()`
  - Error handling for throwing operations
- **Reducer System**
  - `Reducer<State, Action>` type alias for pure functions
  - Reducer utilities: `combine()`, `forAction()`, `transform()`
  - State mutation through `inout` parameters
- **Dependencies System**
  - `Dependencies` struct for environment-based dependency injection
  - Built-in services: `date()`, `uuid()`, `httpClient()`
  - Test helpers: `Dependencies.test` and `Dependencies.mock()`
  - Immutable updates with `.with()` method
  - No singleton pattern - explicit dependency injection
- **Cancellation Helpers**
  - `Effect.cancellable(id:cancelInFlight:)` to identify and optionally cancel in-flight work
  - `Effect.cancel(id:)` to explicitly cancel effects by identifier
  - Store-managed in-flight task tracking keyed by cancellation ID
- **Scoping API**
  - `Store.scope(state:action:)` for child stores (state/action mapping)
  - New overload: `Store.scope(state:action:toLocalAction:)` maps parent effect outputs back to local actions
  - Tests covering effect mapping through scoped stores
- **SwiftUI Helpers**
  - `WithStore` view wrapper for ergonomic store usage in SwiftUI
  - Automatic store observation and lifecycle management
  - Scoped store support with `WithStore(store, state:action:content:)`
  - Store extension method `store.withStore(content:)`
  - Better testing with explicit store injection
- **Testing Utilities**
  - `TestStore` class for fluent store testing with assertions
  - Automatic test transcript generation for debugging
  - Fluent API: `send()` and `receive()` methods with state assertions
  - Effect testing support for async operations
  - Test step recording with timestamps and state changes
  - Human-readable transcript descriptions
- **Combine Bridge**
  - Seamless integration between Combine publishers and TCAKit effects
  - Publisher to effect conversion with `eraseToEffect()` method
  - Store to publisher bridging with `statePublisher` and `stateChangesPublisher`
  - Action sending from publishers with `send(to:)` methods
  - Effect creation from publishers with `Effect.fromPublisher()`
  - Support for both non-failing and failing publishers
  - Migration path for existing Combine-based code
- **Comprehensive Testing**
  - 20 test cases covering all core functionality
  - Store initialization and action handling tests
  - Effect execution and chaining tests
  - Cancellation behavior tests (cancel-in-flight, metadata)
  - Reducer utility tests
  - Store scoping functionality tests
- **Documentation & Examples**
  - Updated README with practical usage examples
  - Added cancellation usage examples and guidance
  - Counter example showing basic TCA patterns
  - Effect example demonstrating async operations
  - SwiftUI integration examples

### Changed
- Updated README to reflect new Store core functionality
- Updated Effect and Store to support identifier-based cancellation
- Enhanced TCAKit.swift with comprehensive usage documentation

### Deprecated
- N/A

### Removed
- N/A

### Fixed
- N/A

### Security
- N/A

## [1.0.0] - 2025-09-15

### Added
- Initial release of TCAKit
- Lightweight toolkit for The Composable Architecture
- Cross-platform support (iOS 15+, macOS 12+, tvOS 15+, watchOS 8+)
- Swift 5.9+ and Concurrency support
- No external dependencies
- Basic API structure with TCAKit and TCAUtilities
- Comprehensive .gitignore for Swift projects
- MIT License
- README with installation and usage instructions

### Features
- 🚀 Lightweight with no external dependencies
- 🛠️ Utilities for common TCA patterns and helpers
- 📱 Cross-platform support
- ⚡ Modern Swift with Concurrency support
- 🔧 Extensible architecture

---

**Note**: This changelog follows the [Keep a Changelog](https://keepachangelog.com/) format and uses [Semantic Versioning](https://semver.org/).
