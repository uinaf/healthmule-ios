import Foundation
import HealthMuleCore
import Synchronization
import XCTest
@testable import HealthMule

extension DriveAPIClientTests {
    func testBackgroundUploadConfigurationSurvivesProcessSuspension() {
        let configuration = BackgroundDriveUploadTransport.makeConfiguration()

        XCTAssertEqual(
            configuration.identifier,
            "dev.uinaf.healthmule.drive-upload"
        )
        XCTAssertTrue(configuration.sessionSendsLaunchEvents)
        XCTAssertTrue(configuration.waitsForConnectivity)
        XCTAssertFalse(configuration.isDiscretionary)
        XCTAssertNil(configuration.urlCache)
    }

    @MainActor
    func testBackgroundDelegateRetainsCompletionForLateObservers()
        async throws
    {
        let root = temporaryDirectory()
        let expiryScheduler = ManualExpiryScheduler()
        let delegate = BackgroundDriveUploadSessionDelegate(
            bodyStore: BackgroundDriveUploadBodyStore(directoryURL: root),
            completedResponseLimit: 4,
            completedResponseGracePeriod: .seconds(60),
            cacheExpiryScheduler: { _, action in
                expiryScheduler.schedule(action)
            }
        )
        let taskIdentifier = 41
        let expected = try Self.makeDriveUploadResponse(
            body: "completed-with-waiter"
        )
        let earlyObserver = Task {
            try await delegate.responseForTesting(
                taskIdentifier: taskIdentifier
            )
        }
        try await waitForCount(1) {
            delegate.responseWaiterCountForTesting(taskIdentifier: taskIdentifier)
        }

        delegate.completeResponseForTesting(
            taskIdentifier: taskIdentifier,
            result: .success(expected)
        )
        let earlyResponse = try await earlyObserver.value
        let firstLateResponse = try await delegate.responseForTesting(
            taskIdentifier: taskIdentifier
        )
        let secondLateResponse = try await delegate.responseForTesting(
            taskIdentifier: taskIdentifier
        )

        XCTAssertEqual(earlyResponse.data, expected.data)
        XCTAssertEqual(firstLateResponse.data, expected.data)
        XCTAssertEqual(secondLateResponse.data, expected.data)
        XCTAssertEqual(delegate.completedResponseCountForTesting(), 1)
        XCTAssertEqual(expiryScheduler.scheduledCount, 1)
    }

    func testBackgroundDelegateCacheIsBoundedAndExpiryIsGenerationSafe()
        throws
    {
        let root = temporaryDirectory()
        let expiryScheduler = ManualExpiryScheduler()
        let delegate = BackgroundDriveUploadSessionDelegate(
            bodyStore: BackgroundDriveUploadBodyStore(directoryURL: root),
            completedResponseLimit: 2,
            completedResponseGracePeriod: .seconds(60),
            cacheExpiryScheduler: { _, action in
                expiryScheduler.schedule(action)
            }
        )

        for taskIdentifier in 1...3 {
            delegate.completeResponseForTesting(
                taskIdentifier: taskIdentifier,
                result: .success(
                    try Self.makeDriveUploadResponse(
                        body: "response-\(taskIdentifier)"
                    )
                )
            )
        }
        XCTAssertEqual(delegate.completedResponseCountForTesting(), 2)
        XCTAssertFalse(
            delegate.hasCompletedResponseForTesting(taskIdentifier: 1)
        )
        XCTAssertTrue(
            delegate.hasCompletedResponseForTesting(taskIdentifier: 2)
        )
        XCTAssertTrue(
            delegate.hasCompletedResponseForTesting(taskIdentifier: 3)
        )

        delegate.completeResponseForTesting(
            taskIdentifier: 3,
            result: .success(
                try Self.makeDriveUploadResponse(body: "replacement")
            )
        )
        expiryScheduler.runScheduledAction(at: 2)
        XCTAssertTrue(
            delegate.hasCompletedResponseForTesting(taskIdentifier: 3)
        )
        expiryScheduler.runScheduledAction(at: 3)
        XCTAssertFalse(
            delegate.hasCompletedResponseForTesting(taskIdentifier: 3)
        )
        XCTAssertEqual(delegate.completedResponseCountForTesting(), 1)
    }

    @MainActor
    func testCancelledFinishedEventWaiterPreservesNextEvent()
        async throws
    {
        let root = temporaryDirectory()
        let delegate = BackgroundDriveUploadSessionDelegate(
            bodyStore: BackgroundDriveUploadBodyStore(directoryURL: root)
        )
        let waiter = Task {
            try await delegate.waitForFinishedEvents()
        }
        try await waitForCount(1) { delegate.eventWaiterCountForTesting() }

        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("Expected finished-event waiter cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        delegate.completeFinishedEventsForTesting()
        XCTAssertEqual(delegate.unclaimedFinishedEventCountForTesting(), 1)
        try await delegate.waitForFinishedEvents()
        XCTAssertEqual(delegate.unclaimedFinishedEventCountForTesting(), 0)
    }

    @MainActor
    func testFinishedEventWinningGateIsNotLostToLateCancellation()
        async throws
    {
        let root = temporaryDirectory()
        let delegate = BackgroundDriveUploadSessionDelegate(
            bodyStore: BackgroundDriveUploadBodyStore(directoryURL: root)
        )
        let waiter = Task {
            try await delegate.waitForFinishedEvents()
        }
        try await waitForCount(1) { delegate.eventWaiterCountForTesting() }

        delegate.completeFinishedEventsForTesting()
        waiter.cancel()

        try await waiter.value
        XCTAssertEqual(delegate.unclaimedFinishedEventCountForTesting(), 0)
    }

    @MainActor
    func testEachFinishedEventCompletesOnlyOneRegisteredWaiter()
        async throws
    {
        let root = temporaryDirectory()
        let delegate = BackgroundDriveUploadSessionDelegate(
            bodyStore: BackgroundDriveUploadBodyStore(directoryURL: root)
        )
        let firstWaiter = Task {
            try await delegate.waitForFinishedEvents()
        }
        let secondWaiter = Task {
            try await delegate.waitForFinishedEvents()
        }
        try await waitForCount(2) { delegate.eventWaiterCountForTesting() }

        delegate.completeFinishedEventsForTesting()

        XCTAssertEqual(delegate.eventWaiterCountForTesting(), 1)
        XCTAssertEqual(delegate.unclaimedFinishedEventCountForTesting(), 0)

        delegate.completeFinishedEventsForTesting()
        try await firstWaiter.value
        try await secondWaiter.value
        XCTAssertEqual(delegate.eventWaiterCountForTesting(), 0)
        XCTAssertEqual(delegate.unclaimedFinishedEventCountForTesting(), 0)
    }

    @MainActor
    func testCancellationDuringFinishedEventRegistrationPreservesSignal()
        async throws
    {
        let root = temporaryDirectory()
        let delegate = BackgroundDriveUploadSessionDelegate(
            bodyStore: BackgroundDriveUploadBodyStore(directoryURL: root)
        )
        let registrationReached = DispatchSemaphore(value: 0)
        let releaseRegistration = DispatchSemaphore(value: 0)
        let waiter = Task.detached {
            try await delegate.waitForFinishedEventsForTesting {
                registrationReached.signal()
                releaseRegistration.wait()
            }
        }
        XCTAssertEqual(
            registrationReached.wait(timeout: .now() + 2),
            .success
        )

        waiter.cancel()
        delegate.completeFinishedEventsForTesting()
        XCTAssertEqual(delegate.unclaimedFinishedEventCountForTesting(), 1)
        releaseRegistration.signal()

        do {
            try await waiter.value
            XCTFail("Expected registration-race waiter cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(delegate.unclaimedFinishedEventCountForTesting(), 1)
        try await delegate.waitForFinishedEvents()
        XCTAssertEqual(delegate.unclaimedFinishedEventCountForTesting(), 0)
    }

    func testBackgroundUploadBodyStoreStagesPrunesAndRejectsUnsafeNames()
        throws
    {
        let parent = temporaryDirectory()
        let root = parent.appendingPathComponent("bodies", isDirectory: true)
        let store = BackgroundDriveUploadBodyStore(directoryURL: root)
        let first = try store.stage(Data("first".utf8))
        let second = try store.stage(Data("second".utf8))

        XCTAssertEqual(try Data(contentsOf: first), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("second".utf8))

        store.prune(keeping: [first.lastPathComponent])

        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        let outside = root.appendingPathComponent("../outside.upload")
        try Data("outside".utf8).write(to: outside)
        store.remove(fileName: "../outside.upload")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))

        let operationID = String(repeating: "a", count: 64)
        let destinationScopeID = String(repeating: "b", count: 64)
        let descriptor = BackgroundDriveUploadTaskDescriptor(
            destinationScopeID: destinationScopeID,
            operationID: operationID,
            bodyFileName: first.lastPathComponent
        )
        XCTAssertEqual(
            BackgroundDriveUploadTaskDescriptor(encoded: descriptor.encoded),
            descriptor
        )
        XCTAssertNil(
            BackgroundDriveUploadTaskDescriptor(
                encoded:
                    "v2|\(destinationScopeID)|\(operationID)|../outside.upload"
            )
        )
        XCTAssertNil(
            BackgroundDriveUploadTaskDescriptor(
                encoded: "v1|\(operationID)|\(first.lastPathComponent)"
            )
        )
    }

    private nonisolated static func makeDriveUploadResponse(
        body: String
    ) throws -> DriveUploadResponse {
        let url = try XCTUnwrap(
            URL(string: "https://www.googleapis.com/upload/drive/v3/files")
        )
        return DriveUploadResponse(
            data: Data(body.utf8),
            response: try XCTUnwrap(
                HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )
            )
        )
    }
}

private final class ManualExpiryScheduler: Sendable {
    typealias Action = @Sendable () -> Void

    private let actions = Mutex<[Action?]>([])

    var scheduledCount: Int {
        actions.withLock { $0.count }
    }

    func schedule(_ action: @escaping Action) {
        actions.withLock { $0.append(action) }
    }

    func runScheduledAction(at index: Int) {
        let action = actions.withLock { pending -> Action? in
            guard pending.indices.contains(index) else { return nil }
            defer { pending[index] = nil }
            return pending[index]
        }
        action?()
    }
}
