//  StoreScopeLifetimeTests.swift
//  tca-kit

import Combine
import Foundation
import Testing
@testable import TCAKit

/// Which store lifetimes the scope observation keeps alive, and which state it delivers.
@Suite struct StoreScopeLifetimeTests {
    enum ParentAction: Equatable {
        case increment
        case run
    }

    enum ChildAction: Equatable {
        case increment
        case run
    }

    /// The two scope variants under test.
    enum Variant: CaseIterable {
        case plain
        case extracting

        @MainActor
        func makeChild(of parent: Store<Int, ParentAction>) -> Store<Int, ChildAction> {
            switch self {
            case .plain:
                return parent.scope(state: { $0 }, action: StoreScopeLifetimeTests.embed)
            case .extracting:
                return parent.scope(
                    state: { $0 },
                    action: StoreScopeLifetimeTests.embed,
                    toLocalAction: StoreScopeLifetimeTests.extract
                )
            }
        }
    }

    static func embed(_ action: ChildAction) -> ParentAction {
        switch action {
        case .increment: return .increment
        case .run: return .run
        }
    }

    static func extract(_ action: ParentAction) -> ChildAction? {
        switch action {
        case .increment: return .increment
        case .run: return nil
        }
    }

    /// A parent whose state is a counter. `run` returns an effect that sends two increments.
    @MainActor
    private func makeParent() -> Store<Int, ParentAction> {
        Store<Int, ParentAction>(
            initialState: 0,
            reducer: { count, action, _ in
                switch action {
                case .increment:
                    count += 1
                    return .none
                case .run:
                    return .sequence([.increment, .increment])
                }
            },
            dependencies: Dependencies()
        )
    }

    // MARK: - Releasing stores

    @Test(arguments: Variant.allCases) @MainActor
    func releasingParentAndScopedStoreDeallocatesBoth(_ variant: Variant) async {
        var parent: Store<Int, ParentAction>? = makeParent()
        var child: Store<Int, ChildAction>? = variant.makeChild(of: parent!)
        weak var weakParent = parent
        weak var weakChild = child

        parent?.send(.increment)
        // The observation is running once the scoped store shows the change.
        #expect(await waitUntil { child?.state == 1 })

        parent = nil
        child = nil
        #expect(await waitUntil { weakParent == nil && weakChild == nil })
    }

    @Test(arguments: Variant.allCases) @MainActor
    func releasingOnlyTheScopedStoreLeavesParentAlive(_ variant: Variant) async {
        let parent = makeParent()
        var child: Store<Int, ChildAction>? = variant.makeChild(of: parent)
        weak var weakChild = child

        parent.send(.increment)
        #expect(await waitUntil { child?.state == 1 })

        child = nil
        #expect(await waitUntil { weakChild == nil })
        parent.send(.increment)
        #expect(parent.state == 2)
    }

    // MARK: - Delivering state

    @Test(arguments: Variant.allCases) @MainActor
    func severalLaterParentChangesReachTheScopedStore(_ variant: Variant) async {
        let parent = makeParent()
        let child = variant.makeChild(of: parent)

        for expected in 1...3 {
            parent.send(.increment)
            #expect(await waitUntil { child.state == expected })
        }
        parent.send(.increment)
        parent.send(.increment)
        #expect(await waitUntil { child.state == 5 })

        // Later yields must not bring an older state back.
        for _ in 0..<10 { await Task.yield() }
        #expect(child.state == 5)
        #expect(parent.state == 5)
    }

    @Test(arguments: Variant.allCases) @MainActor
    func scopedStateIsCurrentWhenItsOwnSendReturns(_ variant: Variant) {
        let parent = makeParent()
        let child = variant.makeChild(of: parent)

        child.send(.increment)
        #expect(child.state == 1)
        #expect(parent.state == 1)
    }

    @Test @MainActor func sequenceEffectReachesScopedStoreThroughExtractor() async {
        let parent = makeParent()
        let child = Variant.extracting.makeChild(of: parent)

        child.send(.run)
        #expect(await waitUntil { child.state == 2 })
        #expect(parent.state == 2)
    }

    /// `@Published` sends in `willSet`, so a scope made by a synchronous subscriber sees the old
    /// parent state. The scoped store must still catch up to the change once it has been sent.
    @Test(arguments: Variant.allCases) @MainActor
    func scopeCreatedInsideParentStateSinkCatchesUpWithChange(_ variant: Variant) async {
        let parent = makeParent()
        var child: Store<Int, ChildAction>?
        let coordinator = parent.$state.sink { value in
            if value == 1 { child = variant.makeChild(of: parent) }
        }

        parent.send(.increment)
        #expect(parent.state == 1)
        #expect(await waitUntil { child?.state == 1 })
        #expect(child?.state == 1)
        withExtendedLifetime(coordinator) {}
    }

    // MARK: - Helpers

    @MainActor
    private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }
}
