import Foundation
import HealthMuleCore
import Synchronization
import XCTest
@testable import HealthMule

extension DriveAPIClientTests {
    @MainActor
    func testBackgroundUploadTimeoutLeavesSystemTransferRunning()
        async throws
    {
        let root = temporaryDirectory()
        let stub = blockedUpload()
        let transport = BackgroundDriveUploadTransport(
            bodyStore: BackgroundDriveUploadBodyStore(directoryURL: root),
            configuration: stub.configuration,
            responseWaitTimeout: .zero
        )
        let destinationScopeID = String(repeating: "b", count: 64)
        try await transport.transition(
            toDestinationScopeID: destinationScopeID
        )
        var request = URLRequest(
            url: try XCTUnwrap(
                URL(
                    string:
                        "https://www.googleapis.com/upload/drive/v3/files/manifest-a"
                )
            )
        )
        request.httpMethod = "PATCH"
        request.setValue(
            "Bearer test-token",
            forHTTPHeaderField: "Authorization"
        )
        let upload = Task {
            try await transport.upload(
                request: request,
                body: Data("multipart body".utf8),
                operationID: String(repeating: "a", count: 64),
                destinationScopeID: destinationScopeID
            )
        }

        await fulfillment(of: [stub.started], timeout: 2)
        do {
            _ = try await upload.value
            XCTFail("Expected the in-process observation window to expire")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }

        XCTAssertEqual(BackgroundUploadURLProtocol.stopLoadingCount, 0)
        let stagedFiles = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(
            stagedFiles.filter { $0.pathExtension == "upload" }.count,
            1
        )
        try await transport.transition(
            toDestinationScopeID: destinationScopeID
        )
        XCTAssertEqual(BackgroundUploadURLProtocol.stopLoadingCount, 0)

        stub.release.signal()
        await fulfillment(of: [stub.released], timeout: 2)
    }

    @MainActor
    func testBackgroundDestinationTransitionDrainsStaleScopeBeforePreparing()
        async throws
    {
        let root = temporaryDirectory()
        let stub = blockedUpload()
        let transport = BackgroundDriveUploadTransport(
            bodyStore: BackgroundDriveUploadBodyStore(directoryURL: root),
            configuration: stub.configuration,
            responseWaitTimeout: .zero,
            transitionDrainTimeout: .milliseconds(200)
        )
        let oldScopeID = String(repeating: "a", count: 64)
        let newScopeID = String(repeating: "b", count: 64)
        try await transport.transition(toDestinationScopeID: oldScopeID)
        var request = URLRequest(
            url: try XCTUnwrap(
                URL(
                    string:
                        "https://www.googleapis.com/upload/drive/v3/files/manifest-a"
                )
            )
        )
        request.httpMethod = "PATCH"
        let upload = Task {
            try await transport.upload(
                request: request,
                body: Data("multipart body".utf8),
                operationID: String(repeating: "c", count: 64),
                destinationScopeID: oldScopeID
            )
        }

        await fulfillment(of: [stub.started], timeout: 2)
        do {
            _ = try await upload.value
            XCTFail("Expected the observation window to expire")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }

        do {
            try await transport.transition(toDestinationScopeID: newScopeID)
            XCTFail("Expected an ambiguous stale transfer to fail closed")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertEqual(BackgroundUploadURLProtocol.stopLoadingCount, 0)
        do {
            _ = try await transport.upload(
                request: request,
                body: Data("new multipart body".utf8),
                operationID: String(repeating: "d", count: 64),
                destinationScopeID: newScopeID
            )
            XCTFail("Expected the new destination to remain unprepared")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        }

        let transitionFinished = CompletionFlag()
        let transition = Task {
            defer { transitionFinished.markFinished() }
            try await transport.transition(
                toDestinationScopeID: newScopeID
            )
        }
        try await waitForCount(1) { await transport.responseWaiterCountForTesting() }
        XCTAssertFalse(transitionFinished.isFinished)
        XCTAssertEqual(BackgroundUploadURLProtocol.stopLoadingCount, 0)
        stub.release.signal()
        await fulfillment(of: [stub.released], timeout: 2)
        try await transition.value
        XCTAssertTrue(transitionFinished.isFinished)
        let remainingFiles = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        )
        XCTAssertTrue(
            remainingFiles.filter { $0.pathExtension == "upload" }.isEmpty
        )
    }

    @MainActor
    func testBackgroundDestinationTransitionDrainsTerminalTimedOutFailure()
        async throws
    {
        let root = temporaryDirectory()
        let stub = blockedUpload(completionErrorCode: .timedOut)
        let transport = BackgroundDriveUploadTransport(
            bodyStore: BackgroundDriveUploadBodyStore(directoryURL: root),
            configuration: stub.configuration,
            responseWaitTimeout: .zero,
            transitionDrainTimeout: .seconds(2)
        )
        let oldScopeID = String(repeating: "a", count: 64)
        let newScopeID = String(repeating: "b", count: 64)
        try await transport.transition(toDestinationScopeID: oldScopeID)
        var request = URLRequest(
            url: try XCTUnwrap(
                URL(
                    string:
                        "https://www.googleapis.com/upload/drive/v3/files/manifest-a"
                )
            )
        )
        request.httpMethod = "PATCH"
        let upload = Task {
            try await transport.upload(
                request: request,
                body: Data("multipart body".utf8),
                operationID: String(repeating: "c", count: 64),
                destinationScopeID: oldScopeID
            )
        }

        await fulfillment(of: [stub.started], timeout: 2)
        do {
            _ = try await upload.value
            XCTFail("Expected the in-process observation window to expire")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }

        let transition = Task {
            try await transport.transition(toDestinationScopeID: newScopeID)
        }
        try await waitForCount(1) { await transport.responseWaiterCountForTesting() }
        stub.release.signal()
        await fulfillment(of: [stub.released], timeout: 2)
        try await transition.value
    }

    @MainActor
    func testCancellingStaleScopeDrainPropagatesCancellation()
        async throws
    {
        let root = temporaryDirectory()
        let stub = blockedUpload()
        let transport = BackgroundDriveUploadTransport(
            bodyStore: BackgroundDriveUploadBodyStore(directoryURL: root),
            configuration: stub.configuration,
            responseWaitTimeout: .zero,
            transitionDrainTimeout: .seconds(5)
        )
        let oldScopeID = String(repeating: "a", count: 64)
        let newScopeID = String(repeating: "b", count: 64)
        try await transport.transition(toDestinationScopeID: oldScopeID)
        var request = URLRequest(
            url: try XCTUnwrap(
                URL(
                    string:
                        "https://www.googleapis.com/upload/drive/v3/files/manifest-a"
                )
            )
        )
        request.httpMethod = "PATCH"
        let upload = Task {
            try await transport.upload(
                request: request,
                body: Data("multipart body".utf8),
                operationID: String(repeating: "c", count: 64),
                destinationScopeID: oldScopeID
            )
        }

        await fulfillment(of: [stub.started], timeout: 2)
        do {
            _ = try await upload.value
            XCTFail("Expected the in-process observation window to expire")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }

        let transition = Task {
            try await transport.transition(toDestinationScopeID: newScopeID)
        }
        try await waitForCount(1) { await transport.responseWaiterCountForTesting() }
        transition.cancel()
        do {
            try await transition.value
            XCTFail("Expected stale-scope drain cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        stub.release.signal()
        await fulfillment(of: [stub.released], timeout: 2)
    }

    @MainActor
    func testDestinationTransitionInvalidatesInProcessUploadAsURLCancellation()
        async throws
    {
        let root = temporaryDirectory()
        let stub = blockedUpload()
        let transport = BackgroundDriveUploadTransport(
            bodyStore: BackgroundDriveUploadBodyStore(directoryURL: root),
            configuration: stub.configuration,
            responseWaitTimeout: .seconds(5),
            transitionDrainTimeout: .seconds(5)
        )
        let oldScopeID = String(repeating: "a", count: 64)
        let newScopeID = String(repeating: "b", count: 64)
        try await transport.transition(toDestinationScopeID: oldScopeID)
        var request = URLRequest(
            url: try XCTUnwrap(
                URL(
                    string:
                        "https://www.googleapis.com/upload/drive/v3/files/manifest-a"
                )
            )
        )
        request.httpMethod = "PATCH"
        let upload = Task {
            try await transport.upload(
                request: request,
                body: Data("multipart body".utf8),
                operationID: String(repeating: "c", count: 64),
                destinationScopeID: oldScopeID
            )
        }

        await fulfillment(of: [stub.started], timeout: 2)
        let transitionFinished = CompletionFlag()
        let transition = Task {
            defer { transitionFinished.markFinished() }
            try await transport.transition(
                toDestinationScopeID: newScopeID
            )
        }

        do {
            _ = try await upload.value
            XCTFail("Expected transition invalidation")
        } catch is CancellationError {
            XCTFail("Internal invalidation leaked as caller cancellation")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertFalse(transitionFinished.isFinished)
        XCTAssertEqual(BackgroundUploadURLProtocol.stopLoadingCount, 0)

        stub.release.signal()
        await fulfillment(of: [stub.released], timeout: 2)
        try await transition.value
        XCTAssertTrue(transitionFinished.isFinished)
    }

    @MainActor
    func testCancellingOneJoinedBackgroundCallerKeepsSharedUploadRunning()
        async throws
    {
        let root = temporaryDirectory()
        let stub = blockedUpload()
        let transport = BackgroundDriveUploadTransport(
            bodyStore: BackgroundDriveUploadBodyStore(directoryURL: root),
            configuration: stub.configuration,
            responseWaitTimeout: .seconds(5)
        )
        let destinationScopeID = String(repeating: "a", count: 64)
        let operationID = String(repeating: "b", count: 64)
        try await transport.transition(
            toDestinationScopeID: destinationScopeID
        )
        var request = URLRequest(
            url: try XCTUnwrap(
                URL(
                    string:
                        "https://www.googleapis.com/upload/drive/v3/files/coalesced"
                )
            )
        )
        request.httpMethod = "PATCH"

        let first = Task {
            try await transport.upload(
                request: request,
                body: Data("same multipart body".utf8),
                operationID: operationID,
                destinationScopeID: destinationScopeID
            )
        }
        await fulfillment(of: [stub.started], timeout: 2)
        let second = Task {
            try await transport.upload(
                request: request,
                body: Data("same multipart body".utf8),
                operationID: operationID,
                destinationScopeID: destinationScopeID
            )
        }

        try await waitForCount(2) {
            await transport.reservedCallerCount(
                operationID: operationID, destinationScopeID: destinationScopeID
            )
        }
        XCTAssertEqual(BackgroundUploadURLProtocol.startedRequestPaths.count, 1)

        second.cancel()
        do {
            _ = try await second.value
            XCTFail("Expected the joined caller to cancel promptly")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        try await waitForCount(1) {
            await transport.reservedCallerCount(
                operationID: operationID, destinationScopeID: destinationScopeID
            )
        }
        XCTAssertEqual(BackgroundUploadURLProtocol.startedRequestPaths.count, 1)

        stub.release.signal()
        let firstResponse = try await first.value
        await fulfillment(of: [stub.released], timeout: 2)

        XCTAssertFalse(firstResponse.data.isEmpty)
        XCTAssertEqual(BackgroundUploadURLProtocol.startedRequestPaths.count, 1)
    }

    @MainActor
    func testConcurrentDifferentBackgroundUploadsRunInReservationOrder()
        async throws
    {
        let root = temporaryDirectory()
        let stub = blockedUpload(requestCount: 2)
        let transport = BackgroundDriveUploadTransport(
            bodyStore: BackgroundDriveUploadBodyStore(directoryURL: root),
            configuration: stub.configuration,
            responseWaitTimeout: .seconds(5)
        )
        let destinationScopeID = String(repeating: "c", count: 64)
        let firstOperationID = String(repeating: "d", count: 64)
        let secondOperationID = String(repeating: "e", count: 64)
        let thirdOperationID = String(repeating: "f", count: 64)
        try await transport.transition(
            toDestinationScopeID: destinationScopeID
        )
        var firstRequest = URLRequest(
            url: try XCTUnwrap(
                URL(
                    string:
                        "https://www.googleapis.com/upload/drive/v3/files/first"
                )
            )
        )
        firstRequest.httpMethod = "PATCH"
        var secondRequest = URLRequest(
            url: try XCTUnwrap(
                URL(
                    string:
                        "https://www.googleapis.com/upload/drive/v3/files/second"
                )
            )
        )
        secondRequest.httpMethod = "PATCH"
        var thirdRequest = URLRequest(
            url: try XCTUnwrap(
                URL(
                    string:
                        "https://www.googleapis.com/upload/drive/v3/files/third"
                )
            )
        )
        thirdRequest.httpMethod = "PATCH"

        let first = Task {
            try await transport.upload(
                request: firstRequest,
                body: Data("first multipart body".utf8),
                operationID: firstOperationID,
                destinationScopeID: destinationScopeID
            )
        }
        await fulfillment(of: [stub.started], timeout: 2)
        let second = Task {
            try await transport.upload(
                request: secondRequest,
                body: Data("second multipart body".utf8),
                operationID: secondOperationID,
                destinationScopeID: destinationScopeID
            )
        }
        try await waitForCount(1) {
            await transport.reservedCallerCount(
                operationID: secondOperationID, destinationScopeID: destinationScopeID
            )
        }
        let third = Task {
            try await transport.upload(
                request: thirdRequest,
                body: Data("third multipart body".utf8),
                operationID: thirdOperationID,
                destinationScopeID: destinationScopeID
            )
        }
        try await waitForCount(1) {
            await transport.reservedCallerCount(
                operationID: thirdOperationID, destinationScopeID: destinationScopeID
            )
        }
        XCTAssertEqual(
            BackgroundUploadURLProtocol.startedRequestPaths,
            ["/upload/drive/v3/files/first"]
        )

        second.cancel()
        do {
            _ = try await second.value
            XCTFail("Expected queued upload cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(
            BackgroundUploadURLProtocol.startedRequestPaths,
            ["/upload/drive/v3/files/first"]
        )

        stub.release.signal()
        stub.release.signal()
        _ = try await first.value
        _ = try await third.value
        await fulfillment(of: [stub.released], timeout: 2)

        XCTAssertEqual(
            BackgroundUploadURLProtocol.startedRequestPaths,
            [
                "/upload/drive/v3/files/first",
                "/upload/drive/v3/files/third",
            ]
        )
    }

    private func blockedUpload(
        requestCount: Int = 1,
        completionErrorCode: URLError.Code? = nil
    ) -> (configuration: URLSessionConfiguration, started: XCTestExpectation, released: XCTestExpectation, release: DispatchSemaphore) {
        let started = expectation(description: "first upload started")
        let released = expectation(description: "first upload released")
        let release = DispatchSemaphore(value: 0)
        addTeardownBlock {
            for _ in 0..<requestCount { release.signal() }
            BackgroundUploadURLProtocol.reset()
        }
        BackgroundUploadURLProtocol.configure(
            requestStarted: started,
            requestReleased: released,
            releaseResponse: release,
            completionErrorCode: completionErrorCode
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BackgroundUploadURLProtocol.self]
        return (configuration, started, released, release)
    }
}

private final class CompletionFlag: Sendable {
    private let finished = Mutex(false)

    var isFinished: Bool {
        finished.withLock { $0 }
    }

    func markFinished() {
        finished.withLock { $0 = true }
    }
}
