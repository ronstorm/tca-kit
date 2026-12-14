import Testing
import Foundation
import Combine
@testable import TCAKit

@Suite struct EraseToEffectRegressionTests {
    struct TestError: Error {}

    /// Runs the effect; returns `.some(result)`, or `.none` if it did not finish in time.
    private func runWithTimeout(_ effect: Effect<Int>) async -> Int?? {
        await withTaskGroup(of: Int??.self) { group in
            group.addTask { .some(await effect.run()) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                return .none
            }
            let first = await group.next() ?? .none
            group.cancelAll()
            return first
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
