import Testing
import Foundation
import Combine
@testable import TCAKit

@Suite struct EraseToEffectRegressionTests {
    struct TestError: Error {}

    /// Resumes a continuation at most once, whichever caller gets there first.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Int??, Never>?
        init(_ continuation: CheckedContinuation<Int??, Never>) { self.continuation = continuation }
        func resume(_ value: Int??) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: value)
        }
    }

    /// Runs the effect; returns `.some(result)`, or `.none` if it did not finish in time.
    /// Uses unstructured Tasks so a hung effect cannot block the return.
    private func runWithTimeout(_ effect: Effect<Int>) async -> Int?? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Int??, Never>) in
            let once = Once(continuation)
            let timeout = Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                once.resume(.none)
            }
            Task {
                let value = await effect.run()
                timeout.cancel()
                once.resume(.some(value))
            }
        }
    }

    @Test func severalValuesResumeOnceWithFirst() async {
        let result = await runWithTimeout([1, 2, 3].publisher.eraseToEffect())
        #expect(result == .some(1))
    }

    @Test func severalValuesFailableOverload() async {
        let publisher = [1, 2, 3].publisher.setFailureType(to: TestError.self)
        let result = await runWithTimeout(publisher.eraseToEffect())
        #expect(result == .some(1))
    }

    @Test func emptyPublisherReturnsNilWithoutHanging() async {
        let result = await runWithTimeout(Empty<Int, Never>().eraseToEffect())
        #expect(result == .some(nil))
    }

    @Test func emptyFailablePublisherReturnsNil() async {
        let result = await runWithTimeout(Empty<Int, TestError>().eraseToEffect())
        #expect(result == .some(nil))
    }

    @Test func failingPublisherReturnsNil() async {
        let result = await runWithTimeout(Fail<Int, TestError>(error: TestError()).eraseToEffect())
        #expect(result == .some(nil))
    }
}
