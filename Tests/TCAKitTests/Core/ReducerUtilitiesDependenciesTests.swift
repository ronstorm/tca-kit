//  ReducerUtilitiesDependenciesTests.swift
//  tca-kit

import Foundation
import Testing
@testable import TCAKit

private struct RUDependencyState: Equatable {
    var recordedDate: Date?
    var recordedUUID: UUID?
}

private enum RUDependencyAction: Equatable {
    case trigger
    case ignored
}

private let fixedDependencyDate = Date(timeIntervalSince1970: 1_700_000_000)
private let fixedDependencyUUID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

@Suite struct ReducerUtilitiesDependenciesTests {

    @Test("forAction passes the dependencies it receives to the inner reducer")
    func forActionPassesDependencies() {
        let reducer: Reducer<RUDependencyState, RUDependencyAction> = ReducerUtilities.forAction(
            RUDependencyAction.trigger
        ) { state, _, dependencies in
            state.recordedDate = dependencies.date()
            state.recordedUUID = dependencies.uuid()
            return .none
        }
        let dependencies = Dependencies.mock(
            date: { fixedDependencyDate },
            uuid: { fixedDependencyUUID }
        )
        var state = RUDependencyState()

        _ = reducer(&state, .trigger, dependencies)

        #expect(state.recordedDate == fixedDependencyDate)
        #expect(state.recordedUUID == fixedDependencyUUID)
    }

    @Test("transform passes the dependencies it receives to the inner reducer")
    func transformPassesDependencies() {
        let reducer: Reducer<RUDependencyState, RUDependencyAction> = ReducerUtilities.transform(
            action: { (action: RUDependencyAction) -> Int? in
                action == .trigger ? 1 : nil
            },
            reducer: { state, _, dependencies in
                state.recordedDate = dependencies.date()
                state.recordedUUID = dependencies.uuid()
                return .none
            }
        )
        let dependencies = Dependencies.mock(
            date: { fixedDependencyDate },
            uuid: { fixedDependencyUUID }
        )
        var state = RUDependencyState()

        _ = reducer(&state, .trigger, dependencies)

        #expect(state.recordedDate == fixedDependencyDate)
        #expect(state.recordedUUID == fixedDependencyUUID)
    }
}
