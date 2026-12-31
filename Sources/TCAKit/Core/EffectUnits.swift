//  EffectUnits.swift
//  tca-kit

import Foundation

// MARK: - Combined effects (for Store integration)

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
extension Effect {
    /// Combines effects into one. `.none` effects are left out. With no effects left the result is
    /// `.none`, and with exactly one it is that effect itself.
    static func combined(_ effects: [Effect<Action>]) -> Effect<Action> {
        let live = effects.filter { !$0.isNone }
        if live.count < 2 {
            return live.first ?? Effect.none
        }
        return Effect(operation: { _ in }, parts: live)
    }

    /// The single effects that make up this effect, in the order they were combined.
    var leaves: [Effect<Action>] {
        parts.isEmpty ? [self] : parts.flatMap(\.leaves)
    }

    /// The units the Store starts or applies, in order. A combined effect with an id is one unit.
    /// `.none` gives no units.
    ///
    /// Effects that come from one combined effect and have the same id are merged into one unit, so they
    /// are tracked together and do not cancel or untrack each other. The effects without an id are merged
    /// in the same way, and take the single id-less slot together. A cancellation request stays a unit of
    /// its own, and only stops the effects before it: effects with its id that follow it form a new unit.
    func storeUnits() -> [Effect<Action>] {
        if isNone { return [] }
        if parts.isEmpty || cancellationId != nil { return [self] }

        var groups: [[Effect<Action>]] = []
        var groupIndices: [AnyHashable?: Int] = [:]
        for unit in parts.flatMap({ $0.storeUnits() }) {
            if unit.isCancellationRequest {
                groupIndices.removeValue(forKey: unit.cancellationId)
                groups.append([unit])
            } else if let index = groupIndices[unit.cancellationId] {
                groups[index].append(unit)
            } else {
                groupIndices[unit.cancellationId] = groups.count
                groups.append([unit])
            }
        }
        return groups.map { Effect.merged($0) }
    }

    /// Merges effects that share an id, or that all have none, into one unit. The unit cancels an
    /// in-flight effect with its id if any of the effects asks for that.
    private static func merged(_ units: [Effect<Action>]) -> Effect<Action> {
        if units.count == 1 { return units[0] }
        return Effect(
            operation: { _ in },
            parts: units,
            cancellationId: units.first?.cancellationId,
            cancelInFlight: units.contains { $0.cancelInFlight }
        )
    }
}
