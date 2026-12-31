//  StoreEffects.swift
//  tca-kit
//
//  Created by Amit Sen on 2024-12-19.
//  © 2024 Coding With Amit. All rights reserved.

import Foundation

/// Holds the tasks of one started effect, so the store can stop its operation and its delivery
/// separately. Internal only.
final class TaskBox {
    /// Sends the effect's actions to the store, one at a time, in order
    var task: Task<Void, Never>?

    /// Runs the effect's operation and produces its actions
    var producer: Task<Void, Never>?

    /// The effect's actions must not be sent, whether or not its operation stops.
    var isDiscarded = false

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

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
extension Store {
    /// Cancels every unfinished effect that has no cancellation id and drops its action, even
    /// if its operation ignores the cancellation. For `TestStore`, which sends those actions itself.
    func discardEffectsWithoutID() {
        for box in effectBoxes {
            box.cancelOperation()
            box.isDiscarded = true
        }
        effectBoxes = []
    }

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

    /// Stops the in-flight effect with the given id, if any, and stops tracking it.
    @MainActor
    private func cancelTracked(id: AnyHashable) {
        inflightTasksByID[id]?.cancelAll()
        inflightTasksByID[id] = nil
    }

    /// Runs a unit in a producer task, and sends each action it yields from a delivery task.
    /// The delivery task holds the store until the stream ends, so a running effect keeps the
    /// store alive and its actions are still sent after the last outside reference is dropped.
    @MainActor
    private func launch(_ unit: Effect<Action>) -> TaskBox {
        let box = TaskBox()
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
                if cancelledByID || box.isDiscarded { break }

                // The delivery task is on the main actor, so nothing can cancel it between the
                // check and the send.
                send(action)
            }

            effectBoxes.removeAll { $0 === box }

            // Cleanup when finished, only if the entry is still this effect
            if let id = unit.cancellationId, inflightTasksByID[id] === box {
                inflightTasksByID[id] = nil
            }
        }
        return box
    }
}
