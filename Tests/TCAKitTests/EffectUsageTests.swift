//  EffectUsageTests.swift
//  tca-kit

import Combine
import Foundation
import Testing
import TCAKit

// MARK: - The example feature

/// The state of the example feature. `applied` lists every action its reducers handled, in order.
private struct FeedState: Equatable {
    var applied: [FeedAction] = []
}

/// The actions of the example feature. `start` starts three effects at once. The others are sent by those
/// effects, or by the test to cancel the task effect or to mark a point in time.
private enum FeedAction: Equatable {
    case start
    case sequenceFirst
    case sequenceSecond
    case published
    case taskFinished(String)
    case cancelTask
    case requestSentinel
    case sentinel
}

/// The state of an app that holds the feature. A scoped store is made from it.
private struct AppState: Equatable {
    var feed = FeedState()
}

/// The cancellation id of the task effect
private enum FeedEffectID: Hashable { case task }

/// The value that the task effect sends
private let taskResult = "done"

// MARK: - Gates that the test controls

/// A gate that the task effect waits on. The test opens it. A cancelled wait ends with `CancellationError`,
/// so a cancelled task sends nothing. `waitHasEnded` turns true once the wait is over, either way.
private final class FeedGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen: Bool
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var hasEnded = false

    init(isOpen: Bool) {
        self.isOpen = isOpen
    }

    var waitHasEnded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasEnded
    }

    func open() {
        lock.lock()
        isOpen = true
        let pending = Array(waiters.values)
        waiters = [:]
        lock.unlock()
        pending.forEach { $0.resume() }
    }

    func wait() async throws {
        defer { markEnded() }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if isOpen {
                    lock.unlock()
                    continuation.resume()
                } else if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[id] = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            self.cancelWaiter(id)
        }
    }

    private func cancelWaiter(_ id: UUID) {
        lock.lock()
        let continuation = waiters.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    private func markEnded() {
        lock.lock()
        hasEnded = true
        lock.unlock()
    }
}

/// The gates of the feature's effects. The publisher effect sends its action once `publisher` holds `true`.
/// A subject replays its latest value, so a subscription made later still sees it.
private final class FeedGates {
    let publisher: CurrentValueSubject<Bool, Never>
    let task: FeedGate

    init(publisherOpen: Bool, taskOpen: Bool) {
        publisher = CurrentValueSubject(publisherOpen)
        task = FeedGate(isOpen: taskOpen)
    }
}

/// Collects the values of a subscription. A subscription may deliver on any thread, so the values are locked.
private final class ValueLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [FeedState] = []

    var values: [FeedState] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func append(_ value: FeedState) {
        lock.lock()
        stored.append(value)
        lock.unlock()
    }
}

// MARK: - Reducers

/// Records every action in `applied`, so that a test can see each action the reducers handled
private let recordAction: Reducer<FeedState, FeedAction> = { state, action, _ in
    state.applied.append(action)
    return .none
}

/// On `start`, returns a sequence of two actions
private let startSequence: Reducer<FeedState, FeedAction> = { _, action, _ in
    guard action == .start else { return .none }
    return .sequence([.sequenceFirst, .sequenceSecond])
}

/// On `start`, returns a publisher effect with no cancellation id. It sends `published` once its gate opens.
private func startPublisher(_ gates: FeedGates) -> Reducer<FeedState, FeedAction> {
    { _, action, _ in
        guard action == .start else { return .none }
        return gates.publisher
            .filter { $0 }
            .map { _ in FeedAction.published }
            .eraseToEffect()
    }
}

/// On `start`, returns a task effect with a cancellation id. It sends `taskFinished` once its gate opens.
private func startTask(_ gates: FeedGates) -> Reducer<FeedState, FeedAction> {
    { _, action, _ in
        guard action == .start else { return .none }
        return Effect.task(
            operation: { () async throws -> String in
                try await gates.task.wait()
                return taskResult
            },
            transform: { FeedAction.taskFinished($0) }
        )
        .cancellable(id: FeedEffectID.task)
    }
}

/// On `cancelTask`, cancels the task effect by its id
private let cancelTask: Reducer<FeedState, FeedAction> = { _, action, _ in
    guard action == .cancelTask else { return .none }
    return .cancel(id: FeedEffectID.task)
}

/// On `requestSentinel`, sends `sentinel`. Once a test has seen `sentinel`, every action sent before it has
/// been applied, so a check made then cannot miss an earlier action.
private let sendSentinel: Reducer<FeedState, FeedAction> = { _, action, _ in
    guard action == .requestSentinel else { return .none }
    return .send(.sentinel)
}

/// The feature's reducer. Each small reducer handles its own part. `combine` runs them all on every action and
/// combines their effects, so one `start` returns a sequence, a publisher effect and a task effect together.
private func makeFeedReducer(_ gates: FeedGates) -> Reducer<FeedState, FeedAction> {
    ReducerUtilities.combine(
        recordAction,
        startSequence,
        startPublisher(gates),
        startTask(gates),
        cancelTask,
        sendSentinel
    )
}

/// The app's reducer. It runs the feature on the feature's part of the app state.
private func makeAppReducer(_ gates: FeedGates) -> Reducer<AppState, FeedAction> {
    let feedReducer = makeFeedReducer(gates)
    return { state, action, dependencies in
        feedReducer(&state.feed, action, dependencies)
    }
}

/// `Effect` has no public `map`, so the parent store uses the feature's action type too. The scoped store
/// then passes each action through, and `scope(state:action:toLocalAction:)` localizes its effects.
private func embedFeedAction(_ action: FeedAction) -> FeedAction { action }
private func localizeFeedAction(_ action: FeedAction) -> FeedAction? { action }

// MARK: - Test helpers

/// Reports each failed TestStore assertion to Swift Testing, at the line of the failing call
private func recordFailure(_ failure: TestStoreFailure) {
    let location = SourceLocation(
        fileID: String(describing: failure.fileID), filePath: String(describing: failure.filePath),
        line: Int(failure.line), column: Int(failure.column)
    )
    Issue.record(Comment(rawValue: failure.message), sourceLocation: location)
}

/// Which store a test uses: a plain store of the feature, or a store scoped from a parent store
enum EffectUsageStoreKind: CaseIterable { case plain, scoped }

/// The store under test. A scoped store already keeps its parent alive, and the harness holds it as well.
@MainActor
private struct Harness {
    let parent: Store<AppState, FeedAction>?
    let store: Store<FeedState, FeedAction>
}

@MainActor
private func makeHarness(_ kind: EffectUsageStoreKind, _ gates: FeedGates) -> Harness {
    switch kind {
    case .plain:
        let store = Store(
            initialState: FeedState(),
            reducer: makeFeedReducer(gates),
            dependencies: Dependencies.test
        )
        return Harness(parent: nil, store: store)
    case .scoped:
        let parent = Store(
            initialState: AppState(),
            reducer: makeAppReducer(gates),
            dependencies: Dependencies.test
        )
        let child = parent.scope(state: \.feed, action: embedFeedAction, toLocalAction: localizeFeedAction)
        return Harness(parent: parent, store: child)
    }
}

/// Waits until `condition` holds, checking every millisecond for up to five seconds. It returns at once when it holds.
@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return condition()
}

/// How many times `action` is in `applied`
private func count(of action: FeedAction, in applied: [FeedAction]) -> Int { applied.filter { $0 == action }.count }

/// Checks what `start` delivers when every effect runs: the start, the two sequence actions in order, and one
/// each of the publisher's and the task's actions. The publisher and the task may arrive in either order.
private func expectStartDelivered(_ applied: [FeedAction]) {
    #expect(applied.count == 5)
    #expect(applied.first == .start)
    #expect(applied.filter { $0 == .sequenceFirst || $0 == .sequenceSecond } == [.sequenceFirst, .sequenceSecond])
    #expect(count(of: .published, in: applied) == 1)
    #expect(count(of: .taskFinished(taskResult), in: applied) == 1)
}

// MARK: - Tests

@Suite struct EffectUsageTests {

    @Test(arguments: EffectUsageStoreKind.allCases) @MainActor
    func storeDeliversEveryActionOfTheCombinedEffect(_ kind: EffectUsageStoreKind) async {
        let store = makeHarness(kind, FeedGates(publisherOpen: true, taskOpen: true)).store

        store.send(.start)

        #expect(await waitUntil { store.state.applied.count == 5 })
        expectStartDelivered(store.state.applied)
    }

    @Test @MainActor
    func testStoreReceivesEveryActionAndAssertsEveryChange() async {
        // Both effects that run concurrently wait for the test, so the test decides the order of arrival
        let gates = FeedGates(publisherOpen: false, taskOpen: false)
        let store = TestStore(
            initialState: FeedState(),
            reducer: makeFeedReducer(gates),
            dependencies: Dependencies.test,
            onFailure: recordFailure
        )

        _ = await store.send(.start) { $0.applied = [.start] }
        // Only the sequence can send until a gate opens, so its two actions arrive in order
        _ = await store.receive(.sequenceFirst) { $0.applied.append(.sequenceFirst) }
        _ = await store.receive(.sequenceSecond) { $0.applied.append(.sequenceSecond) }
        gates.publisher.send(true)
        _ = await store.receive(.published) { $0.applied.append(.published) }
        gates.task.open()
        _ = await store.receive(.taskFinished(taskResult)) { $0.applied.append(.taskFinished(taskResult)) }

        #expect(store.state.applied.count == 5)
        #expect(store.currentTranscript.steps.count == 5)
    }

    @Test(arguments: EffectUsageStoreKind.allCases) @MainActor
    func cancellingTheTaskIdStopsOnlyTheTaskEffect(_ kind: EffectUsageStoreKind) async {
        let gates = FeedGates(publisherOpen: true, taskOpen: false)
        let store = makeHarness(kind, gates).store

        store.send(.start)
        #expect(await waitUntil { store.state.applied.count == 4 })

        store.send(.cancelTask)
        // The task's wait ends by cancellation, so its operation is over. It can't send an action now.
        #expect(await waitUntil { gates.task.waitHasEnded })
        store.send(.requestSentinel)
        #expect(await waitUntil { store.state.applied.contains(.sentinel) })

        let applied = store.state.applied
        #expect(applied.count == 7)
        #expect(!applied.contains(.taskFinished(taskResult)))
        #expect(count(of: .sequenceFirst, in: applied) == 1)
        #expect(count(of: .sequenceSecond, in: applied) == 1)
        #expect(count(of: .published, in: applied) == 1)
    }

    @Test(arguments: EffectUsageStoreKind.allCases) @MainActor
    func sendingTwiceInOneTurnDeliversBothSendsSequenceAndPublisherActions(_ kind: EffectUsageStoreKind) async {
        let store = makeHarness(kind, FeedGates(publisherOpen: true, taskOpen: false)).store

        // Nothing has run yet, so the second send cancels the first send's id-less effects before they start.
        // Those effects must still deliver their actions.
        store.send(.start)
        store.send(.start)

        let delivered = await waitUntil {
            let applied = store.state.applied
            return count(of: .sequenceFirst, in: applied) == 2
                && count(of: .sequenceSecond, in: applied) == 2
                && count(of: .published, in: applied) == 2
        }
        #expect(delivered)
    }

    @Test @MainActor
    func stateChangesPublisherSendsTheInitialStateThenEachAppliedAction() async {
        let store = makeHarness(.plain, FeedGates(publisherOpen: true, taskOpen: true)).store
        let log = ValueLog()
        let subscription = store.stateChangesPublisher.sink { log.append($0) }

        store.send(.start)
        #expect(await waitUntil { store.state.applied.count == 5 && log.values.count == 6 })

        // The sentinel is the last action, so once its value arrives, every earlier value has too
        store.send(.requestSentinel)
        #expect(await waitUntil { log.values.count == 8 })
        #expect(log.values.map { $0.applied.count } == Array(0...7))
        subscription.cancel()
    }

    @Test @MainActor
    func parentAndScopedStoreAreDeallocatedAfterTheirEffectsEnd() async {
        let gates = FeedGates(publisherOpen: true, taskOpen: true)
        var parent: Store<AppState, FeedAction>? = Store(
            initialState: AppState(),
            reducer: makeAppReducer(gates),
            dependencies: Dependencies.test
        )
        var child: Store<FeedState, FeedAction>? = parent!.scope(
            state: \.feed,
            action: embedFeedAction,
            toLocalAction: localizeFeedAction
        )
        weak var weakParent = parent
        weak var weakChild = child

        child!.send(.start)
        let ended = await waitUntil {
            child!.state.applied.count == 5 && gates.task.waitHasEnded
        }
        #expect(ended)

        child = nil
        parent = nil
        #expect(await waitUntil { weakChild == nil && weakParent == nil })
    }
}
