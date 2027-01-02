//  StateFeedReleaseTests.swift
//  tca-kit

import Combine
import Foundation
import Testing
@testable import TCAKit

/// An object kept in the state, that owns a subscription to the state it is part of
private final class SubscribedChild {
    var subscription: AnyCancellable?
}

private struct ParentState {
    var child: SubscribedChild?
}

/// A flag that another thread sets
private final class ReleaseFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

@Suite struct StateFeedReleaseTests {
    /// Replacing the state releases the child, whose subscription is then cancelled while the feed sends.
    /// This runs on a thread of its own, so that a deadlock fails the test instead of hanging the run.
    @Test func replacingAStateThatOwnsASubscriptionToItReturns() async {
        let released = ReleaseFlag()
        let returned = ReleaseFlag()

        Thread.detachNewThread {
            let feed = StateFeed<ParentState>(.state(ParentState()))
            var child: SubscribedChild? = SubscribedChild()
            child?.subscription = StateChangesPublisher(feed: feed)
                .handleEvents(receiveCancel: { released.set() })
                .sink { _ in }
            // Only the feed holds the child after these two lines
            feed.send(.state(ParentState(child: child)))
            child = nil
            // Lets the subscription deliver what it has queued, which refers to the child too
            Thread.sleep(forTimeInterval: 0.2)

            feed.send(.state(ParentState()))
            returned.set()
        }

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !returned.isSet {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(released.isSet)
        #expect(returned.isSet)
    }
}
