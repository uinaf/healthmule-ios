import Foundation
import HealthMuleCore
import OSLog
@preconcurrency import WatchConnectivity

struct DiagnosticErrorCode: Equatable, Sendable {
    fileprivate let fields: [String: String]

    init(capturing error: any Error) {
        let code: String
        switch error {
        case let error as DriveAPIError:
            switch error {
            case .remote(let status, let reason, _):
                var fields = [
                    "errorCode": "drive_remote",
                    "httpStatus": String(status),
                ]
                if let reason, Self.driveReasons.contains(reason) {
                    fields["reason"] = reason
                }
                self.fields = fields
                return
            case .transport(let urlCode):
                fields = [
                    "errorCode": "drive_transport",
                    "urlErrorCode": String(urlCode.rawValue),
                ]
                return
            case .invalidResponse: code = "drive_invalid_response"
            case .reauthorizationRequired: code = "drive_reauthorization_required"
            case .authenticationUnavailable: code = "drive_authentication_unavailable"
            case .accountNotReady: code = "drive_account_not_ready"
            case .destinationChanged: code = "drive_destination_changed"
            }
        case let error as GoogleAuthError:
            switch error {
            case .configurationMissing: code = "google_configuration_missing"
            case .presenterUnavailable: code = "google_presenter_unavailable"
            case .signedOut: code = "google_signed_out"
            case .scopeNotGranted: code = "google_scope_not_granted"
            case .identityUnavailable: code = "google_identity_unavailable"
            case .accountChanged: code = "google_account_changed"
            case .reauthorizationRequired: code = "google_reauthorization_required"
            case .refreshTemporarilyUnavailable: code = "google_refresh_temporarily_unavailable"
            }
        case let error as WCError:
            fields = [
                "errorCode": "watch_connectivity",
                "wcErrorCode": String(error.code.rawValue),
            ]
            return
        default:
            code = String(reflecting: type(of: error))
        }
        fields = ["errorCode": code]
    }

    private static let driveReasons: Set<String> = [
        "accessNotConfigured",
        "appNotAuthorizedToFile",
        "authError",
        "backendError",
        "dailyLimitExceeded",
        "forbidden",
        "insufficientFilePermissions",
        "insufficientPermissions",
        "notFound",
        "rateLimitExceeded",
        "storageQuotaExceeded",
        "userRateLimitExceeded",
    ]
}

enum DiagnosticSyncFailureCode: String, Sendable {
    case accountNotReady = "drive_account_not_ready"
    case destinationChanged = "drive_destination_changed"
    case invalidResponse = "drive_invalid_response"
    case missingDailyDate = "missing_daily_date"
    case reauthorizationRequired = "drive_reauthorization_required"
    case remote = "drive_remote"
    case tokenRefresh = "google_token_refresh"
    case transport = "drive_transport"
    case unknown

    init(_ failure: SyncFailureSummary) {
        switch failure.code {
        case "drive_account_not_ready":
            self = .accountNotReady
        case "drive_destination_changed":
            self = .destinationChanged
        case "drive_invalid_response":
            self = .invalidResponse
        case "missing_daily_date":
            self = .missingDailyDate
        case "drive_reauthorization_required":
            self = .reauthorizationRequired
        case "google_token_refresh":
            self = .tokenRefresh
        case let code where code.hasPrefix("transport_"):
            self = .transport
        case let code where code.hasPrefix("drive_"):
            self = .remote
        default:
            self = .unknown
        }
    }
}

struct DiagnosticCoreReport: Sendable {
    fileprivate let failedCount: Int
    fileprivate let failureCodes: [DiagnosticSyncFailureCode]
    fileprivate let pendingCount: Int
    fileprivate let stagedCount: Int
    fileprivate let unchangedCount: Int
    fileprivate let uploadedCount: Int

    init(_ report: SyncReport) {
        failedCount = report.failures.count
        failureCodes = report.failures
            .map(DiagnosticSyncFailureCode.init)
            .sorted { $0.rawValue < $1.rawValue }
        pendingCount = report.pendingUploadCount
        stagedCount = report.stagedDailyCount
        unchangedCount = report.unchangedDailyCount
        uploadedCount = report.uploadedDailyCount
    }
}

enum DiagnosticInputEvent: Sendable {
    case bootstrapStarted
    case bootstrapFinished
    case healthRequestCompleted
    case healthRequestFailed(DiagnosticErrorCode)
    case googleConnected
    case googleConnectFailed(DiagnosticErrorCode)
    case googleDisconnected
    case googleRestoreFailed(DiagnosticErrorCode)
    case driveFolderVerificationFailed(DiagnosticErrorCode)
    case driveExportsTrashFailed(DiagnosticErrorCode)
    case syncStarted(SyncTrigger)
    case syncFinished(
        durationMilliseconds: Int,
        failureCount: Int,
        pendingCount: Int,
        stagedCount: Int,
        uploadedCount: Int
    )
    case syncFailed(DiagnosticErrorCode)
    case syncCoreReport(DiagnosticCoreReport)
    case credentialRestoreResumeFailed(DiagnosticErrorCode)
    case observerStagingFailed(DiagnosticErrorCode)
    case observerUploadFailed(DiagnosticErrorCode)
    case localReset
    case localStorageRestored
    case localStorageRestoreFailed(DiagnosticErrorCode)
    case syncActivityStoreFailed(SyncActivityStoreError)
    case backgroundRefreshSchedule(BackgroundRefreshScheduleResult)
    case backgroundUploadEventsFailed(DiagnosticErrorCode)
    case watchContextUpdateFailed(DiagnosticErrorCode)

    fileprivate var persisted: PersistedDiagnosticInput {
        switch self {
        case .bootstrapStarted:
            .init(category: "lifecycle", event: "bootstrap-started")
        case .bootstrapFinished:
            .init(category: "lifecycle", event: "bootstrap-finished")
        case .healthRequestCompleted:
            .init(category: "authorization", event: "health-request-completed")
        case .healthRequestFailed(let code):
            .error(
                category: "authorization",
                event: "health-request-failed",
                code: code
            )
        case .googleConnected:
            .init(category: "authorization", event: "google-connected")
        case .googleConnectFailed(let code):
            .error(
                category: "authorization",
                event: "google-connect-failed",
                code: code
            )
        case .googleDisconnected:
            .init(category: "authorization", event: "google-disconnected")
        case .googleRestoreFailed(let code):
            .error(
                category: "authorization",
                event: "google-restore-failed",
                code: code
            )
        case .driveFolderVerificationFailed(let code):
            .error(
                category: "authorization",
                event: "drive-folder-verification-failed",
                code: code
            )
        case .driveExportsTrashFailed(let code):
            .error(category: "authorization", event: "drive-exports-trash-failed", code: code)
        case .syncStarted(let trigger):
            .init(
                category: "sync",
                event: "started",
                fields: ["trigger": trigger.rawValue]
            )
        case let .syncFinished(
            durationMilliseconds,
            failureCount,
            pendingCount,
            stagedCount,
            uploadedCount
        ):
            .init(
                category: "sync",
                event: "finished",
                fields: [
                    "durationMilliseconds": String(durationMilliseconds),
                    "failureCount": String(failureCount),
                    "pendingCount": String(pendingCount),
                    "stagedCount": String(stagedCount),
                    "uploadedCount": String(uploadedCount),
                ]
            )
        case .syncFailed(let code):
            .error(category: "sync", event: "failed", code: code)
        case .syncCoreReport(let report):
            .init(
                category: "sync",
                event: "core-report",
                fields: [
                    "failedCount": String(report.failedCount),
                    "failureCodes": report.failureCodes
                        .map(\.rawValue)
                        .joined(separator: ","),
                    "pendingCount": String(report.pendingCount),
                    "stagedCount": String(report.stagedCount),
                    "unchangedCount": String(report.unchangedCount),
                    "uploadedCount": String(report.uploadedCount),
                ]
            )
        case .credentialRestoreResumeFailed(let code):
            .error(
                category: "sync",
                event: "credential-restore-resume-failed",
                code: code
            )
        case .observerStagingFailed(let code):
            .error(
                category: "sync",
                event: "observer-staging-failed",
                code: code
            )
        case .observerUploadFailed(let code):
            .error(
                category: "sync",
                event: "observer-upload-failed",
                code: code
            )
        case .localReset:
            .init(category: "state", event: "local-reset")
        case .localStorageRestored:
            .init(category: "state", event: "local-storage-restored")
        case .localStorageRestoreFailed(let code):
            .error(
                category: "state",
                event: "local-storage-restore-failed",
                code: code
            )
        case .syncActivityStoreFailed(let error):
            .init(
                category: "state",
                event: "sync-activity-store-failed",
                fields: ["errorCode": Self.activityStoreCode(error)]
            )
        case .backgroundRefreshSchedule(let result):
            .init(
                category: "background",
                event: "refresh-schedule",
                fields: Self.scheduleFields(result)
            )
        case .backgroundUploadEventsFailed(let code):
            .error(
                category: "background",
                event: "upload-events-failed",
                code: code
            )
        case .watchContextUpdateFailed(let code):
            .error(
                category: "watch",
                event: "context-update-failed",
                code: code
            )
        }
    }

    private static func activityStoreCode(
        _ error: SyncActivityStoreError
    ) -> String {
        switch error {
        case .unreadableState:
            "unreadable_state"
        case .invalidState:
            "invalid_state"
        case .unsupportedSchema:
            "unsupported_schema"
        case .receiptNotFound:
            "receipt_not_found"
        case .writeFailed:
            "write_failed"
        }
    }

    private static func scheduleFields(
        _ result: BackgroundRefreshScheduleResult
    ) -> [String: String] {
        switch result {
        case .submitted:
            ["result": "submitted"]
        case .existingRequestKept:
            ["result": "existing_request_kept"]
        case .failed(let reason):
            [
                "result": "failed",
                "reason": reason.rawValue,
            ]
        }
    }
}

private struct PersistedDiagnosticInput {
    let category: String
    let event: String
    let fields: [String: String]

    init(
        category: String,
        event: String,
        fields: [String: String] = [:]
    ) {
        self.category = category
        self.event = event
        self.fields = fields
    }

    static func error(
        category: String,
        event: String,
        code: DiagnosticErrorCode
    ) -> Self {
        .init(
            category: category,
            event: event,
            fields: code.fields
        )
    }
}

struct RecordedDiagnosticEvent: Codable, Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let category: String
    let event: String
    let fields: [String: String]
}

struct DiagnosticsExport: Codable, Sendable {
    let schemaVersion: Int
    let generatedAt: Date
    let appVersion: String
    let systemVersion: String
    let events: [RecordedDiagnosticEvent]
}

actor DiagnosticsRecorder {
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.uinaf.healthmule",
        category: "sync"
    )
    private let now: @Sendable () -> Date
    private let appVersion: String
    private let systemVersion: String
    private let exportDirectory: URL
    private var events: [RecordedDiagnosticEvent] = []
    private static let maximumEventCount = 200

    init(
        now: @escaping @Sendable () -> Date = { .now },
        appVersion: String = Bundle.main.infoDictionary?[
            "CFBundleShortVersionString"
        ] as? String ?? "unknown",
        systemVersion: String =
            ProcessInfo.processInfo.operatingSystemVersionString,
        exportDirectory: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "HealthMuleDiagnostics",
                isDirectory: true
            )
    ) {
        self.now = now
        self.appVersion = appVersion
        self.systemVersion = systemVersion
        self.exportDirectory = exportDirectory
    }

    func record(_ input: DiagnosticInputEvent) {
        let persisted = input.persisted
        events.append(
            RecordedDiagnosticEvent(
                id: UUID(),
                timestamp: now(),
                category: persisted.category,
                event: persisted.event,
                fields: persisted.fields
            )
        )
        if events.count > Self.maximumEventCount {
            events.removeFirst(events.count - Self.maximumEventCount)
        }

        logger.info(
            "\(persisted.category, privacy: .public).\(persisted.event, privacy: .public) metadata=\(persisted.fields.description, privacy: .private(mask: .hash))"
        )
    }

    func export() throws -> URL {
        let export = DiagnosticsExport(
            schemaVersion: 1,
            generatedAt: now(),
            appVersion: appVersion,
            systemVersion: systemVersion,
            events: events
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        try FileManager.default.createDirectory(
            at: exportDirectory,
            withIntermediateDirectories: true
        )
        let url = exportDirectory.appendingPathComponent(
            "healthmule-diagnostics.json"
        )
        try encoder.encode(export).write(to: url, options: [.atomic])
        return url
    }
}
