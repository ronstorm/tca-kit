//  DependenciesHTTPClientTests.swift
//  tca-kit

import Testing
import Foundation
@testable import TCAKit

struct DependenciesHTTPClientTests {

    private struct StubError: Error, Equatable {}

    private final class URLRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _urls: [URL] = []
        var urls: [URL] { lock.lock(); defer { lock.unlock() }; return _urls }
        func record(_ url: URL) { lock.lock(); _urls.append(url); lock.unlock() }
    }

    private let url = URL(string: "https://example.invalid/path")!

    @Test func testDependenciesTestReturnsTestData() async throws {
        let data = try await Dependencies.test.httpClient(url)
        #expect(data == Data("test data".utf8))
    }

    @Test func testMockReturnsMockDataByDefault() async throws {
        let data = try await Dependencies.mock().httpClient(url)
        #expect(data == Data("mock data".utf8))
    }

    @Test func testCustomMockHTTPClientReceivesURL() async throws {
        let recorder = URLRecorder()
        let deps = Dependencies.mock(httpClient: { url in
            recorder.record(url)
            return Data("custom".utf8)
        })

        let data = try await deps.httpClient(url)

        #expect(data == Data("custom".utf8))
        #expect(recorder.urls == [url])
    }

    @Test func testCustomHTTPClientErrorReachesCaller() async throws {
        let deps = Dependencies.mock(httpClient: { _ in throw StubError() })

        await #expect(throws: StubError.self) {
            _ = try await deps.httpClient(url)
        }
    }

    @Test func testWithReplacesOnlyHTTPClient() async throws {
        let base = Dependencies.test
        let updated = base.with(\.httpClient, { _ in Data("replaced".utf8) })

        let data = try await updated.httpClient(url)
        #expect(data == Data("replaced".utf8))
        #expect(updated.date() == base.date())
        #expect(updated.uuid() == base.uuid())

        // Original is unchanged
        let original = try await base.httpClient(url)
        #expect(original == Data("test data".utf8))
    }
}
