import Foundation
import HealthMuleCore
import Synchronization
import XCTest
@testable import HealthMule

final class DriveAPIClientTests: XCTestCase {
    let suiteName = "DriveAPIClientTests.\(UUID().uuidString)"

    override func tearDown() {
        URLProtocolStub.removeHandler()
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func temporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        removeAfterTest(directory)
        return directory
    }

    nonisolated func makeMetadataStore(
        legacyData: Data? = nil,
        successfulConditionalWriteBarrier:
            (@Sendable () async -> Void)? = nil
    ) throws -> DriveMetadataStore {
        let suiteName = suiteName
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        if let legacyData {
            defaults.set(legacyData, forKey: "drive.metadata.v1")
        }
        let directory = Self.metadataDirectory(for: suiteName)
        removeAfterTest(directory)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return DriveMetadataStore(
            directoryURL: directory,
            defaults: defaults,
            successfulConditionalWriteBarrier:
                successfulConditionalWriteBarrier
        )
    }

    private func removeAfterTest(_ directory: URL) {
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        }
    }

    nonisolated static func metadataDirectory(for suiteName: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "healthmule-drive-metadata-\(suiteName)",
            isDirectory: true
        )
    }

    @MainActor
    func waitForCount(
        _ expected: Int,
        file: StaticString = #filePath,
        line: UInt = #line,
        read: @MainActor () async -> Int
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        var actual = await read()
        while actual != expected && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            actual = await read()
        }
        XCTAssertEqual(actual, expected, file: file, line: line)
    }

    @MainActor
    static func makeClient(
        metadataStore: DriveMetadataStore
    ) -> DriveAPIClient {
        let session = URLProtocolStub.session()
        return DriveAPIClient(
            tokenProvider: { _ in "test-token" },
            metadataStore: metadataStore,
            session: session,
            uploadTransport: TestSessionDriveUploadTransport(
                session: session
            )
        )
    }

    nonisolated static func response(
        for request: URLRequest,
        status: Int = 200,
        json: Any
    ) throws -> (HTTPURLResponse, Data) {
        let response = try XCTUnwrap(
            HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )
        )
        return (
            response,
            try JSONSerialization.data(withJSONObject: json)
        )
    }

    nonisolated static func cachedArtifactValidationSession(
        fileID: String,
        parentID: String
    ) -> URLSession {
        URLProtocolStub.setHandler { request in
            guard
                request.httpMethod == "GET",
                request.url?.path == "/drive/v3/files/\(fileID)"
            else {
                throw StubError.unexpectedRequest(
                    request.url?.absoluteString ?? "nil"
                )
            }
            return try Self.response(
                for: request,
                json: [
                    "id": fileID,
                    "name": "manifest.json",
                    "mimeType": "application/json",
                    "trashed": false,
                    "parents": [parentID],
                    "appProperties": ["healthMuleKind": "manifest"],
                ]
            )
        }
        return URLProtocolStub.session()
    }
}

struct TestSessionDriveUploadTransport: DriveUploadTransport {
    let session: URLSession

    func transition(toDestinationScopeID _: String?) async throws {}

    func upload(
        request: URLRequest,
        body: Data,
        operationID _: String,
        destinationScopeID _: String
    ) async throws -> DriveUploadResponse {
        var request = request
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        return DriveUploadResponse(data: data, response: response)
    }
}

actor RecordingDriveUploadTransport: DriveUploadTransport {
    struct Invocation: @unchecked Sendable {
        let request: URLRequest
        let body: Data
        let operationID: String
        let destinationScopeID: String
    }

    private let responseData: Data
    private let responseStatuses: [Int]
    private var invocations: [Invocation] = []
    private var responseIndex = 0
    private var destinationTransitions: [String?] = []

    init(
        responseJSON: Any,
        responseStatuses: [Int] = [200]
    ) throws {
        responseData = try JSONSerialization.data(withJSONObject: responseJSON)
        self.responseStatuses = responseStatuses.isEmpty
            ? [200]
            : responseStatuses
    }

    func upload(
        request: URLRequest,
        body: Data,
        operationID: String,
        destinationScopeID: String
    ) async throws -> DriveUploadResponse {
        invocations.append(
            Invocation(
                request: request,
                body: body,
                operationID: operationID,
                destinationScopeID: destinationScopeID
            )
        )
        let status = responseStatuses[
            min(responseIndex, responseStatuses.count - 1)
        ]
        responseIndex += 1
        let response = try XCTUnwrap(
            HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )
        )
        return DriveUploadResponse(data: responseData, response: response)
    }

    func recordedInvocations() -> [Invocation] {
        invocations
    }

    func recordedDestinationTransitions() -> [String?] {
        destinationTransitions
    }

    func transition(
        toDestinationScopeID destinationScopeID: String?
    ) async throws {
        destinationTransitions.append(destinationScopeID)
    }
}

final class StringRecorder: Sendable {
    private let storage = Mutex<[String]>([])

    var values: [String] {
        storage.withLock { $0 }
    }

    func append(_ value: String) {
        storage.withLock { $0.append(value) }
    }
}

final class RequestCounter: Sendable {
    private let value = Mutex(0)

    var count: Int {
        value.withLock { $0 }
    }

    func next() -> Int {
        value.withLock { count in
            defer { count += 1 }
            return count
        }
    }
}

enum StubError: Error {
    case unexpectedRequest(String)
}

final class URLProtocolStub: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let handler = Mutex<Handler?>(nil)

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolStub.self]
        return URLSession(configuration: configuration)
    }

    static func setHandler(_ handler: @escaping Handler) {
        self.handler.withLock { $0 = handler }
    }

    static func removeHandler() {
        handler.withLock { $0 = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        do {
            guard let handler = Self.handler.withLock({ $0 }) else {
                throw StubError.unexpectedRequest("No request handler installed")
            }
            let (response, data) = try handler(request)
            client?.urlProtocol(
                self,
                didReceive: response,
                cacheStoragePolicy: .notAllowed
            )
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
