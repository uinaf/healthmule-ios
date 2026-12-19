import Foundation
import HealthMuleCore
import XCTest
@testable import HealthMule

extension DriveAPIClientTests {
    @MainActor
    func testConcurrentUncachedUpsertsUseOneIDThenCreateAndUpdateInOrder()
        async throws
    {
        let accountID = "google-user-concurrent-upserts"
        let metadataWriteGate = AsyncSuspensionGate()

        let metadataStore = try makeMetadataStore(
            successfulConditionalWriteBarrier: {
                await metadataWriteGate.suspend()
            }
        )
        let metadataRequests = RequestCounter()
        URLProtocolStub.setHandler { request in
            switch metadataRequests.next() {
            case 0:
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.path, "/drive/v3/files")
                return try Self.response(
                    for: request,
                    json: ["files": []]
                )
            case 1:
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(
                    request.url?.path,
                    "/drive/v3/files/generateIds"
                )
                return try Self.response(
                    for: request,
                    json: ["ids": ["generated-manifest-id"]]
                )
            case 2:
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(
                    request.url?.path,
                    "/drive/v3/files/generated-manifest-id"
                )
                return try Self.response(
                    for: request,
                    json: [
                        "id": "generated-manifest-id",
                        "name": "manifest.json",
                        "mimeType": "application/json",
                        "trashed": false,
                        "parents": ["root-a"],
                        "appProperties": [
                            "healthMuleKind": "manifest"
                        ],
                    ]
                )
            default:
                throw StubError.unexpectedRequest(
                    request.url?.absoluteString ?? "nil"
                )
            }
        }
        let uploadTransport = try RecordingDriveUploadTransport(
            responseJSON: [
                "id": "generated-manifest-id",
                "name": "manifest.json",
            ]
        )
        let client = DriveAPIClient(
            tokenProvider: { _ in "test-token" },
            metadataStore: metadataStore,
            session: URLProtocolStub.session(),
            uploadTransport: uploadTransport
        )
        let folders = DriveFolderConnection(
            rootID: "root-a",
            dailyID: "daily-a",
            name: "Archive A"
        )
        try await client.activateAccount(accountID, folders: folders)
        let destinationScopeID = DriveMetadataStore.destinationNamespace(
            for: accountID,
            rootID: folders.rootID,
            dailyID: folders.dailyID
        )

        let first = Task {
            try await client.upsertJSON(
                named: "manifest.json",
                parentID: folders.rootID,
                kind: "manifest",
                date: nil,
                data: Data("{\"version\":1}".utf8)
            )
        }
        await metadataWriteGate.waitUntilSuspended()
        let second = Task {
            try await client.upsertJSON(
                named: "manifest.json",
                parentID: folders.rootID,
                kind: "manifest",
                date: nil,
                data: Data("{\"version\":2}".utf8)
            )
        }
        try await waitForCount(2) {
            await client.pendingUpsertCount(
                accountID: accountID,
                destinationScopeID: destinationScopeID,
                cacheKey: "manifest"
            )
        }
        XCTAssertEqual(metadataRequests.count, 2)
        let invocationsBeforeRelease =
            await uploadTransport.recordedInvocations()
        XCTAssertTrue(invocationsBeforeRelease.isEmpty)

        await metadataWriteGate.release()
        let firstItem = try await first.value
        let secondItem = try await second.value
        let invocations = await uploadTransport.recordedInvocations()

        XCTAssertEqual(firstItem.id, "generated-manifest-id")
        XCTAssertEqual(secondItem.id, "generated-manifest-id")
        XCTAssertEqual(metadataRequests.count, 3)
        XCTAssertEqual(invocations.count, 2)
        XCTAssertEqual(invocations[0].request.httpMethod, "POST")
        XCTAssertEqual(
            invocations[0].request.url?.path,
            "/upload/drive/v3/files"
        )
        XCTAssertTrue(
            String(decoding: invocations[0].body, as: UTF8.self)
                .contains("{\"version\":1}")
        )
        XCTAssertEqual(invocations[1].request.httpMethod, "PATCH")
        XCTAssertEqual(
            invocations[1].request.url?.path,
            "/upload/drive/v3/files/generated-manifest-id"
        )
        XCTAssertTrue(
            String(decoding: invocations[1].body, as: UTF8.self)
                .contains("{\"version\":2}")
        )
        let storedFileID = await metadataStore.fileID(
            for: "manifest",
            accountID: accountID
        )
        XCTAssertEqual(storedFileID, "generated-manifest-id")
    }

    @MainActor
    func testCancellingQueuedUpsertReturnsPromptlyAndNeverUploads()
        async throws
    {
        let accountID = "google-user-cancelled-upsert"

        let metadataStore = try makeMetadataStore()
        await metadataStore.setFileID(
            "stale-response-id",
            for: "manifest",
            accountID: accountID
        )
        let uploadTransport = SuspendingDriveUploadTransport()
        let session = Self.cachedArtifactValidationSession(
            fileID: "stale-response-id",
            parentID: "root-a"
        )
        let client = DriveAPIClient(
            tokenProvider: { _ in "test-token" },
            metadataStore: metadataStore,
            session: session,
            uploadTransport: uploadTransport
        )
        let folders = DriveFolderConnection(
            rootID: "root-a",
            dailyID: "daily-a",
            name: "Archive A"
        )
        try await client.activateAccount(accountID, folders: folders)
        let destinationScopeID = DriveMetadataStore.destinationNamespace(
            for: accountID,
            rootID: folders.rootID,
            dailyID: folders.dailyID
        )

        let first = Task {
            try await client.upsertJSON(
                named: "manifest.json",
                parentID: folders.rootID,
                kind: "manifest",
                date: nil,
                data: Data("{\"version\":1}".utf8)
            )
        }
        await uploadTransport.waitUntilUploadStarts()
        let second = Task {
            try await client.upsertJSON(
                named: "manifest.json",
                parentID: folders.rootID,
                kind: "manifest",
                date: nil,
                data: Data("{\"version\":2}".utf8)
            )
        }
        try await waitForCount(2) {
            await client.pendingUpsertCount(
                accountID: accountID, destinationScopeID: destinationScopeID, cacheKey: "manifest"
            )
        }

        second.cancel()
        do {
            _ = try await second.value
            XCTFail("Expected the queued upsert to cancel promptly")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let uploadCountAfterCancellation =
            await uploadTransport.recordedUploadCount()
        XCTAssertEqual(uploadCountAfterCancellation, 1)

        await uploadTransport.releaseUpload()
        _ = try await first.value
        try await waitForCount(0) {
            await client.pendingUpsertCount(
                accountID: accountID, destinationScopeID: destinationScopeID, cacheKey: "manifest"
            )
        }
        let finalUploadCount = await uploadTransport.recordedUploadCount()
        XCTAssertEqual(finalUploadCount, 1)
    }

    @MainActor
    func testSuspendedUploadCannotCommitAfterDestinationTransition()
        async throws
    {
        let firstAccountID = "google-user-a"

        let metadataStore = try makeMetadataStore()
        await metadataStore.setFileID(
            "manifest-a",
            for: "manifest",
            accountID: firstAccountID
        )
        let uploadTransport = SuspendingDriveUploadTransport()
        let session = Self.cachedArtifactValidationSession(
            fileID: "manifest-a",
            parentID: "root-a"
        )
        let client = DriveAPIClient(
            tokenProvider: { _ in "test-token" },
            metadataStore: metadataStore,
            session: session,
            uploadTransport: uploadTransport
        )
        try await client.activateAccount(
            firstAccountID,
            folders: DriveFolderConnection(
                rootID: "root-a",
                dailyID: "daily-a",
                name: "Archive A"
            )
        )

        let staleUpsert = Task {
            try await client.upsertJSON(
                named: "manifest.json",
                parentID: "root-a",
                kind: "manifest",
                date: nil,
                data: Data("{\"schemaVersion\":1}".utf8)
            )
        }
        await uploadTransport.waitUntilUploadStarts()
        try await client.activateAccount(
            "google-user-b",
            folders: DriveFolderConnection(
                rootID: "root-b",
                dailyID: "daily-b",
                name: "Archive B"
            )
        )
        await uploadTransport.releaseUpload()

        do {
            _ = try await staleUpsert.value
            XCTFail("Expected the old destination upload to be invalidated")
        } catch DriveAPIError.accountNotReady {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let firstAccountManifestID = await metadataStore.fileID(
            for: "manifest",
            accountID: firstAccountID
        )
        XCTAssertEqual(firstAccountManifestID, "manifest-a")
    }

    @MainActor
    func testConditionalMetadataWriteCannotReturnStaleSuccess()
        async throws
    {
        let firstAccountID = "google-user-a"

        let metadataWriteGate = AsyncSuspensionGate()
        let metadataStore = try makeMetadataStore(
            successfulConditionalWriteBarrier: {
                await metadataWriteGate.suspend()
            }
        )
        await metadataStore.setFileID(
            "manifest-a",
            for: "manifest",
            accountID: firstAccountID
        )
        let uploadTransport = try RecordingDriveUploadTransport(
            responseJSON: [
                "id": "stale-response-id",
                "name": "manifest.json",
            ]
        )
        let session = Self.cachedArtifactValidationSession(
            fileID: "manifest-a",
            parentID: "root-a"
        )
        let client = DriveAPIClient(
            tokenProvider: { _ in "test-token" },
            metadataStore: metadataStore,
            session: session,
            uploadTransport: uploadTransport
        )
        try await client.activateAccount(
            firstAccountID,
            folders: DriveFolderConnection(
                rootID: "root-a",
                dailyID: "daily-a",
                name: "Archive A"
            )
        )

        let staleUpsert = Task {
            try await client.upsertJSON(
                named: "manifest.json",
                parentID: "root-a",
                kind: "manifest",
                date: nil,
                data: Data("{\"schemaVersion\":1}".utf8)
            )
        }
        await metadataWriteGate.waitUntilSuspended()
        try await client.activateAccount(
            "google-user-b",
            folders: DriveFolderConnection(
                rootID: "root-b",
                dailyID: "daily-b",
                name: "Archive B"
            )
        )
        await metadataWriteGate.release()

        do {
            _ = try await staleUpsert.value
            XCTFail("Expected the stale metadata completion to be rejected")
        } catch DriveAPIError.accountNotReady {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

}

private actor SuspendingDriveUploadTransport: DriveUploadTransport {
    private var uploadStarted = false
    private var uploadReleased = false
    private var uploadCount = 0
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func transition(toDestinationScopeID _: String?) async throws {}

    func upload(
        request: URLRequest,
        body _: Data,
        operationID _: String,
        destinationScopeID _: String
    ) async throws -> DriveUploadResponse {
        uploadCount += 1
        uploadStarted = true
        let startWaiters = startWaiters
        self.startWaiters.removeAll()
        startWaiters.forEach { $0.resume() }
        if !uploadReleased {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
        guard
            let url = request.url,
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )
        else {
            throw URLError(.badServerResponse)
        }
        return DriveUploadResponse(
            data: Data(
                #"{"id":"stale-response-id","name":"manifest.json"}"#.utf8
            ),
            response: response
        )
    }

    func waitUntilUploadStarts() async {
        guard !uploadStarted else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func releaseUpload() {
        uploadReleased = true
        let releaseWaiters = releaseWaiters
        self.releaseWaiters.removeAll()
        releaseWaiters.forEach { $0.resume() }
    }

    func recordedUploadCount() -> Int {
        uploadCount
    }
}
