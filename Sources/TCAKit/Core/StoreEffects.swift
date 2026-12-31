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
}

/// A caller of `Store.takeHeldAction` waiting for the next held action. It is resumed once: with
/// `true` when an action arrives, or with `false` when its timer runs out. Internal only.
@MainActor
final class ArrivalWaiter {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var timer: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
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
            self.finish(arrived: false)
        }
    }

    /// Resumes the waiter once and stops its timer. Returns false if it was already resumed.
    @discardableResult
    func finish(arrived: Bool) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        timer?.cancel()
        timer = nil
        continuation.resume(returning: arrived)
        return true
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

    /// Runs a unit in a producer task, and passes each action it yields from a delivery task, to the
    /// store or, while `holdsEffectActions` is set, to the held actions. The delivery task holds the
    /// store until the stream ends, so a running effect keeps the store alive and its actions are
    /// still sent after the last outside reference is dropped.
    @MainActor
    private func launch(_ unit: Effect<Action>) -> TaskBox {
        let box = TaskBox(cancellationId: unit.cancellationId)
        let stream = AsyncStream<Action> { continuation in
            box.producer = Task {
                await unit.deliver { action in _ = continuation.yield(action) }
                continuation.finish()
            }
        }

        box.task = Task {
            for await action in stream {
                // Checked before each action, because the reducer may have cancelled this id while
                // handling an earlier one. Only a cancellation by id drops the rest. An effect
                // without an id is not cancelled here, so its actions still arrive.
                let cancelledByID = unit.cancellationId != nil && Task.isCancelled
                if cancelledByID { break }

                // The delivery task is on the main actor, so nothing can cancel it between the
                // check and the send.
                if holdsEffectActions {
                    holdEffectAction(action, from: box)
                } else {
                    send(action)
                }
            }

            box.hasEnded = true
            effectBoxes.removeAll { $0 === box }

            // Cleanup when finished, only if the entry is still this effect
            releaseIfFinished(box)
        }
        return box
    }

    /// Stops tracking a finished effect under its id, once none of its held actions are left.
    @MainActor
    private func releaseIfFinished(_ box: TaskBox) {
        guard box.hasEnded, !heldActions.contains(where: { $0.origin === box }) else { return }
        if let id = box.cancellationId, inflightTasksByID[id] === box {
            inflightTasksByID[id] = nil
        }
    }

    /// Appends an action that an effect produced, and wakes the oldest caller waiting for one.
    @MainActor
    func holdEffectAction(_ action: Action, from origin: TaskBox) {
        heldActions.append(HeldEffectAction(action: action, origin: origin))
        while let waiter = arrivalWaiters.first {
            arrivalWaiters.removeFirst()
            if waiter.finish(arrived: true) { break }
        }
    }

    /// Takes the oldest held action. If there is none, waits up to `timeout` seconds for one to arrive.
    ///
    /// The wait suspends the caller and does not block the main actor. It returns as soon as an
    /// action arrives. If the arriving action is dropped before the caller resumes, because its effect
    /// was cancelled by id, the wait goes on. Taking the last held action of a finished effect stops
    /// tracking that effect's id.
    ///
    /// - Parameter timeout: The number of seconds to wait for an action
    /// - Returns: The action, or nil if none arrived in time
    @MainActor
    func takeHeldAction(timeout: TimeInterval) async -> Action? {
        let deadline = Date().addingTimeInterval(timeout)
        while heldActions.isEmpty {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0, await waitForArrival(timeout: remaining) else { return nil }
        }
        let held = heldActions.removeFirst()
        releaseIfFinished(held.origin)
        return held.action
    }

    /// Waits until a held action arrives or `timeout` seconds pass. Returns true if an action arrived.
    @MainActor
    private func waitForArrival(timeout: TimeInterval) async -> Bool {
        let arrived = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let waiter = ArrivalWaiter(continuation)
            arrivalWaiters.append(waiter)
            waiter.startTimer(seconds: timeout)
        }
        arrivalWaiters.removeAll { $0.isFinished }
        return arrived
    }
}
