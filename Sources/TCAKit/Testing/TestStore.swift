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
/// States are compared with `==` when `State` is Equatable at run time, and otherwise by their
/// `String(describing:)` text, which a custom description can leave incomplete.
///
/// ## Failed assertions
///
/// When the state after `send` or `receive` doesn't match the assertion, TestStore reports the
/// failure to the `onFailure` handler passed to `init`. It calls the handler once, synchronously,
/// from the failing call, and then returns normally, so the test and the other tests go on. The
/// handler gets a `TestStoreFailure` with the expected and the actual state and the location of
/// the failing call. After a failure, `state` and the recorded step hold the store's actual state.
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
    }

    /// Sends an action and asserts the resulting state change
    ///
    /// The assert closure is applied to the state from before the action, and the result must
    /// equal the actual state. Every change the action makes must be asserted; an empty closure
    /// asserts that nothing changed. States are compared as described in `TestStore`.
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

        // Record the test step
        let step = TestStep<State, Action>(
            type: .send,
            action: action,
            previousState: previousState,
            newState: newState,
            timestamp: Date()
        )
        transcript.append(step)

        currentState = newState
        return self
    }

    /// Receives an action (typically from an effect) and asserts the resulting state change
    ///
    /// The action is sent to the store here, in place of the effect that would have sent it.
    /// Every unfinished effect without a cancellation id is cancelled and its action dropped,
    /// so that the action isn't applied again. This can't undo an effect that has already sent
    /// its action, and it doesn't stop effects that have a cancellation id.
    ///
    /// The assert closure is applied to the state from before the action, and the result must
    /// equal the actual state. Every change the action makes must be asserted; an empty closure
    /// asserts that nothing changed. States are compared as described in `TestStore`.
    ///
    /// If the assertion fails, the failure is reported to `onFailure`, or the process stops
    /// if there is no `onFailure`. The location parameters default to the call site.
    ///
    /// - Parameters:
    ///   - action: The action to receive
    ///   - assert: A closure that asserts the expected state change
    ///   - fileID: The file ID of the call, reported on failure
    ///   - filePath: The file path of the call, reported on failure
    ///   - line: The line of the call, reported on failure
    ///   - column: The column of the call, reported on failure
    /// - Returns: Self for method chaining
    @MainActor
    public func receive(
        _ action: Action,
        assert: @escaping (inout State) -> Void,
        fileID: StaticString = #fileID,
        filePath: StaticString = #filePath,
        line: UInt = #line,
        column: UInt = #column
    ) async -> TestStore<State, Action> {
        // The state just before the action is where the expected state starts
        let previousState = await store.state

        // Send the action to the store, instead of the effect it stands for
        store.discardEffectsWithoutID()
        store.send(action)

        var expectedState = previousState
        assert(&expectedState)
        let newState = await verifiedState(
            expected: expectedState, fileID: fileID, filePath: filePath, line: line, column: column
        )

        // Record the test step
        let step = TestStep<State, Action>(
            type: .receive,
            action: action,
            previousState: previousState,
            newState: newState,
            timestamp: Date()
        )
        transcript.append(step)

        currentState = newState
        return self
    }

    /// Finishes the test and returns the transcript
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
    private func reportFailure(_ failure: TestStoreFailure) {
        guard let onFailure else {
            fatalError(
                "\(failure.message). No onFailure handler was set, so the process stops here. "
                    + "Pass onFailure to TestStore.init to report this failure to your test instead."
            )
        }
        onFailure(failure)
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
        if !areStatesEqual(expectedState, actualState) {
            reportFailure(TestStoreFailure(
                message: failureMessage(expected: expectedState, actual: actualState),
                fileID: fileID,
                filePath: filePath,
                line: line,
                column: column
            ))
        }
        return actualState
    }

    private func failureMessage(expected: State, actual: State) -> String {
        return "State assertion failed. Expected: \(expected), Actual: \(actual)"
    }

    /// Compares with `==` when `State` is Equatable at run time, otherwise by description.
    private func areStatesEqual(_ lhs: State, _ rhs: State) -> Bool {
        if let lhsEquatable = lhs as? any Equatable, let rhsEquatable = rhs as? any Equatable {
            return Self.isEqual(lhsEquatable, rhsEquatable)
        }
        return String(describing: lhs) == String(describing: rhs)
    }

    /// Opens the existential `lhs` to its concrete type, so that `==` can be used on it.
    private static func isEqual<Value: Equatable>(_ lhs: Value, _ rhs: any Equatable) -> Bool {
        guard let rhs = rhs as? Value else { return false }
        return lhs == rhs
    }
}

// MARK: - Test Transcript

/// A transcript of test steps for debugging and documentation
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
public struct TestTranscript<State, Action> {
    public let steps: [TestStep<State, Action>]

    public init(steps: [TestStep<State, Action>]) {
        self.steps = steps
    }

    /// Returns a human-readable description of the test transcript
    public var description: String {
        var result = "Test Transcript:\n"
        for (index, step) in steps.enumerated() {
            result += "\(index + 1). \(step.description)\n"
        }
        return result
    }
}

// MARK: - Test Step

/// A single step in a test transcript
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
public struct TestStep<State, Action> {
    public enum StepType {
        case send
        case receive
    }

    public let type: StepType
    public let action: Action
    public let previousState: State
    public let newState: State
    public let timestamp: Date

    public init(
        type: StepType,
        action: Action,
        previousState: State,
        newState: State,
        timestamp: Date
    ) {
        self.type = type
        self.action = action
        self.previousState = previousState
        self.newState = newState
        self.timestamp = timestamp
    }

    /// Returns a human-readable description of this test step
    public var description: String {
        let actionType = type == .send ? "Send" : "Receive"
        return "\(actionType) \(action) - State: \(previousState) → \(newState)"
    }
}
