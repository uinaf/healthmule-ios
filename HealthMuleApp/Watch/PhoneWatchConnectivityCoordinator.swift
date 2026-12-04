import Foundation
import HealthMuleCompanion
import OSLog
@preconcurrency import WatchConnectivity

private final class CompanionReply: @unchecked Sendable {
    private let handler: ([String: Any]) -> Void

    init(_ handler: @escaping ([String: Any]) -> Void) {
        self.handler = handler
    }

    func send(accepted: Bool) {
        handler(CompanionPayloadCodec.acknowledgement(accepted: accepted))
    }
}

private struct CompanionRevisionCounter {
    private static let publisherIDKey = "companion.publisherID"
    private static let sequenceKey = "companion.sequence"

    let defaults: UserDefaults

    func next() -> CompanionSyncSnapshot.Revision {
        let publisherID: UUID
        if
            let stored = defaults.string(forKey: Self.publisherIDKey),
            let storedID = UUID(uuidString: stored)
        {
            publisherID = storedID
        } else {
            publisherID = UUID()
            defaults.set(publisherID.uuidString, forKey: Self.publisherIDKey)
        }
        let sequence = defaults.integer(forKey: Self.sequenceKey) + 1
        defaults.set(sequence, forKey: Self.sequenceKey)
        return CompanionSyncSnapshot.Revision(
            publisherID: publisherID,
            sequence: sequence
        )
    }
}

@MainActor
final class PhoneWatchConnectivityCoordinator: NSObject {
    typealias SnapshotProvider =
        @MainActor @Sendable () -> CompanionSyncSnapshot?
    typealias SyncRequestHandler = @MainActor @Sendable () async -> Void

    private let session: WCSession?
    private let snapshotProvider: SnapshotProvider
    private let syncRequestHandler: SyncRequestHandler
    private let diagnostics: DiagnosticsRecorder?
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.uinaf.healthmule",
        category: "watch"
    )
    private var publicationState = CompanionSnapshotPublicationState()
    private let revisions = CompanionRevisionCounter(defaults: .standard)

    init(
        snapshotProvider: @escaping SnapshotProvider,
        syncRequestHandler: @escaping SyncRequestHandler,
        diagnostics: DiagnosticsRecorder? = nil,
        session: WCSession? = WCSession.isSupported() ? .default : nil
    ) {
        self.snapshotProvider = snapshotProvider
        self.syncRequestHandler = syncRequestHandler
        self.diagnostics = diagnostics
        self.session = session
        super.init()
    }

    func activate() {
        publicationState.invalidate()
        guard let session else { return }
        session.delegate = self
        session.activate()
    }

    func publishCurrentStatus() {
        guard
            let session,
            session.activationState == .activated,
            let snapshot = snapshotProvider(),
            publicationState.needsPublication(of: snapshot),
            let message = try? CompanionPayloadCodec.message(
                snapshot: snapshot.revised(revisions.next())
            )
        else {
            return
        }
        do {
            try session.updateApplicationContext(message)
            publicationState.didPublish(snapshot)
        } catch {
            if !Self.isExpectedContextError(error) {
                let code = DiagnosticErrorCode(capturing: error)
                if let diagnostics {
                    Task {
                        await diagnostics.record(.watchContextUpdateFailed(code))
                    }
                } else {
                    logger.warning(
                        "watch.context-update-failed error=\(String(reflecting: type(of: error)), privacy: .public)"
                    )
                }
            }
        }
        for transfer in session.outstandingUserInfoTransfers {
            transfer.cancel()
        }
        session.transferUserInfo(message)
    }

    private static func isExpectedContextError(_ error: any Error) -> Bool {
        guard let wcError = error as? WCError else { return false }
        switch wcError.code {
        case .deviceNotPaired, .watchAppNotInstalled, .sessionNotActivated:
            return true
        default:
            return false
        }
    }

    private func handleSyncRequest() async {
        await syncRequestHandler()
        publishCurrentStatus()
    }
}

extension PhoneWatchConnectivityCoordinator: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        guard activationState == .activated, error == nil else { return }
        Task { @MainActor [weak self] in
            self?.publishCurrentStatus()
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        Task { @MainActor [weak self] in
            self?.publicationState.invalidate()
            self?.session?.activate()
        }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor [weak self] in
            self?.publicationState.invalidate()
            self?.publishCurrentStatus()
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        guard
            (try? CompanionPayloadCodec.syncRequest(from: message)) != nil
        else {
            replyHandler(CompanionPayloadCodec.acknowledgement(accepted: false))
            return
        }

        let reply = CompanionReply(replyHandler)
        Task { @MainActor [weak self] in
            guard
                let self,
                snapshotProvider()?.canRequestSync == true
            else {
                reply.send(accepted: false)
                return
            }
            reply.send(accepted: true)
            await handleSyncRequest()
        }
    }
}
