//  TestStore.swift
//  tca-kit
//
//  Created by Amit Sen on 2024-12-19.
//  © 2024 Coding With Amit. All rights reserved.

import Foundation

// Import types from other modules to ensure CI compatibility
// Note: In a single Swift module, these imports are technically not needed,
// but they help with clarity and ensure proper compilation across different environments

/// A test utility for testing TCAKit stores with fluent assertions
///
/// TestStore provides a fluent API for testing store behavior, allowing you to send actions,
/// assert state changes, and verify effects step by step. It generates a transcript of all
/// test steps for debugging and documentation purposes.
///
/// ## Usage
///
/// This example, for Swift Testing, assumes the file imports that framework and TCAKit.
///
/// ```swift
/// struct CounterState: Equatable { var count = 0 }
/// enum CounterAction: Equatable { case increment }
///
/// let counterReducer: Reducer<CounterState, CounterAction> = { state, _, _ in
///     state.count += 1
///     return .none
/// }
///
/// @Suite struct CounterTests {
///     @Test @MainActor func counts() async {
///         let store = await TestStore(
///             initialState: CounterState(),
///             reducer: counterReducer,
///             dependencies: Dependencies.test,
///             onFailure: { failure in
///                 Issue.record(
///                     Comment(rawValue: failure.message),
///                     sourceLocation: SourceLocation(
///                         fileID: String(describing: failure.fileID),
///                         filePath: String(describing: failure.filePath),
///                         line: Int(failure.line),
///                         column: Int(failure.column)
///                     )
///                 )
///             }
///         )
///
///         _ = await store
///             .send(.increment) { state in state.count = 1 }
///             .send(.increment) { state in state.count = 2 }
///     }
/// }
/// ```
///
/// ## Effect Testing
///
/// This example, for XCTest, assumes the file imports that framework and TCAKit.
///
/// ```swift
/// struct LoaderState: Equatable {
///     var isLoading = false
///     var data = ""
/// }
///
/// enum LoaderAction: Equatable {
///     case load
///     case dataLoaded(String)
/// }
///
/// let loaderReducer: Reducer<LoaderState, LoaderAction> = { state, action, _ in
///     if case .dataLoaded(let data) = action {
///         state.isLoading = false
///         state.data = data
///         return .none
///     }
///     state.isLoading = true
///     return Effect.send(.dataLoaded("test data"))
/// }
///
/// @MainActor
/// final class LoaderTests: XCTestCase {
///     func testDataLoading() async {
///         let store = await TestStore(
///             initialState: LoaderState(),
///             reducer: loaderReducer,
///             dependencies: Dependencies.test,
///             onFailure: { failure in
///                 XCTFail(failure.message, file: failure.filePath, line: failure.line)
///             }
///         )
///
///         _ = await store
///             .send(.load) { state in state.isLoading = true }
///             .receive(.dataLoaded("test data")) { state in
///                 state.isLoading = false
///                 state.data = "test data"
///             }
///     }
/// }
/// ```
///
/// ## Asserting changes
///
/// Every change that `send` or `receive` makes to the state must be asserted in its closure.
/// The closure starts from the state before the action, so it only needs to write the values
/// the action changed, and the result must match the actual state. A change that the closure
/// leaves out fails the test, even when the closure makes other changes. An empty closure
/// asserts that nothing changed.
///
/// States and actions are compared with `==` when they are Equatable at run time, and otherwise
/// by their `String(describing:)` text, which a custom description can leave incomplete.
///
/// ## Received actions
///
/// An action that an effect sends is not applied when the effect produces it. TestStore holds it
/// until `receive` takes it, so the state that each `send` and `receive` starts from does not depend
/// on timing. Effects that run at the same time can be received in any order, but the actions of one
/// effect, and all actions of `Effect.send` and `Effect.sequence`, only in the order they are sent.
/// An effect with a cancellation id stays in flight until its held actions are received, and
/// cancelling that id drops them.
///
/// ## Failed assertions
///
/// When the state after `send` or `receive` doesn't match the assertion, or when `receive` gets a
/// different action or none in time, TestStore reports the failure to the `onFailure` handler passed
/// to `init`. It calls the handler once, synchronously, from the failing call, and then returns
/// normally, so the test and the other tests go on. The handler gets a `TestStoreFailure` with a
/// message and the location of the failing call.
///
/// For a state mismatch, the message holds the expected and the actual state, and `state` and the
/// recorded step hold the store's actual state. The other two failures name actions, not states. For
/// a different action, the message names the expected and the received action, and `state` and the
/// recorded step hold the store's actual state. When no action arrives in time, the message names the
/// expected action and the timeout; nothing is recorded, and `state` stays as it was.
///
/// Without `onFailure`, a failed assertion stops the process with `fatalError`. Pass `onFailure`
/// to report failures to your test framework instead.
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
public final class TestStore<State, Action> {
    private let store: Store<State, Action>
    private var transcript: [TestStep<State, Action>] = []
    private var currentState: State
    private let dependencies: Dependencies
    private let onFailure: ((TestStoreFailure) -> Void)?

    /// The number of effect actions that are held and not yet received. Internal, for tests of TestStore.
    @MainActor
    var heldActionCount: Int {
        store.heldActions.count
    }

    /// Creates a TestStore for testing
    ///
    /// - Parameters:
    ///   - initialState: The initial state for testing
    ///   - reducer: The reducer function to test
    ///   - dependencies: The dependencies to use (typically Dependencies.test)
    ///   - onFailure: Called once, synchronously, for each failed `send` or `receive` assertion.
    ///     Pass a handler that reports to your test framework. If it is nil, a failed assertion
    ///     stops the process with `fatalError`.
    @MainActor
    public init(
        initialState: State,
        reducer: @escaping Reducer<State, Action>,
        dependencies: Dependencies,
        onFailure: ((TestStoreFailure) -> Void)? = nil
    ) {
        self.dependencies = dependencies
        self.currentState = initialState
        self.onFailure = onFailure
        self.store = Store(
            initialState: initialState,
            reducer: reducer,
            dependencies: dependencies
        )
        self.store.holdsEffectActions = true
    }

    /// Sends an action and asserts the resulting state change
    ///
    /// The assert closure is applied to the state from before the action, and the result must
    /// equal the actual state. Every change the action makes must be asserted; an empty closure
    /// asserts that nothing changed. States are compared as described in `TestStore`.
    ///
    /// Effects that the action starts may send actions. They are held, not applied, until `receive`
    /// takes them, so this send's state does not include them.
    ///
    /// If the assertion fails, the failure is reported to `onFailure`, or the process stops
    /// if there is no `onFailure`. The location parameters default to the call site, so the
    /// failure points at the test's line.
    ///
    /// - Parameters:
    ///   - action: The action to send
    ///   - assert: A closure that asserts the expected state change
    ///   - fileID: The file ID of the call, reported on failure
    ///   - filePath: The file path of the call, reported on failure
    ///   - line: The line of the call, reported on failure
    ///   - column: The column of the call, reported on failure
    /// - Returns: Self for method chaining
    @MainActor
    public func send(
        _ action: Action,
        assert: @escaping (inout State) -> Void,
        fileID: StaticString = #fileID,
        filePath: StaticString = #filePath,
        line: UInt = #line,
        column: UInt = #column
    ) async -> TestStore<State, Action> {
        // The state just before the action is where the expected state starts
        let previousState = await store.state

        // Send the action to the store
        store.send(action)

        var expectedState = previousState
        assert(&expectedState)
        let newState = await verifiedState(
            expected: expectedState, fileID: fileID, filePath: filePath, line: line, column: column
        )
        recordStep(.send, action, previousState: previousState, newState: newState)
        return self
    }

    /// Receives the next action that an effect sends, and asserts the resulting state change
    ///
    /// `receive` takes `action` from the held actions (see `TestStore`), or waits for it for up to
    /// `timeout` seconds. The wait does not block the main actor, and it returns as soon as the action
    /// arrives. The default of 2 seconds is only the longest wait, so a received action returns at once.
    ///
    /// The order in which concurrent effects finish depends on timing, so their actions can be received
    /// in any order. The actions of one effect must be received in order, and so must all actions of
    /// `Effect.send` and `Effect.sequence`, in the order their effects were started.
    ///
    /// - If `action` arrives, it is applied through the reducer, which starts the effect
    ///   it returns, and the assert closure is checked as in `send`: from the state before the action,
    ///   with every change asserted. Actions are compared as described in `TestStore`.
    /// - If only different actions arrive, one failure names `action` and the oldest of them. It is
    ///   reported once no effect is running any more, or at the timeout. That oldest action is still
    ///   applied once and recorded in the transcript, but the state is not compared.
    /// - If no action arrives in time, one failure is reported. Nothing is applied, the state is left
    ///   as it was, and no step is recorded.
    ///
    /// Failures are reported as described in `TestStore`, and the location parameters default to the
    /// call site.
    ///
    /// - Parameters:
    ///   - action: The action to receive
    ///   - timeout: The longest time, in seconds, to wait for an action. Defaults to 2.
    ///   - assert: A closure that asserts the expected state change
    ///   - fileID: The file ID of the call, reported on failure
    ///   - filePath: The file path of the call, reported on failure
    ///   - line: The line of the call, reported on failure
    ///   - column: The column of the call, reported on failure
    /// - Returns: Self for method chaining
    @MainActor
    public func receive(
        _ action: Action,
        timeout: TimeInterval = 2,
        assert: @escaping (inout State) -> Void,
        fileID: StaticString = #fileID,
        filePath: StaticString = #filePath,
        line: UInt = #line,
        column: UInt = #column
    ) async -> TestStore<State, Action> {
        // Take the expected action, or wait for it. A different one means it did not arrive.
        let taken = await store.takeHeldAction(timeout: timeout) { valuesAreEqual($0, action) }
        guard let arrived = taken else {
            reportFailure(
                "Expected to receive \(action), but no action arrived within \(timeout) seconds",
                fileID: fileID, filePath: filePath, line: line, column: column
            )
            return self
        }

        // The state just before the action is where the expected state starts. It is read after the
        // wait, so it includes any `send` made while waiting.
        let previousState = await store.state

        // Apply the arrived action once, then check it against the expected one
        store.send(arrived)
        let newState: State
        if valuesAreEqual(arrived, action) {
            var expectedState = previousState
            assert(&expectedState)
            newState = await verifiedState(
                expected: expectedState, fileID: fileID, filePath: filePath, line: line, column: column
            )
        } else {
            reportFailure(
                "Expected to receive \(action), but received \(arrived)",
                fileID: fileID, filePath: filePath, line: line, column: column
            )
            newState = await store.state
        }
        recordStep(.receive, arrived, previousState: previousState, newState: newState)
        return self
    }

    /// Finishes the test and returns the transcript
    ///
    /// Actions that effects sent and that were never received are not failures. `finish` does not
    /// report them, and they are not part of the transcript.
    ///
    /// - Returns: The test transcript
    public func finish() -> TestTranscript<State, Action> {
        return TestTranscript(steps: transcript)
    }

    /// Gets the current state of the test store
    public var state: State {
        return currentState
    }

    /// Gets the test transcript so far
    public var currentTranscript: TestTranscript<State, Action> {
        return TestTranscript(steps: transcript)
    }

    // MARK: - Private Helpers

    /// Reports a failed assertion to `onFailure`, synchronously, from the calling `send` or `receive`.
    /// Without `onFailure` there is no way to reach the running test, so the process stops instead.
    @MainActor
    private func reportFailure(
        _ message: String,
        fileID: StaticString,
        filePath: StaticString,
        line: UInt,
        column: UInt
    ) {
        guard let onFailure else {
            fatalError(
                "\(message). No onFailure handler was set, so the process stops here. "
                    + "Pass onFailure to TestStore.init to report this failure to your test instead."
            )
        }
        onFailure(TestStoreFailure(
            message: message, fileID: fileID, filePath: filePath, line: line, column: column
        ))
    }

    /// Reports a mismatch between the expected and the actual state, and returns the actual state.
    @MainActor
    private func verifiedState(
        expected expectedState: State,
        fileID: StaticString,
        filePath: StaticString,
        line: UInt,
        column: UInt
    ) async -> State {
        let actualState = await store.state
        if !valuesAreEqual(expectedState, actualState) {
            reportFailure(
                failureMessage(expected: expectedState, actual: actualState),
                fileID: fileID, filePath: filePath, line: line, column: column
            )
        }
        return actualState
    }

    private func failureMessage(expected: State, actual: State) -> String {
        return "State assertion failed. Expected: \(expected), Actual: \(actual)"
    }

    /// Records a step, and makes its new state the current state.
    @MainActor
    private func recordStep(
        _ type: TestStep<State, Action>.StepType,
        _ action: Action,
        previousState: State,
        newState: State
    ) {
        transcript.append(TestStep(
            type: type,
            action: action,
            previousState: previousState,
            newState: newState,
            timestamp: Date()
        ))
        currentState = newState
    }
}

/// Compares with `==` when `Value` is Equatable at run time, otherwise by `String(describing:)`.
/// Used for states and for actions.
private func valuesAreEqual<Value>(_ lhs: Value, _ rhs: Value) -> Bool {
    if let lhsEquatable = lhs as? any Equatable, let rhsEquatable = rhs as? any Equatable {
        return isEqual(lhsEquatable, rhsEquatable)
    }
    return String(describing: lhs) == String(describing: rhs)
}

/// Opens the existential `lhs` to its concrete type, so that `==` can be used on it.
private func isEqual<Value: Equatable>(_ lhs: Value, _ rhs: any Equatable) -> Bool {
    guard let rhs = rhs as? Value else { return false }
    return lhs == rhs
}
