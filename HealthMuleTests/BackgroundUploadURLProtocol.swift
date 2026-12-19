import Foundation
import HealthMuleCore
import XCTest
@testable import HealthMule

final class BackgroundUploadURLProtocol: URLProtocol {
    private static let state = BackgroundUploadProtocolState()
    private let lifecycleLock = NSLock()
    private var lifecycleGeneration: UInt64?
    private var releaseResponse: DispatchSemaphore?
    private var isWaitingForRelease = false
    private var isStopped = false

    static var stopLoadingCount: Int {
        state.stopLoadingCount
    }

    static var startedRequestPaths: [String] {
        state.startedRequestPaths
    }

    static func configure(
        requestStarted: XCTestExpectation,
        requestReleased: XCTestExpectation,
        releaseResponse: DispatchSemaphore,
        completionErrorCode: URLError.Code? = nil
    ) {
        state.configure(
            requestStarted: requestStarted,
            requestReleased: requestReleased,
            releaseResponse: releaseResponse,
            completionErrorCode: completionErrorCode
        )
    }

    static func reset() {
        state.reset()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let context = Self.state.markStarted(requestPath: request.url?.path)
        lifecycleLock.lock()
        lifecycleGeneration = context.generation
        releaseResponse = context.releaseResponse
        isWaitingForRelease = true
        let stoppedBeforeStart = isStopped
        lifecycleLock.unlock()
        guard !stoppedBeforeStart else { return }

        let protocolBox = BackgroundUploadProtocolBox(value: self)
        DispatchQueue.global(qos: .userInitiated).async {
            let sourceProtocol = protocolBox.value
            let released = context.waitForRelease()
            sourceProtocol.finishWaitingForRelease()
            guard released else {
                sourceProtocol.client?.urlProtocol(
                    sourceProtocol,
                    didFailWithError: URLError(.timedOut)
                )
                return
            }
            Self.state.markReleased(generation: context.generation)
            guard !sourceProtocol.wasStopped else { return }
            if let completionErrorCode = context.completionErrorCode {
                sourceProtocol.client?.urlProtocol(
                    sourceProtocol,
                    didFailWithError: URLError(completionErrorCode)
                )
                return
            }
            guard
                let url = sourceProtocol.request.url,
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )
            else {
                sourceProtocol.client?.urlProtocol(
                    sourceProtocol,
                    didFailWithError: URLError(.badServerResponse)
                )
                return
            }
            sourceProtocol.client?.urlProtocol(
                sourceProtocol,
                didReceive: response,
                cacheStoragePolicy: .notAllowed
            )
            sourceProtocol.client?.urlProtocol(
                sourceProtocol,
                didLoad: Data(
                    #"{"id":"manifest-a","name":"manifest.json"}"#.utf8
                )
            )
            sourceProtocol.client?.urlProtocolDidFinishLoading(sourceProtocol)
        }
    }

    override func stopLoading() {
        lifecycleLock.lock()
        isStopped = true
        let shouldReleaseWait = isWaitingForRelease
        isWaitingForRelease = false
        let generation = lifecycleGeneration
        let releaseResponse = releaseResponse
        lifecycleLock.unlock()
        if shouldReleaseWait {
            releaseResponse?.signal()
        }
        Self.state.recordStopLoading(generation: generation)
    }

    private func finishWaitingForRelease() {
        lifecycleLock.lock()
        isWaitingForRelease = false
        lifecycleLock.unlock()
    }

    private var wasStopped: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return isStopped
    }
}

private struct BackgroundUploadProtocolBox<Value>: @unchecked Sendable {
    let value: Value
}

private final class BackgroundUploadProtocolState: @unchecked Sendable {
    struct RequestContext: @unchecked Sendable {
        let generation: UInt64
        let releaseResponse: DispatchSemaphore
        let completionErrorCode: URLError.Code?

        func waitForRelease() -> Bool {
            releaseResponse.wait(timeout: .now() + 5) == .success
        }
    }

    private let lock = NSLock()
    private var requestStarted: XCTestExpectation?
    private var requestReleased: XCTestExpectation?
    private var releaseResponse: DispatchSemaphore?
    private var stopLoadingValue = 0
    private var startLoadingValue = 0
    private var startedRequestPathValues: [String] = []
    private var releasedRequestCount = 0
    private var completionErrorCodeValue: URLError.Code?
    private var generation: UInt64 = 0

    var stopLoadingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stopLoadingValue
    }

    var startedRequestPaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return startedRequestPathValues
    }

    func configure(
        requestStarted: XCTestExpectation,
        requestReleased: XCTestExpectation,
        releaseResponse: DispatchSemaphore,
        completionErrorCode: URLError.Code?
    ) {
        lock.lock()
        generation &+= 1
        self.requestStarted = requestStarted
        self.requestReleased = requestReleased
        self.releaseResponse = releaseResponse
        stopLoadingValue = 0
        startLoadingValue = 0
        startedRequestPathValues = []
        releasedRequestCount = 0
        completionErrorCodeValue = completionErrorCode
        lock.unlock()
    }

    func markStarted(requestPath: String?) -> RequestContext {
        lock.lock()
        startLoadingValue += 1
        if let requestPath {
            startedRequestPathValues.append(requestPath)
        }
        let expectation = startLoadingValue == 1 ? requestStarted : nil
        let context = RequestContext(
            generation: generation,
            releaseResponse: releaseResponse
                ?? DispatchSemaphore(value: 0),
            completionErrorCode: completionErrorCodeValue
        )
        lock.unlock()
        expectation?.fulfill()
        return context
    }

    func markReleased(generation: UInt64) {
        lock.lock()
        guard generation == self.generation else {
            lock.unlock()
            return
        }
        releasedRequestCount += 1
        let expectation = releasedRequestCount == 1
            ? requestReleased
            : nil
        lock.unlock()
        expectation?.fulfill()
    }

    func recordStopLoading(generation: UInt64?) {
        lock.lock()
        guard generation == self.generation else {
            lock.unlock()
            return
        }
        stopLoadingValue += 1
        lock.unlock()
    }

    func reset() {
        lock.lock()
        generation &+= 1
        requestStarted = nil
        requestReleased = nil
        releaseResponse = nil
        stopLoadingValue = 0
        startLoadingValue = 0
        startedRequestPathValues = []
        releasedRequestCount = 0
        completionErrorCodeValue = nil
        lock.unlock()
    }
}
