//  StoreEffects.swift
//  tca-kit
//
//  Created by Amit Sen on 2024-12-19.
//  © 2024 Coding With Amit. All rights reserved.

import Foundation

/// Holds the tasks of one started effect, so the store can stop its operation and its delivery
/// separately. Internal only.
final class TaskBox {
    /// The cancellation id the effect was started with, if any
    let cancellationId: AnyHashable?

    /// Sends the effect's actions to the store, one at a time, in order
    var task: Task<Void, Never>?

    /// Runs the effect's operation and produces its actions
    var producer: Task<Void, Never>?

    /// Whether the delivery task has finished, so it takes no more actions from the operation
    var hasEnded = false

    init(cancellationId: AnyHashable?) {
        self.cancellationId = cancellationId
    }

    /// Asks the operation to stop. The actions it produces are still sent.
    func cancelOperation() {
        producer?.cancel()
    }

    /// Stops the operation and drops every action not yet sent.
    func cancelAll() {
        producer?.cancel()
        task?.cancel()
    }
}

/// An action that an effect produced while the store holds effect actions (see `Store.holdsEffectActions`)
struct HeldEffectAction<Action> {
    let action: Action

    /// The effect that produced the action. Cancelling that effect by id drops the action.
    let origin: TaskBox

    /// Which of the origin's concurrent parts produced the action, or nil for an action that was ready
    /// when its effect started (see `Effect.immediateActions`)
    let part: Int?

    /// The actions of one line arrive in a fixed order. The order between lines depends on timing.
    /// All actions that were ready when their effects started are in one line, the one with no origin.
    var line: HeldActionLine {
        HeldActionLine(origin: part == nil ? nil : ObjectIdentifier(origin), part: part)
    }
}

/// Identifies held actions that arrive in a fixed order (see `HeldEffectAction.line`)
struct HeldActionLine: Hashable {
    let origin: ObjectIdentifier?
    let part: Int?
}

/// A caller of `Store.takeHeldAction` waiting for the held actions to change. It is resumed once, when
/// an action arrives, an effect ends or its timer runs out. Internal only.
@MainActor
final class ArrivalWaiter {
    private var continuation: CheckedContinuation<Void, Never>?
    private var timer: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    /// Whether the waiter has already been resumed
    var isFinished: Bool {
        continuation == nil
    }

    /// Resumes the waiter after `seconds`, unless it has already been resumed
    func startTimer(seconds: TimeInterval) {
        timer = Task { @MainActor in
            try? await Task.sleep(nanoseconds: timeoutNanoseconds(seconds))
            self.finish()
        }
    }

    /// Resumes the waiter and stops its timer. Does nothing if it was already resumed.
    func finish() {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        timer = nil
        continuation.resume()
    }
}

/// Converts seconds to nanoseconds, clamped to the range from zero to one day
private func timeoutNanoseconds(_ seconds: TimeInterval) -> UInt64 {
    UInt64(min(max(seconds, 0), 86_400) * 1_000_000_000)
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
extension Store {
    /// Starts one unit of an effect, or applies it when it is a cancellation request.
    @MainActor
    func startUnit(_ unit: Effect<Action>) {
        if unit.isCancellationRequest, let id = unit.cancellationId {
            cancelTracked(id: id)
            return
        }

        if let id = unit.cancellationId {
            if unit.cancelInFlight {
                cancelTracked(id: id)
            }
        } else {
            // Starting a new effect without an id asks the previous one without an id to stop
            effectBoxes.last?.cancelOperation()
        }

        let box = launch(unit)
        if let id = unit.cancellationId {
            inflightTasksByID[id] = box
        } else {
            effectBoxes.append(box)
        }
    }

    /// Stops the in-flight effect with the given id, if any, drops its held actions, and stops tracking it.
    @MainActor
    private func cancelTracked(id: AnyHashable) {
        if let box = inflightTasksByID[id] {
            box.cancelAll()
            heldActions.removeAll { $0.origin === box }
        }
        inflightTasksByID[id] = nil
    }

    /// Starts a unit, and passes each action it yields from a delivery task, to the store or, while
    /// `holdsEffectActions` is set, to the held actions.
    ///
    /// Both tasks hold the store weakly until they begin, and the delivery task then holds it until the
    /// effect ends. So a running effect keeps the store alive, and its actions are still sent after the
    /// last outside reference is dropped. An effect that has not begun when the store is deallocated never
    /// runs, which ends a chain of effects that each start the next one, such as a poll, unless another
    /// running effect still holds the store.
    ///
    /// The actions that are ready when the unit starts are sent first, by the delivery task alone and
    /// without suspending. Delivery tasks begin on the main actor in the order they were created, so
    /// units started one after another send these actions in that order.
    @MainActor
    private func launch(_ unit: Effect<Action>) -> TaskBox {
        let box = TaskBox(cancellationId: unit.cancellationId)
        let leaves = unit.leaves
        let ready = leaves.compactMap(\.immediateActions).flatMap { $0 }
        let toRun = leaves.filter { $0.immediateActions == nil }
        let stream = produce(toRun, in: box)
        runningEffectCount += 1

        box.task = Task { @MainActor [weak self] in
            guard let self else { return }

            // Checked before each action, because the reducer may have cancelled this id while
            // handling an earlier one. Only a cancellation by id drops the rest. An effect
            // without an id is not cancelled here, so its actions still arrive.
            // The delivery task is on the main actor, so nothing can cancel it between the
            // check and the send.
            func isCancelledByID() -> Bool { unit.cancellationId != nil && Task.isCancelled }

            for makeAction in ready {
                if isCancelledByID() { break }
                if let action = makeAction() {
                    accept(HeldEffectAction(action: action, origin: box, part: nil))
                }
            }
            if let stream {
                var running = toRun.count
                for await (part, actions) in stream {
                    running -= 1
                    for action in actions {
                        if isCancelledByID() { break }
                        accept(HeldEffectAction(action: action, origin: box, part: part))
                    }
                    // Ends without suspending again after the last action, so that this task lets go of the
                    // store before an effect that the action started begins.
                    if running == 0 || isCancelledByID() { break }
                }
            }

            box.hasEnded = true
            runningEffectCount -= 1
            effectBoxes.removeAll { $0 === box }

            // Cleanup when finished, only if the entry is still this effect
            releaseIfFinished(box)
            wakeArrivalWaiters()
        }
        return box
    }

    /// Runs effects concurrently in the producer task of `box`. The stream has one element for each
    /// effect, when it ends: its index and its actions, of which there is at most one, because an effect
    /// with more has them ready (see `Effect.immediateActions`). Returns nil, and starts no task, if there
    /// are no effects.
    @MainActor
    private func produce(_ effects: [Effect<Action>], in box: TaskBox) -> AsyncStream<(Int, [Action])>? {
        if effects.isEmpty { return nil }
        return AsyncStream { continuation in
            box.producer = Task { @MainActor [weak self] in
                guard self != nil else { return continuation.finish() }
                await withTaskGroup(of: Void.self) { group in
                    for (index, effect) in effects.enumerated() {
                        group.addTask {
                            let actions = await effect.collectAll()
                            continuation.yield((index, actions))
                        }
                    }
                }
                continuation.finish()
            }
        }
    }

    /// Sends an action that an effect produced or, while `holdsEffectActions` is set, holds it.
    @MainActor
    private func accept(_ produced: HeldEffectAction<Action>) {
        if holdsEffectActions {
            holdEffectAction(produced)
        } else {
            send(produced.action)
        }
    }

    /// Stops tracking a finished effect under its id, once none of its held actions are left.
    @MainActor
    private func releaseIfFinished(_ box: TaskBox) {
        guard box.hasEnded, !heldActions.contains(where: { $0.origin === box }) else { return }
        if let id = box.cancellationId, inflightTasksByID[id] === box {
            inflightTasksByID[id] = nil
        }
    }

    /// Appends an action that an effect produced, and wakes the callers waiting for one.
    @MainActor
    func holdEffectAction(_ held: HeldEffectAction<Action>) {
        heldActions.append(held)
        wakeArrivalWaiters()
    }

    /// Resumes every caller waiting in `takeHeldAction`, so that it looks at the held actions again.
    @MainActor
    private func wakeArrivalWaiters() {
        let waiters = arrivalWaiters
        arrivalWaiters = []
        waiters.forEach { $0.finish() }
    }

    /// Takes the held action that matches `isExpected`, or waits up to `timeout` seconds for it to arrive.
    ///
    /// Actions that arrive in a fixed order are only taken in that order: an action does not match while
    /// an earlier one of its line is held (see `HeldEffectAction.line`). The order between concurrent
    /// effects depends on timing, so the expected action may be taken before an older one of another line.
    ///
    /// If only other actions are held, the oldest of them is taken once no effect is running, because the
    /// expected action can then no longer arrive, or at the timeout.
    ///
    /// The wait suspends the caller and does not block the main actor. Every time it ends, the held actions
    /// are looked at again, so an action that arrives just as the time runs out is still taken, and one
    /// that was dropped meanwhile, because its effect was cancelled by id, is not. Taking the last held
    /// action of a finished effect stops tracking that effect's id.
    ///
    /// - Parameters:
    ///   - timeout: The number of seconds to wait for the action
    ///   - isExpected: Whether an action is the one the caller waits for
    /// - Returns: The action taken, or nil if no action is held when the time runs out
    @MainActor
    func takeHeldAction(timeout: TimeInterval, matching isExpected: (Action) -> Bool) async -> Action? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let index = heldActionIndex(matching: isExpected) { return removeHeldAction(at: index) }

            let remaining = deadline.timeIntervalSinceNow
            let canStillArrive = heldActions.isEmpty || runningEffectCount > 0
            guard remaining > 0, canStillArrive else { break }
            await waitForArrival(timeout: remaining)
        }
        return heldActions.isEmpty ? nil : removeHeldAction(at: 0)
    }

    /// The index of the first held action that matches and has no earlier action of its line held.
    @MainActor
    private func heldActionIndex(matching isExpected: (Action) -> Bool) -> Int? {
        var passedLines: Set<HeldActionLine> = []
        return heldActions.firstIndex { held in
            passedLines.insert(held.line).inserted && isExpected(held.action)
        }
    }

    @MainActor
    private func removeHeldAction(at index: Int) -> Action {
        let held = heldActions.remove(at: index)
        releaseIfFinished(held.origin)
        return held.action
    }

    /// Waits until a held action arrives, an effect ends or `timeout` seconds pass.
    @MainActor
    private func waitForArrival(timeout: TimeInterval) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waiter = ArrivalWaiter(continuation)
            arrivalWaiters.append(waiter)
            waiter.startTimer(seconds: timeout)
        }
        arrivalWaiters.removeAll { $0.isFinished }
    }
}
