import Foundation
import HealthMuleCore
import XCTest
@testable import HealthMule

extension DriveAPIClientTests {
    @MainActor
    func testMultipartUpsertUsesStableInjectedUploadOperation()
        async throws
    {
        let accountID = "google-user-a"

        let metadataStore = try makeMetadataStore()
        await metadataStore.setFileID(
            "manifest-a",
            for: "manifest",
            accountID: accountID
        )
        let uploadTransport = try RecordingDriveUploadTransport(
            responseJSON: [
                "id": "manifest-a",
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
            accountID,
            folders: DriveFolderConnection(
                rootID: "root-a",
                dailyID: "daily-a",
                name: "Archive A"
            )
        )

        for _ in 0..<2 {
            _ = try await client.upsertJSON(
                named: "manifest.json",
                parentID: "root-a",
                kind: "manifest",
                date: nil,
                data: Data("{\"schemaVersion\":1}".utf8)
            )
        }

        let invocations = await uploadTransport.recordedInvocations()
        XCTAssertEqual(invocations.count, 2)
        XCTAssertEqual(invocations[0].request.httpMethod, "PATCH")
        XCTAssertEqual(
            invocations[0].request.url?.path,
            "/upload/drive/v3/files/manifest-a"
        )
        XCTAssertEqual(
            invocations[0].request.value(
                forHTTPHeaderField: "Authorization"
            ),
            "Bearer test-token"
        )
        XCTAssertNil(invocations[0].request.httpBody)
        XCTAssertTrue(
            String(decoding: invocations[0].body, as: UTF8.self)
                .contains("{\"schemaVersion\":1}")
        )
        XCTAssertEqual(invocations[0].operationID.count, 64)
        XCTAssertEqual(
            invocations[0].operationID,
            invocations[1].operationID
        )
        XCTAssertEqual(
            invocations[0].destinationScopeID,
            invocations[1].destinationScopeID
        )
        XCTAssertEqual(invocations[0].destinationScopeID.count, 64)
        XCTAssertFalse(
            invocations[0].destinationScopeID.contains(accountID)
        )
        XCTAssertFalse(
            invocations[0].destinationScopeID.contains("root-a")
        )
        let destinationTransitions =
            await uploadTransport.recordedDestinationTransitions()
        XCTAssertEqual(destinationTransitions.count, 1)
        XCTAssertEqual(
            try XCTUnwrap(destinationTransitions[0]),
            invocations[0].destinationScopeID
        )
    }

    @MainActor
    func testInvalidCachedArtifactIsRediscoveredBeforeUpload() async throws {
        let accountID = "google-user-invalid-cache"
        let metadataStore = try makeMetadataStore()
        await metadataStore.setFileID(
            "moved-manifest",
            for: "manifest",
            accountID: accountID
        )
        URLProtocolStub.setHandler { request in
            if request.url?.path == "/drive/v3/files/moved-manifest" {
                return try Self.response(
                    for: request,
                    json: [
                        "id": "moved-manifest",
                        "name": "manifest.json",
                        "mimeType": "application/json",
                        "trashed": false,
                        "parents": ["root-a", "shared-parent"],
                        "appProperties": [
                            "healthMuleKind": "manifest"
                        ],
                    ]
                )
            }
            let query = request.url?.query?.removingPercentEncoding ?? ""
            XCTAssertTrue(query.contains("mimeType = 'application/json'"))
            XCTAssertFalse(
                query.contains("application/vnd.google-apps.folder")
            )
            return try Self.response(
                for: request,
                json: [
                    "files": [
                        [
                            "id": "trashed-manifest",
                            "mimeType": "application/json",
                            "trashed": true,
                            "parents": ["root-a"],
                            "appProperties": [
                                "healthMuleKind": "manifest"
                            ],
                        ],
                        [
                            "id": "wrong-tag-manifest",
                            "mimeType": "application/json",
                            "trashed": false,
                            "parents": ["root-a"],
                            "appProperties": [
                                "healthMuleKind": "daily"
                            ],
                        ],
                        [
                            "id": "current-manifest",
                            "mimeType": "application/json",
                            "trashed": false,
                            "parents": ["root-a"],
                            "appProperties": [
                                "healthMuleKind": "manifest"
                            ],
                        ],
                    ]
                ]
            )
        }
        let uploadTransport = try RecordingDriveUploadTransport(
            responseJSON: [
                "id": "current-manifest",
                "name": "manifest.json",
            ]
        )
        let client = DriveAPIClient(
            tokenProvider: { _ in "test-token" },
            metadataStore: metadataStore,
            session: URLProtocolStub.session(),
            uploadTransport: uploadTransport
        )
        try await client.activateAccount(
            accountID,
            folders: DriveFolderConnection(
                rootID: "root-a",
                dailyID: "daily-a",
                name: "Archive A"
            )
        )

        _ = try await client.upsertJSON(
            named: "manifest.json",
            parentID: "root-a",
            kind: "manifest",
            date: nil,
            data: Data("{}".utf8)
        )

        let invocations = await uploadTransport.recordedInvocations()
        XCTAssertEqual(invocations.count, 1)
        XCTAssertEqual(
            invocations[0].request.url?.lastPathComponent,
            "current-manifest"
        )
        let cachedID = await metadataStore.fileID(
            for: "manifest",
            accountID: accountID
        )
        XCTAssertEqual(cachedID, "current-manifest")
    }

    @MainActor
    func testAmbiguousCreateReservationSurvivesRelaunchAndCommitsAfterRetry()
        async throws
    {
        let accountID = "google-user-ambiguous-create-relaunch"
        let reservedID = "relaunch-reserved-manifest-id"
        let folders = DriveFolderConnection(
            rootID: "root-a",
            dailyID: "daily-a",
            name: "Archive A"
        )

        let firstMetadataRequests = RequestCounter()
        URLProtocolStub.setHandler { request in
            switch firstMetadataRequests.next() {
            case 0:
                XCTAssertEqual(request.url?.path, "/drive/v3/files")
                return try Self.response(
                    for: request,
                    json: ["files": []]
                )
            case 1:
                XCTAssertEqual(
                    request.url?.path,
                    "/drive/v3/files/generateIds"
                )
                return try Self.response(
                    for: request,
                    json: ["ids": [reservedID]]
                )
            default:
                throw StubError.unexpectedRequest(
                    request.url?.absoluteString ?? "nil"
                )
            }
        }
        let firstTransport = try RecordingDriveUploadTransport(
            responseJSON: [
                "id": reservedID,
                "name": "manifest.json",
            ],
            responseStatuses: [409, 404]
        )

        do {
            let firstStore = try makeMetadataStore()
            let firstClient = DriveAPIClient(
                tokenProvider: { _ in "test-token" },
                metadataStore: firstStore,
                session: URLProtocolStub.session(),
                uploadTransport: firstTransport
            )
            try await firstClient.activateAccount(
                accountID,
                folders: folders
            )

            do {
                _ = try await firstClient.upsertJSON(
                    named: "manifest.json",
                    parentID: folders.rootID,
                    kind: "manifest",
                    date: nil,
                    data: Data("{\"revision\":2}".utf8)
                )
                XCTFail("Expected the ambiguous create to remain retryable")
            } catch let error as DriveAPIError {
                guard case .accountNotReady = error else {
                    return XCTFail("Expected accountNotReady, got \(error)")
                }
                XCTAssertTrue(error.isRetryable)
            }

            let pendingSnapshot = await firstStore.fileIDSnapshot(
                for: "manifest",
                accountID: accountID
            )
            XCTAssertEqual(pendingSnapshot.fileID, reservedID)
            XCTAssertEqual(pendingSnapshot.status, .pendingCreate)
        }

        let firstInvocations = await firstTransport.recordedInvocations()
        XCTAssertEqual(firstMetadataRequests.count, 2)
        XCTAssertEqual(firstInvocations.count, 2)
        XCTAssertEqual(firstInvocations[0].request.httpMethod, "POST")
        XCTAssertTrue(
            String(decoding: firstInvocations[0].body, as: UTF8.self)
                .contains(#""id":"relaunch-reserved-manifest-id""#)
        )
        XCTAssertEqual(firstInvocations[1].request.httpMethod, "PATCH")
        XCTAssertEqual(
            firstInvocations[1].request.url?.lastPathComponent,
            reservedID
        )

        let retryMetadataRequests = RequestCounter()
        URLProtocolStub.setHandler { request in
            XCTAssertEqual(retryMetadataRequests.next(), 0)
            XCTAssertEqual(
                request.url?.path,
                "/drive/v3/files/\(reservedID)"
            )
            return try Self.response(
                for: request,
                status: 404,
                json: ["error": ["errors": []]]
            )
        }
        let retryTransport = try RecordingDriveUploadTransport(
            responseJSON: [
                "id": reservedID,
                "name": "manifest.json",
            ],
            responseStatuses: [409, 200]
        )

        do {
            let retryStore = try makeMetadataStore()
            let retryClient = DriveAPIClient(
                tokenProvider: { _ in "test-token" },
                metadataStore: retryStore,
                session: URLProtocolStub.session(),
                uploadTransport: retryTransport
            )
            try await retryClient.activateAccount(
                accountID,
                folders: folders
            )

            let item = try await retryClient.upsertJSON(
                named: "manifest.json",
                parentID: folders.rootID,
                kind: "manifest",
                date: nil,
                data: Data("{\"revision\":3}".utf8)
            )
            XCTAssertEqual(item.id, reservedID)
        }

        let retryInvocations = await retryTransport.recordedInvocations()
        XCTAssertEqual(retryMetadataRequests.count, 1)
        XCTAssertEqual(retryInvocations.count, 2)
        XCTAssertEqual(retryInvocations[0].request.httpMethod, "POST")
        XCTAssertTrue(
            String(decoding: retryInvocations[0].body, as: UTF8.self)
                .contains(#""id":"relaunch-reserved-manifest-id""#)
        )
        XCTAssertEqual(retryInvocations[1].request.httpMethod, "PATCH")
        XCTAssertEqual(
            retryInvocations[1].request.url?.lastPathComponent,
            reservedID
        )

        let finalStore = try makeMetadataStore()
        let committedSnapshot = await finalStore.fileIDSnapshot(
            for: "manifest",
            accountID: accountID
        )
        XCTAssertEqual(committedSnapshot.fileID, reservedID)
        XCTAssertEqual(committedSnapshot.status, .committed)
    }

    @MainActor
    func testCommittedHardDeletedFileGetsFreshGeneratedID() async throws {
        let accountID = "google-user-hard-deleted-committed"
        let staleID = "committed-deleted-manifest-id"
        let freshID = "fresh-generated-manifest-id"
        let metadataStore = try makeMetadataStore()
        await metadataStore.setFileID(
            staleID,
            for: "manifest",
            accountID: accountID
        )
        let metadataRequests = RequestCounter()
        URLProtocolStub.setHandler { request in
            switch metadataRequests.next() {
            case 0:
                XCTAssertEqual(
                    request.url?.path,
                    "/drive/v3/files/\(staleID)"
                )
                return try Self.response(
                    for: request,
                    status: 404,
                    json: ["error": ["errors": []]]
                )
            case 1:
                XCTAssertEqual(request.url?.path, "/drive/v3/files")
                return try Self.response(
                    for: request,
                    json: ["files": []]
                )
            case 2:
                XCTAssertEqual(
                    request.url?.path,
                    "/drive/v3/files/generateIds"
                )
                return try Self.response(
                    for: request,
                    json: ["ids": [freshID]]
                )
            default:
                throw StubError.unexpectedRequest(
                    request.url?.absoluteString ?? "nil"
                )
            }
        }
        let uploadTransport = try RecordingDriveUploadTransport(
            responseJSON: [
                "id": freshID,
                "name": "manifest.json",
            ]
        )
        let client = DriveAPIClient(
            tokenProvider: { _ in "test-token" },
            metadataStore: metadataStore,
            session: URLProtocolStub.session(),
            uploadTransport: uploadTransport
        )
        try await client.activateAccount(
            accountID,
            folders: DriveFolderConnection(
                rootID: "root-a",
                dailyID: "daily-a",
                name: "Archive A"
            )
        )

        let item = try await client.upsertJSON(
            named: "manifest.json",
            parentID: "root-a",
            kind: "manifest",
            date: nil,
            data: Data("{}".utf8)
        )

        let invocations = await uploadTransport.recordedInvocations()
        XCTAssertEqual(item.id, freshID)
        XCTAssertEqual(metadataRequests.count, 3)
        XCTAssertEqual(invocations.count, 1)
        XCTAssertEqual(invocations[0].request.httpMethod, "POST")
        XCTAssertTrue(
            String(decoding: invocations[0].body, as: UTF8.self)
                .contains(#""id":"fresh-generated-manifest-id""#)
        )
        XCTAssertFalse(
            String(decoding: invocations[0].body, as: UTF8.self)
                .contains(#""id":"committed-deleted-manifest-id""#)
        )
        let cachedSnapshot = await metadataStore.fileIDSnapshot(
            for: "manifest",
            accountID: accountID
        )
        XCTAssertEqual(cachedSnapshot.fileID, freshID)
        XCTAssertEqual(cachedSnapshot.status, .committed)
    }

    @MainActor
    func testVerifiedCommittedFileDeletedBeforePatchGetsFreshID()
        async throws
    {
        let accountID = "google-user-delete-race"
        let staleID = "verified-then-deleted-manifest-id"
        let freshID = "fresh-id-after-delete-race"
        let metadataStore = try makeMetadataStore()
        await metadataStore.setFileID(
            staleID,
            for: "manifest",
            accountID: accountID
        )
        let metadataRequests = RequestCounter()
        URLProtocolStub.setHandler { request in
            switch metadataRequests.next() {
            case 0:
                XCTAssertEqual(
                    request.url?.path,
                    "/drive/v3/files/\(staleID)"
                )
                return try Self.response(
                    for: request,
                    json: [
                        "id": staleID,
                        "name": "manifest.json",
                        "mimeType": "application/json",
                        "trashed": false,
                        "parents": ["root-a"],
                        "appProperties": [
                            "healthMuleKind": "manifest"
                        ],
                    ]
                )
            case 1:
                XCTAssertEqual(request.url?.path, "/drive/v3/files")
                return try Self.response(
                    for: request,
                    json: ["files": []]
                )
            case 2:
                XCTAssertEqual(
                    request.url?.path,
                    "/drive/v3/files/generateIds"
                )
                return try Self.response(
                    for: request,
                    json: ["ids": [freshID]]
                )
            default:
                throw StubError.unexpectedRequest(
                    request.url?.absoluteString ?? "nil"
                )
            }
        }
        let uploadTransport = try RecordingDriveUploadTransport(
            responseJSON: [
                "id": freshID,
                "name": "manifest.json",
            ],
            responseStatuses: [404, 200]
        )
        let client = DriveAPIClient(
            tokenProvider: { _ in "test-token" },
            metadataStore: metadataStore,
            session: URLProtocolStub.session(),
            uploadTransport: uploadTransport
        )
        try await client.activateAccount(
            accountID,
            folders: DriveFolderConnection(
                rootID: "root-a",
                dailyID: "daily-a",
                name: "Archive A"
            )
        )

        let item = try await client.upsertJSON(
            named: "manifest.json",
            parentID: "root-a",
            kind: "manifest",
            date: nil,
            data: Data("{}".utf8)
        )

        let invocations = await uploadTransport.recordedInvocations()
        XCTAssertEqual(item.id, freshID)
        XCTAssertEqual(metadataRequests.count, 3)
        XCTAssertEqual(invocations.count, 2)
        XCTAssertEqual(invocations[0].request.httpMethod, "PATCH")
        XCTAssertEqual(
            invocations[0].request.url?.lastPathComponent,
            staleID
        )
        XCTAssertEqual(invocations[1].request.httpMethod, "POST")
        XCTAssertTrue(
            String(decoding: invocations[1].body, as: UTF8.self)
                .contains(#""id":"fresh-id-after-delete-race""#)
        )
        let cachedSnapshot = await metadataStore.fileIDSnapshot(
            for: "manifest",
            accountID: accountID
        )
        XCTAssertEqual(cachedSnapshot.fileID, freshID)
        XCTAssertEqual(cachedSnapshot.status, .committed)
    }

    @MainActor
    func testDelayedBackgroundUpload401RefreshesTokenOnce() async throws {
        let accountID = "google-user-a"

        let metadataStore = try makeMetadataStore()
        await metadataStore.setFileID(
            "manifest-a",
            for: "manifest",
            accountID: accountID
        )
        let tokenRequests = RequestCounter()
        let uploadTransport = try RecordingDriveUploadTransport(
            responseJSON: [
                "id": "manifest-a",
                "name": "manifest.json",
            ],
            responseStatuses: [401, 200]
        )
        let session = Self.cachedArtifactValidationSession(
            fileID: "manifest-a",
            parentID: "root-a"
        )
        let client = DriveAPIClient(
            tokenProvider: { _ in
                switch tokenRequests.next() {
                case 0:
                    "validation-token"
                case 1:
                    "expired-in-background"
                default:
                    "refreshed-token"
                }
            },
            metadataStore: metadataStore,
            session: session,
            uploadTransport: uploadTransport
        )
        try await client.activateAccount(
            accountID,
            folders: DriveFolderConnection(
                rootID: "root-a",
                dailyID: "daily-a",
                name: "Archive A"
            )
        )

        let item = try await client.upsertJSON(
            named: "manifest.json",
            parentID: "root-a",
            kind: "manifest",
            date: nil,
            data: Data("{}".utf8)
        )

        let invocations = await uploadTransport.recordedInvocations()
        XCTAssertEqual(item.id, "manifest-a")
        XCTAssertEqual(tokenRequests.count, 3)
        XCTAssertEqual(invocations.count, 2)
        XCTAssertEqual(
            invocations.map {
                $0.request.value(forHTTPHeaderField: "Authorization")
            },
            [
                "Bearer expired-in-background",
                "Bearer refreshed-token",
            ]
        )
        XCTAssertNotEqual(
            invocations[0].operationID,
            invocations[1].operationID
        )
    }

    @MainActor
    func testRepeatedBackgroundUpload401RequiresReauthorization()
        async throws
    {
        let accountID = "google-user-a"

        let metadataStore = try makeMetadataStore()
        await metadataStore.setFileID(
            "manifest-a",
            for: "manifest",
            accountID: accountID
        )
        let tokenRequests = RequestCounter()
        let uploadTransport = try RecordingDriveUploadTransport(
            responseJSON: ["error": ["errors": []]],
            responseStatuses: [401, 401, 200]
        )
        let session = Self.cachedArtifactValidationSession(
            fileID: "manifest-a",
            parentID: "root-a"
        )
        let client = DriveAPIClient(
            tokenProvider: { _ in
                "token-\(tokenRequests.next())"
            },
            metadataStore: metadataStore,
            session: session,
            uploadTransport: uploadTransport
        )
        try await client.activateAccount(
            accountID,
            folders: DriveFolderConnection(
                rootID: "root-a",
                dailyID: "daily-a",
                name: "Archive A"
            )
        )

        do {
            _ = try await client.upsertJSON(
                named: "manifest.json",
                parentID: "root-a",
                kind: "manifest",
                date: nil,
                data: Data("{}".utf8)
            )
            XCTFail("Expected reauthorization")
        } catch let error as DriveAPIError {
            guard case .reauthorizationRequired = error else {
                return XCTFail(
                    "Expected reauthorizationRequired, got \(error)"
                )
            }
        }

        let invocations = await uploadTransport.recordedInvocations()
        XCTAssertEqual(tokenRequests.count, 3)
        XCTAssertEqual(invocations.count, 2)
    }

}
