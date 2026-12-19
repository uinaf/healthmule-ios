import Foundation
import HealthMuleCore
import XCTest
@testable import HealthMule

extension DriveAPIClientTests {
    @MainActor
    func testCancellingOneFolderWaiterKeepsSharedCreationRunning()
        async throws
    {
        let accountID = "google-user-concurrent-folders"
        let firstDiscoveryStarted = expectation(
            description: "root discovery started"
        )
        let releaseFirstDiscovery = DispatchSemaphore(value: 0)
        defer { releaseFirstDiscovery.signal() }

        let requests = RequestCounter()
        URLProtocolStub.setHandler { request in
            let requestIndex = requests.next()
            if requestIndex == 0 {
                firstDiscoveryStarted.fulfill()
                guard
                    releaseFirstDiscovery.wait(
                        timeout: .now() + 5
                    ) == .success
                else {
                    throw URLError(.timedOut)
                }
            }

            switch requestIndex {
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
                    json: ["ids": ["generated-root-id"]]
                )
            case 2:
                XCTAssertEqual(request.httpMethod, "POST")
                return try Self.response(
                    for: request,
                    json: [
                        "id": "generated-root-id",
                        "name": "Apple Health Sync",
                        "mimeType":
                            "application/vnd.google-apps.folder",
                        "trashed": false,
                        "parents": ["root"],
                        "appProperties": [
                            "healthMuleKind": "root"
                        ],
                    ]
                )
            case 3:
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.path, "/drive/v3/files")
                return try Self.response(
                    for: request,
                    json: ["files": []]
                )
            case 4:
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(
                    request.url?.path,
                    "/drive/v3/files/generateIds"
                )
                return try Self.response(
                    for: request,
                    json: ["ids": ["generated-daily-id"]]
                )
            case 5:
                XCTAssertEqual(request.httpMethod, "POST")
                return try Self.response(
                    for: request,
                    json: [
                        "id": "generated-daily-id",
                        "name": "daily",
                        "mimeType":
                            "application/vnd.google-apps.folder",
                        "trashed": false,
                        "parents": ["generated-root-id"],
                        "appProperties": [
                            "healthMuleKind": "daily-folder"
                        ],
                    ]
                )
            default:
                throw StubError.unexpectedRequest(
                    request.url?.absoluteString ?? "nil"
                )
            }
        }

        let metadataStore = try makeMetadataStore()
        let client = Self.makeClient(metadataStore: metadataStore)
        let first = Task {
            try await client.ensureAppFolders(for: accountID)
        }
        await fulfillment(of: [firstDiscoveryStarted], timeout: 2)
        let second = Task {
            try await client.ensureAppFolders(for: accountID)
        }
        try await waitForCount(2) {
            await client.folderReservationCallerCount(for: accountID)
        }
        XCTAssertEqual(requests.count, 1)

        second.cancel()
        do {
            _ = try await second.value
            XCTFail("Expected the second caller to cancel promptly")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(requests.count, 1)

        releaseFirstDiscovery.signal()
        let firstConnection = try await first.value

        XCTAssertEqual(firstConnection.rootID, "generated-root-id")
        XCTAssertEqual(firstConnection.dailyID, "generated-daily-id")
        XCTAssertEqual(requests.count, 6)
    }

    @MainActor
    func testManagedFolderCacheIsIsolatedByAccount() async throws {
        let firstAccountID = "google-user-a"
        let secondAccountID = "google-user-b"

        let metadataStore = try makeMetadataStore()
        await metadataStore.setRootID("root-a", for: firstAccountID)
        await metadataStore.setDailyID("daily-a", for: firstAccountID)
        await metadataStore.setRootID("root-b", for: secondAccountID)
        await metadataStore.setDailyID("daily-b", for: secondAccountID)

        URLProtocolStub.setHandler { request in
            guard request.httpMethod == "GET" else {
                throw StubError.unexpectedRequest(request.httpMethod ?? "nil")
            }
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)

            let item: [String: Any]
            switch request.url?.path {
            case "/drive/v3/files/root-a":
                item = [
                    "id": "root-a",
                    "name": "Archive A",
                    "mimeType": "application/vnd.google-apps.folder",
                    "trashed": false,
                    "parents": ["archive-parent-a"],
                ]
            case "/drive/v3/files/daily-a":
                item = [
                    "id": "daily-a",
                    "name": "daily",
                    "mimeType": "application/vnd.google-apps.folder",
                    "trashed": false,
                    "parents": ["root-a"],
                ]
            case "/drive/v3/files/root-b":
                item = [
                    "id": "root-b",
                    "name": "Archive B",
                    "mimeType": "application/vnd.google-apps.folder",
                    "trashed": false,
                    "parents": ["archive-parent-b"],
                ]
            case "/drive/v3/files/daily-b":
                item = [
                    "id": "daily-b",
                    "name": "daily",
                    "mimeType": "application/vnd.google-apps.folder",
                    "trashed": false,
                    "parents": ["root-b"],
                ]
            default:
                throw StubError.unexpectedRequest(
                    request.url?.absoluteString ?? "nil"
                )
            }

            return try Self.response(for: request, json: item)
        }

        let client = Self.makeClient(metadataStore: metadataStore)
        let firstConnection = try await client.ensureAppFolders(
            for: firstAccountID
        )
        let secondConnection = try await client.ensureAppFolders(
            for: secondAccountID
        )

        XCTAssertEqual(firstConnection.rootID, "root-a")
        XCTAssertEqual(firstConnection.dailyID, "daily-a")
        XCTAssertEqual(firstConnection.name, "Archive A")
        XCTAssertEqual(secondConnection.rootID, "root-b")
        XCTAssertEqual(secondConnection.dailyID, "daily-b")
        XCTAssertEqual(secondConnection.name, "Archive B")
    }

    @MainActor
    func testFolderTransitionRejectsDelayedOldUploadCacheWrite()
        async throws
    {
        let accountID = "google-user-a"
        let requestStarted = expectation(description: "old upload started")
        let releaseResponse = DispatchSemaphore(value: 0)
        defer { releaseResponse.signal() }

        let metadataStore = try makeMetadataStore()
        await metadataStore.setRootID("old-root", for: accountID)
        await metadataStore.setDailyID("old-daily", for: accountID)
        await metadataStore.commitFolders(
            rootID: "old-root",
            dailyID: "old-daily",
            for: accountID
        )
        await metadataStore.setFileID(
            "old-manifest",
            for: "manifest",
            accountID: accountID
        )

        URLProtocolStub.setHandler { request in
            if request.httpMethod == "GET" {
                return try Self.response(
                    for: request,
                    json: [
                        "id": "old-manifest",
                        "name": "manifest.json",
                        "mimeType": "application/json",
                        "trashed": false,
                        "parents": ["old-root"],
                        "appProperties": [
                            "healthMuleKind": "manifest"
                        ],
                    ]
                )
            }
            XCTAssertEqual(request.httpMethod, "PATCH")
            XCTAssertEqual(
                request.url?.path,
                "/upload/drive/v3/files/old-manifest"
            )
            requestStarted.fulfill()
            guard releaseResponse.wait(timeout: .now() + 5) == .success else {
                throw StubError.unexpectedRequest("response release timed out")
            }
            return try Self.response(
                for: request,
                json: ["id": "old-manifest", "name": "manifest.json"]
            )
        }

        let client = Self.makeClient(metadataStore: metadataStore)
        try await client.activateAccount(
            accountID,
            folders: DriveFolderConnection(
                rootID: "old-root",
                dailyID: "old-daily",
                name: "Old Archive"
            )
        )
        let oldUpload = Task {
            do {
                _ = try await client.upsertJSON(
                    named: "manifest.json",
                    parentID: "old-root",
                    kind: "manifest",
                    date: nil,
                    data: Data("{}".utf8)
                )
                return nil as DriveAPIError?
            } catch let error as DriveAPIError {
                return error
            } catch {
                XCTFail("Unexpected error: \(error)")
                return nil
            }
        }

        await fulfillment(of: [requestStarted], timeout: 5)
        await metadataStore.setRootID("new-root", for: accountID)
        await metadataStore.setDailyID("new-daily", for: accountID)
        await metadataStore.commitFolders(
            rootID: "new-root",
            dailyID: "new-daily",
            for: accountID
        )
        releaseResponse.signal()

        let error = await oldUpload.value
        guard let error else {
            return XCTFail("Expected accountNotReady")
        }
        guard case .accountNotReady = error else {
            return XCTFail("Expected accountNotReady, got \(error)")
        }
        let staleFileID = await metadataStore.fileID(
            for: "manifest",
            accountID: accountID
        )
        XCTAssertNil(staleFileID)
    }

    @MainActor
    func testArtifactUpsertDoesNotRefetchActivatedFolders() async throws {
        let accountID = "google-user-a"

        let metadataStore = try makeMetadataStore()
        await metadataStore.setFileID(
            "manifest-a",
            for: "manifest",
            accountID: accountID
        )
        await metadataStore.setFileID(
            "day-a",
            for: "daily:2026-07-23",
            accountID: accountID
        )

        URLProtocolStub.setHandler { request in
            let path = request.url?.path ?? ""
            if
                path == "/drive/v3/files/root-a"
                    || path == "/drive/v3/files/daily-a"
            {
                throw StubError.unexpectedRequest(path)
            }
            if request.httpMethod == "GET" {
                let fileID = path.split(separator: "/").last.map(String.init)
                let item: [String: Any]
                switch fileID {
                case "manifest-a":
                    item = [
                        "id": "manifest-a",
                        "name": "manifest.json",
                        "mimeType": "application/json",
                        "trashed": false,
                        "parents": ["root-a"],
                        "appProperties": [
                            "healthMuleKind": "manifest"
                        ],
                    ]
                case "day-a":
                    item = [
                        "id": "day-a",
                        "name": "2026-07-23.json",
                        "mimeType": "application/json",
                        "trashed": false,
                        "parents": ["daily-a"],
                        "appProperties": [
                            "healthMuleKind": "daily",
                            "healthMuleDate": "2026-07-23",
                        ],
                    ]
                default:
                    throw StubError.unexpectedRequest(
                        request.url?.absoluteString ?? "nil"
                    )
                }
                return try Self.response(for: request, json: item)
            }
            return try Self.response(
                for: request,
                json: [
                    "id": path.split(separator: "/").last.map(String.init)
                        ?? "unknown"
                ]
            )
        }

        let client = Self.makeClient(metadataStore: metadataStore)
        try await client.activateAccount(
            accountID,
            folders: DriveFolderConnection(
                rootID: "root-a",
                dailyID: "daily-a",
                name: "Archive A"
            )
        )
        let destination = DriveArtifactDestination(driveClient: client)
        try await destination.upsert(
            ExportArtifact(
                id: .manifest,
                revision: 1,
                contents: Data("{}".utf8)
            )
        )
        try await destination.upsert(
            ExportArtifact(
                id: .daily(try LocalDate(rawValue: "2026-07-23")),
                revision: 1,
                contents: Data("{}".utf8)
            )
        )
    }

    @MainActor
    func testOrphanedCachedRootIsRejectedBeforeTaggedRediscovery()
        async throws
    {
        let accountID = "google-user-a"

        let metadataStore = try makeMetadataStore()
        await metadataStore.setRootID("orphaned-root", for: accountID)
        let counter = RequestCounter()
        URLProtocolStub.setHandler { request in
            switch counter.next() {
            case 0:
                XCTAssertEqual(
                    request.url?.path,
                    "/drive/v3/files/orphaned-root"
                )
                return try Self.response(
                    for: request,
                    json: [
                        "id": "orphaned-root",
                        "name": "Orphaned Archive",
                        "mimeType": "application/vnd.google-apps.folder",
                        "trashed": false,
                        "parents": [],
                    ]
                )
            case 1:
                XCTAssertEqual(request.url?.path, "/drive/v3/files")
                let query = request.url?.query?.removingPercentEncoding ?? ""
                XCTAssertTrue(query.contains("value='root'"))
                XCTAssertFalse(query.contains("'root' in parents"))
                return try Self.response(
                    for: request,
                    json: [
                        "files": [[
                            "id": "moved-root",
                            "name": "Renamed Archive",
                            "mimeType": "application/vnd.google-apps.folder",
                            "trashed": false,
                            "parents": ["archive-parent"],
                        ]]
                    ]
                )
            case 2:
                XCTAssertEqual(request.url?.path, "/drive/v3/files")
                let query = request.url?.query?.removingPercentEncoding ?? ""
                XCTAssertTrue(query.contains("daily-folder"))
                XCTAssertTrue(query.contains("'moved-root' in parents"))
                return try Self.response(
                    for: request,
                    json: [
                        "files": [[
                            "id": "moved-daily",
                            "name": "daily",
                            "mimeType": "application/vnd.google-apps.folder",
                            "trashed": false,
                            "parents": ["moved-root"],
                        ]]
                    ]
                )
            default:
                throw StubError.unexpectedRequest(
                    request.url?.absoluteString ?? "nil"
                )
            }
        }

        let client = Self.makeClient(metadataStore: metadataStore)
        let connection = try await client.ensureAppFolders(for: accountID)

        XCTAssertEqual(
            connection,
            DriveFolderConnection(
                rootID: "moved-root",
                dailyID: "moved-daily",
                name: "Renamed Archive"
            )
        )
        XCTAssertEqual(counter.count, 3)
    }

    @MainActor
    func testTaggedFolderDiscoveryFollowsNextPageTokens()
        async throws
    {
        let accountID = "google-user-a"

        let metadataStore = try makeMetadataStore()
        let requests = StringRecorder()
        URLProtocolStub.setHandler { request in
            guard
                let url = request.url,
                let components = URLComponents(
                    url: url,
                    resolvingAgainstBaseURL: false
                )
            else {
                throw StubError.unexpectedRequest(
                    request.url?.absoluteString ?? "nil"
                )
            }
            var query = ""
            var pageToken: String?
            var fields = ""
            for item in components.queryItems ?? [] {
                switch item.name {
                case "q":
                    query = item.value ?? ""
                case "pageToken":
                    pageToken = item.value
                case "fields":
                    fields = item.value ?? ""
                default:
                    break
                }
            }
            requests.append("\(query)|\(pageToken ?? "first")")
            XCTAssertTrue(fields.contains("nextPageToken"))

            if query.contains("value='root'") {
                if pageToken == nil {
                    return try Self.response(
                        for: request,
                        json: [
                            "files": [[
                                "id": "orphaned-root",
                                "name": "Orphaned Archive",
                                "mimeType": "application/vnd.google-apps.folder",
                                "trashed": false,
                                "parents": [],
                            ]],
                            "nextPageToken": "root-page-2",
                        ]
                    )
                }
                XCTAssertEqual(pageToken, "root-page-2")
                return try Self.response(
                    for: request,
                    json: [
                        "files": [[
                            "id": "moved-root",
                            "name": "Renamed Archive",
                            "mimeType": "application/vnd.google-apps.folder",
                            "trashed": false,
                            "parents": ["archive-parent"],
                        ]]
                    ]
                )
            }

            XCTAssertTrue(query.contains("daily-folder"))
            if pageToken == nil {
                return try Self.response(
                    for: request,
                    json: [
                        "files": [],
                        "nextPageToken": "daily-page-2",
                    ]
                )
            }
            XCTAssertEqual(pageToken, "daily-page-2")
            return try Self.response(
                for: request,
                json: [
                    "files": [[
                        "id": "moved-daily",
                        "name": "daily",
                        "mimeType": "application/vnd.google-apps.folder",
                        "trashed": false,
                        "parents": ["moved-root"],
                    ]]
                ]
            )
        }

        let client = Self.makeClient(metadataStore: metadataStore)
        let connection = try await client.ensureAppFolders(for: accountID)

        XCTAssertEqual(connection.rootID, "moved-root")
        XCTAssertEqual(connection.dailyID, "moved-daily")
        XCTAssertEqual(requests.values.count, 4)
        XCTAssertEqual(
            requests.values[0].split(separator: "|").first,
            requests.values[1].split(separator: "|").first
        )
        XCTAssertEqual(
            requests.values[2].split(separator: "|").first,
            requests.values[3].split(separator: "|").first
        )
    }

    @MainActor
    func testTrashedCachedFolderIsReplacedByUsableDiscoveredFolder()
        async throws
    {
        let accountID = "google-user-a"

        let metadataStore = try makeMetadataStore()
        await metadataStore.setRootID("trashed-root", for: accountID)
        await metadataStore.setDailyID("daily-id", for: accountID)
        await metadataStore.setFileID(
            "old-manifest",
            for: "manifest",
            accountID: accountID
        )
        await metadataStore.setFileID(
            "old-day",
            for: "daily:2026-07-23",
            accountID: accountID
        )

        URLProtocolStub.setHandler { request in
            switch request.url?.path {
            case "/drive/v3/files/trashed-root":
                return try Self.response(
                    for: request,
                    json: [
                        "id": "trashed-root",
                        "name": "Old Archive",
                        "mimeType": "application/vnd.google-apps.folder",
                        "trashed": true,
                    ]
                )
            case "/drive/v3/files":
                XCTAssertEqual(request.httpMethod, "GET")
                let query = request.url?.query ?? ""
                if query.contains("daily-folder") {
                    return try Self.response(
                        for: request,
                        json: [
                            "files": [[
                                "id": "replacement-daily",
                                "name": "daily",
                                "mimeType": "application/vnd.google-apps.folder",
                                "trashed": false,
                                "parents": ["replacement-root"],
                            ]]
                        ]
                    )
                }
                return try Self.response(
                    for: request,
                    json: [
                        "files": [[
                            "id": "replacement-root",
                            "name": "Current Archive",
                            "mimeType": "application/vnd.google-apps.folder",
                            "trashed": false,
                            "parents": ["archive-parent"],
                        ]]
                    ]
                )
            case "/drive/v3/files/daily-id":
                return try Self.response(
                    for: request,
                    json: [
                        "id": "daily-id",
                        "name": "daily",
                        "mimeType": "application/vnd.google-apps.folder",
                        "trashed": false,
                        "parents": ["trashed-root"],
                    ]
                )
            default:
                throw StubError.unexpectedRequest(
                    request.url?.absoluteString ?? "nil"
                )
            }
        }

        let client = Self.makeClient(metadataStore: metadataStore)
        let connection = try await client.ensureAppFolders(for: accountID)
        let storedFolders = await metadataStore.folders(for: accountID)
        let staleFileID = await metadataStore.fileID(
            for: "manifest",
            accountID: accountID
        )
        let staleDailyFileID = await metadataStore.fileID(
            for: "daily:2026-07-23",
            accountID: accountID
        )

        XCTAssertEqual(connection.rootID, "replacement-root")
        XCTAssertEqual(connection.dailyID, "replacement-daily")
        XCTAssertEqual(connection.name, "Current Archive")
        XCTAssertEqual(storedFolders.rootID, "replacement-root")
        XCTAssertEqual(storedFolders.dailyID, "replacement-daily")
        XCTAssertNil(staleFileID)
        XCTAssertNil(staleDailyFileID)
    }

    @MainActor
    func testMissingCachedFolderCollisionFallsBackToFreshID() async throws {
        let accountID = "google-user-a"

        let metadataStore = try makeMetadataStore()
        await metadataStore.setRootID("stale-root", for: accountID)
        await metadataStore.setDailyID("daily-id", for: accountID)
        let counter = RequestCounter()

        URLProtocolStub.setHandler { request in
            switch counter.next() {
            case 0:
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.path, "/drive/v3/files/stale-root")
                return try Self.response(for: request, status: 404, json: [:])
            case 1:
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.url?.path, "/drive/v3/files")
                return try Self.response(for: request, status: 409, json: [:])
            case 2:
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.path, "/drive/v3/files/stale-root")
                return try Self.response(for: request, status: 404, json: [:])
            case 3:
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.path, "/drive/v3/files")
                return try Self.response(
                    for: request,
                    json: ["files": []]
                )
            case 4:
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(
                    request.url?.path,
                    "/drive/v3/files/generateIds"
                )
                return try Self.response(
                    for: request,
                    json: ["ids": ["fresh-root"]]
                )
            case 5:
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.url?.path, "/drive/v3/files")
                return try Self.response(
                    for: request,
                    json: [
                        "id": "fresh-root",
                        "name": "Apple Health Sync",
                        "mimeType": "application/vnd.google-apps.folder",
                        "trashed": false,
                        "parents": ["drive-root"],
                    ]
                )
            case 6:
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.path, "/drive/v3/files/daily-id")
                return try Self.response(
                    for: request,
                    json: [
                        "id": "daily-id",
                        "name": "daily",
                        "mimeType": "application/vnd.google-apps.folder",
                        "trashed": false,
                        "parents": ["fresh-root"],
                    ]
                )
            default:
                throw StubError.unexpectedRequest(
                    request.url?.absoluteString ?? "nil"
                )
            }
        }

        let client = Self.makeClient(metadataStore: metadataStore)
        let connection = try await client.ensureAppFolders(for: accountID)
        let storedFolders = await metadataStore.folders(for: accountID)

        XCTAssertEqual(connection.rootID, "fresh-root")
        XCTAssertEqual(counter.count, 7)
        XCTAssertEqual(storedFolders.rootID, "fresh-root")
    }

}
