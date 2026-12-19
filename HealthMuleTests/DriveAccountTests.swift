import Foundation
import HealthMuleCore
import XCTest
@testable import HealthMule

extension DriveAPIClientTests {
    @MainActor
    func testTrashExportsDiscoversAllPagesAndPreservesUnrelatedItems() async throws {
        let store = try makeMetadataStore()
        let requests = RequestCounter()
        URLProtocolStub.setHandler { request in
            let index = requests.next()
            switch index {
            case 0:
                XCTAssertEqual(request.httpMethod, "GET")
                let query = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems
                let filter = query?.first(where: { $0.name == "q" })?.value ?? ""
                XCTAssertTrue(filter.contains("'me' in owners"))
                XCTAssertTrue(filter.contains("healthMuleKind"))
                return try Self.response(for: request, json: [
                    "nextPageToken": "second",
                    "files": [
                        ["id": "daily", "mimeType": "application/json", "trashed": false, "ownedByMe": true,
                         "appProperties": ["healthMuleKind": "daily", "healthMuleDate": "2026-10-18"]],
                        ["id": "unrelated", "mimeType": "application/json", "trashed": false],
                        ["id": "someone-elses-export", "mimeType": "application/json", "trashed": false,
                         "ownedByMe": false, "appProperties": ["healthMuleKind": "manifest"]],
                        ["id": "folder", "mimeType": "application/vnd.google-apps.folder", "trashed": false, "ownedByMe": true,
                         "appProperties": ["healthMuleKind": "root"]],
                    ],
                ])
            case 1:
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertTrue(request.url?.query?.contains("pageToken=second") == true)
                return try Self.response(for: request, json: ["files": [
                    ["id": "manifest", "mimeType": "application/json", "trashed": false, "ownedByMe": true,
                     "appProperties": ["healthMuleKind": "manifest"]],
                ]])
            case 2, 3:
                let id = index == 2 ? "daily" : "manifest"
                XCTAssertEqual(request.httpMethod, "PATCH")
                XCTAssertEqual(request.url?.lastPathComponent, id)
                let body = try JSONSerialization.jsonObject(with: Self.requestBody(request)) as? [String: Bool]
                XCTAssertEqual(body, ["trashed": true])
                return try Self.response(for: request, json: ["id": id, "trashed": true])
            default:
                throw StubError.unexpectedRequest("unexpected trash request")
            }
        }
        let client = Self.makeClient(metadataStore: store)
        let count = try await client.trashExports(for: "account")
        XCTAssertEqual(count, 2)
        XCTAssertEqual(requests.count, 4)
        do {
            _ = try await client.ensureAppFoldersForActiveAccount()
            XCTFail("Trashing must leave uploads inactive")
        } catch DriveAPIError.accountNotReady {}
    }

    @MainActor
    func testTrashExportsReportsPartialFailure() async throws {
        let store = try makeMetadataStore()
        let requests = RequestCounter()
        URLProtocolStub.setHandler { request in
            switch requests.next() {
            case 0:
                return try Self.response(for: request, json: ["files": ["first", "second"].map {
                    ["id": $0, "mimeType": "application/json", "trashed": false, "ownedByMe": true,
                     "appProperties": ["healthMuleKind": "manifest"]] as [String: Any]
                }])
            case 1:
                return try Self.response(for: request, json: ["id": "first", "trashed": true])
            case 2:
                return try Self.response(for: request, status: 403, json: ["error": ["errors": [["reason": "insufficientFilePermissions"]]]])
            default:
                throw StubError.unexpectedRequest("unexpected retry")
            }
        }
        do {
            _ = try await Self.makeClient(metadataStore: store).trashExports(for: "account")
            XCTFail("Expected partial failure")
        } catch let error as DriveExportTrashFailure {
            XCTAssertEqual(error.trashedCount, 1)
            guard let underlying = error.underlying as? DriveAPIError,
                  case .remote(let status, let reason, _) = underlying else {
                return XCTFail("Expected the underlying Drive error")
            }
            XCTAssertEqual(status, 403)
            XCTAssertEqual(reason, "insufficientFilePermissions")
        }
        XCTAssertEqual(requests.count, 3)
    }

    @MainActor
    func testTrashExportsDoesNotMutateBeforeDiscoveryCompletes() async throws {
        let store = try makeMetadataStore()
        let requests = RequestCounter()
        URLProtocolStub.setHandler { request in
            XCTAssertEqual(request.httpMethod, "GET")
            if requests.next() == 0 {
                return try Self.response(for: request, json: ["nextPageToken": "second", "files": [
                    ["id": "first", "mimeType": "application/json", "trashed": false, "ownedByMe": true,
                     "appProperties": ["healthMuleKind": "manifest"]],
                ]])
            }
            return try Self.response(for: request, status: 503, json: ["error": ["errors": [["reason": "backendError"]]]])
        }
        do {
            _ = try await Self.makeClient(metadataStore: store).trashExports(for: "account")
            XCTFail("Expected discovery failure")
        } catch let error as DriveExportTrashFailure {
            XCTAssertEqual(error.trashedCount, 0)
        }
        XCTAssertEqual(requests.count, 2)
    }

    private nonisolated static func requestBody(_ request: URLRequest) throws -> Data {
        if let data = request.httpBody { return data }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 512)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    @MainActor
    func testDriveSetupRetryPreservesFolderFailure() async throws {
        let directory = temporaryDirectory()
        let metadata = try makeMetadataStore()
        let account = GoogleAccount(id: "account", email: nil)
        let auth = CleanupGoogleAuth()
        auth.restoredConnection = .authorized(account)
        URLProtocolStub.setHandler { request in
            XCTAssertEqual(request.httpMethod, "GET")
            return try Self.response(for: request, status: 403, json: [
                "error": ["errors": [["reason": "storageQuotaExceeded"]]],
            ])
        }
        let model = AppModel(
            googleConfiguration: GoogleOAuthConfiguration(
                clientID: "123-retry.apps.googleusercontent.com",
                redirectScheme: "com.googleusercontent.apps.123-retry"
            ),
            googleAuth: auth,
            driveClient: Self.makeClient(metadataStore: metadata),
            healthKit: HealthKitClient(defaultsSuiteName: suiteName),
            diagnostics: DiagnosticsRecorder(exportDirectory: directory.appendingPathComponent("diagnostics")),
            syncActivityStore: SyncActivityStore(directoryURL: directory.appendingPathComponent("activity")),
            stagingRoot: directory.appendingPathComponent("staging"),
            syncCoordinator: nil,
            syncInitializationError: nil,
            isUITesting: true,
            defaultsSuiteName: suiteName
        )
        model.googleConnection = .driveUnavailable(account)

        await model.retryGoogleRestore()

        XCTAssertEqual(model.googleConnection, .driveUnavailable(account))
        guard case .failed(.googleConnection, let message) = model.operationState else {
            return XCTFail("The retry must finish with the folder error")
        }
        XCTAssertEqual(message, "Google Drive request failed (403: storageQuotaExceeded).")
    }

    @MainActor
    func testConnectedAccountCleanupFinishesAfterConnectionStateChanges() async throws {
        let directory = temporaryDirectory()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let metadata = try makeMetadataStore()
        let auth = CleanupGoogleAuth()
        let requests = RequestCounter()
        URLProtocolStub.setHandler { request in
            XCTAssertEqual(request.httpMethod, "GET")
            _ = requests.next()
            return try Self.response(for: request, json: ["files": []])
        }
        let model = AppModel(
            googleConfiguration: GoogleOAuthConfiguration(
                clientID: "123-cleanup.apps.googleusercontent.com",
                redirectScheme: "com.googleusercontent.apps.123-cleanup"
            ),
            googleAuth: auth,
            driveClient: Self.makeClient(metadataStore: metadata),
            healthKit: HealthKitClient(defaultsSuiteName: suiteName),
            diagnostics: DiagnosticsRecorder(exportDirectory: directory.appendingPathComponent("diagnostics")),
            syncActivityStore: SyncActivityStore(directoryURL: directory.appendingPathComponent("activity")),
            stagingRoot: directory.appendingPathComponent("staging"),
            syncCoordinator: nil,
            syncInitializationError: nil,
            isUITesting: true,
            defaultsSuiteName: suiteName
        )
        model.googleConnection = .connected(GoogleConnection(
            account: GoogleAccount(id: "account", email: nil),
            folderID: "folder",
            folderName: "Apple Health Sync"
        ))

        await model.trashDriveExports()

        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(auth.disconnectCount, 1)
        XCTAssertEqual(model.googleConnection, .disconnected)
        guard case .succeeded(.driveDeletion, _) = model.operationState else {
            return XCTFail("Cleanup must finish rather than retaining a stale working epoch")
        }
        XCTAssertTrue(defaults.bool(forKey: "sync.driveExportsPaused"))
    }

    @MainActor
    func testAccountChangedTokenIsTransientNotReady() async throws {
        let accountID = "google-user-a"

        let metadataStore = try makeMetadataStore()
        await metadataStore.setFileID(
            "manifest-a",
            for: "manifest",
            accountID: accountID
        )
        let client = DriveAPIClient(
            tokenProvider: { _ in throw GoogleAuthError.accountChanged },
            metadataStore: metadataStore,
            uploadTransport: TestSessionDriveUploadTransport(
                session: URLSession(configuration: .ephemeral)
            )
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
            XCTFail("Expected an account-not-ready error")
        } catch let error as DriveAPIError {
            guard case .accountNotReady = error else {
                return XCTFail("Expected accountNotReady, got \(error)")
            }
            XCTAssertTrue(error.isRetryable)
        }
    }

    @MainActor
    func testUpsertUsesActivatedAccountNamespace() async throws {
        let firstAccountID = "google-user-a"
        let secondAccountID = "google-user-b"

        let metadataStore = try makeMetadataStore()
        await metadataStore.setFileID(
            "manifest-a",
            for: "manifest",
            accountID: firstAccountID
        )
        await metadataStore.setFileID(
            "manifest-b",
            for: "manifest",
            accountID: secondAccountID
        )
        let requestedAccounts = StringRecorder()

        URLProtocolStub.setHandler { request in
            guard
                let itemID = request.url?.lastPathComponent,
                ["manifest-a", "manifest-b"].contains(itemID)
            else {
                throw StubError.unexpectedRequest(
                    request.url?.absoluteString ?? "nil"
                )
            }
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                itemID == "manifest-a"
                    ? "Bearer token-for-\(firstAccountID)"
                    : "Bearer token-for-\(secondAccountID)"
            )
            if request.httpMethod == "GET" {
                return try Self.response(
                    for: request,
                    json: [
                        "id": itemID,
                        "name": "manifest.json",
                        "mimeType": "application/json",
                        "trashed": false,
                        "parents": [
                            itemID == "manifest-a" ? "root-a" : "root-b"
                        ],
                        "appProperties": [
                            "healthMuleKind": "manifest"
                        ],
                    ]
                )
            }
            guard request.httpMethod == "PATCH" else {
                throw StubError.unexpectedRequest(request.httpMethod ?? "nil")
            }
            return try Self.response(
                for: request,
                json: ["id": itemID, "name": "manifest.json"]
            )
        }

        let session = URLProtocolStub.session()
        let client = DriveAPIClient(
            tokenProvider: { requestedAccountID in
                requestedAccounts.append(requestedAccountID)
                return "token-for-\(requestedAccountID)"
            },
            metadataStore: metadataStore,
            session: session,
            uploadTransport: TestSessionDriveUploadTransport(
                session: session
            )
        )
        let firstActivation = try await client.activateAccount(
            firstAccountID,
            folders: DriveFolderConnection(
                rootID: "root-a",
                dailyID: "daily-a",
                name: "Archive A"
            )
        )
        let firstItem = try await client.upsertJSON(
            named: "manifest.json",
            parentID: "root-a",
            kind: "manifest",
            date: nil,
            data: Data("{}".utf8)
        )
        try await client.activateAccount(
            secondAccountID,
            folders: DriveFolderConnection(
                rootID: "root-b",
                dailyID: "daily-b",
                name: "Archive B"
            )
        )
        try await client.clearActiveAccount(ifMatching: firstActivation)
        let secondItem = try await client.upsertJSON(
            named: "manifest.json",
            parentID: "root-b",
            kind: "manifest",
            date: nil,
            data: Data("{}".utf8)
        )

        XCTAssertEqual(firstItem.id, "manifest-a")
        XCTAssertEqual(secondItem.id, "manifest-b")
        XCTAssertEqual(
            requestedAccounts.values,
            [firstAccountID, firstAccountID, secondAccountID, secondAccountID]
        )
    }

    @MainActor
    func testDestinationMapsMissingActiveAccountToTransientNotReady()
        async throws
    {
        let metadataStore = try makeMetadataStore()
        let client = Self.makeClient(metadataStore: metadataStore)
        try await client.activateAccount(
            "google-user",
            folders: DriveFolderConnection(
                rootID: "root-id",
                dailyID: "daily-id",
                name: "Apple Health Sync"
            )
        )
        try await client.clearActiveAccount()
        let destination = DriveArtifactDestination(driveClient: client)
        let artifact = ExportArtifact(
            id: .manifest,
            revision: 1,
            contents: Data("{}".utf8)
        )

        do {
            try await destination.upsert(artifact)
            XCTFail("Expected the destination to require an active account")
        } catch let error as ExportDestinationError {
            XCTAssertEqual(
                error,
                .transient(code: "drive_account_not_ready")
            )
        }
    }

    @MainActor
    func testCancelledActivationCannotPublishDestination() async throws {
        let transport = SuspendingTransitionDriveUploadTransport()
        let client = DriveAPIClient(
            tokenProvider: { _ in "test-token" },
            metadataStore: try makeMetadataStore(),
            uploadTransport: transport
        )
        let activation = Task {
            try await client.activateAccount(
                "google-user-cancelled",
                folders: DriveFolderConnection(
                    rootID: "root-cancelled",
                    dailyID: "daily-cancelled",
                    name: "Cancelled Archive"
                )
            )
        }
        await transport.waitUntilTransitionStarts()
        activation.cancel()
        await transport.releaseTransition()

        do {
            _ = try await activation.value
            XCTFail("Expected activation cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await client.upsertJSON(
                named: "manifest.json",
                parentID: "root-cancelled",
                kind: "manifest",
                date: nil,
                data: Data("{}".utf8)
            )
            XCTFail("Expected the cancelled destination to remain inactive")
        } catch DriveAPIError.accountNotReady {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

}

private actor SuspendingTransitionDriveUploadTransport:
    DriveUploadTransport
{
    private var transitionStarted = false
    private var transitionReleased = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func transition(toDestinationScopeID _: String?) async throws {
        transitionStarted = true
        let startWaiters = startWaiters
        self.startWaiters.removeAll()
        startWaiters.forEach { $0.resume() }
        guard !transitionReleased else { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func upload(
        request _: URLRequest,
        body _: Data,
        operationID _: String,
        destinationScopeID _: String
    ) async throws -> DriveUploadResponse {
        throw URLError(.unsupportedURL)
    }

    func waitUntilTransitionStarts() async {
        guard !transitionStarted else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func releaseTransition() {
        transitionReleased = true
        let releaseWaiters = releaseWaiters
        self.releaseWaiters.removeAll()
        releaseWaiters.forEach { $0.resume() }
    }
}

@MainActor
private final class CleanupGoogleAuth: GoogleAuthenticating {
    private(set) var disconnectCount = 0
    var restoredConnection: GoogleConnectionState = .disconnected
    func restore() async throws -> GoogleConnectionState { restoredConnection }
    func connect() async throws -> GoogleConnectionState { .disconnected }
    func accessToken(for expectedAccountID: String) async throws -> String { "test-token" }
    func disconnect() async throws { disconnectCount += 1 }
}
