import CryptoKit
import Foundation
import HealthMuleCore
import XCTest
@testable import HealthMule

extension DriveAPIClientTests {
    @MainActor
    func testMetadataStoreUsesHashedV2AccountNamespacesAndIgnoresV1()
        async throws
    {
        let firstAccountID = "google-user-a"
        let secondAccountID = "google-user-b"

        let legacyData = try JSONSerialization.data(
            withJSONObject: [
                "folders": [
                    "rootID": "legacy-root",
                    "dailyID": "legacy-daily",
                ],
                "fileIDs": ["manifest": "legacy-manifest"],
            ]
        )
        let metadataStore = try makeMetadataStore(
            legacyData: legacyData
        )
        let initialFolders = await metadataStore.folders(for: firstAccountID)
        let initialFileID = await metadataStore.fileID(
            for: "manifest",
            accountID: firstAccountID
        )

        XCTAssertEqual(initialFolders, DriveFolderSet())
        XCTAssertNil(initialFileID)

        await metadataStore.setRootID("root-a", for: firstAccountID)
        await metadataStore.setDailyID("daily-a", for: firstAccountID)
        await metadataStore.setFileID(
            "manifest-a",
            for: "manifest",
            accountID: firstAccountID
        )
        await metadataStore.setRootID("root-b", for: secondAccountID)

        let firstFolders = await metadataStore.folders(for: firstAccountID)
        let secondFolders = await metadataStore.folders(for: secondAccountID)
        let secondFileID = await metadataStore.fileID(
            for: "manifest",
            accountID: secondAccountID
        )
        let persistedDefaults = try XCTUnwrap(
            UserDefaults(suiteName: suiteName)
        )
        let firstFileURL = Self.metadataFileURL(
            suiteName: suiteName,
            accountID: firstAccountID
        )
        let secondFileURL = Self.metadataFileURL(
            suiteName: suiteName,
            accountID: secondAccountID
        )

        XCTAssertEqual(
            firstFolders,
            DriveFolderSet(rootID: "root-a", dailyID: "daily-a")
        )
        XCTAssertEqual(
            secondFolders,
            DriveFolderSet(rootID: "root-b", dailyID: nil)
        )
        XCTAssertNil(secondFileID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstFileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondFileURL.path))
        XCTAssertNil(
            persistedDefaults.data(
                forKey: Self.metadataStateKey(for: firstAccountID)
            )
        )
        XCTAssertNil(
            persistedDefaults.data(
                forKey: Self.metadataStateKey(for: secondAccountID)
            )
        )
        XCTAssertNil(
            persistedDefaults.data(
                forKey: "drive.metadata.v2.\(firstAccountID)"
            )
        )
    }

    func testDestinationNamespaceIsDeterministicAndIncludesFolderIdentity() {
        let namespace = DriveMetadataStore.destinationNamespace(
            for: "google-user-123",
            rootID: "root-id",
            dailyID: "daily-id"
        )

        XCTAssertEqual(
            namespace,
            "e0aacc87b9e57562adefeb6c6658471f267c1e73ac80b33ae34d7e05434975e7"
        )
        XCTAssertNotEqual(
            namespace,
            DriveMetadataStore.destinationNamespace(
                for: "google-user-123",
                rootID: "replacement-root",
                dailyID: "daily-id"
            )
        )
    }

    func testPendingFolderTransitionClearsFileIDsAfterStoreReload()
        async throws
    {
        let accountID = "google-user-a"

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
        await metadataStore.setFileID(
            "old-day",
            for: "daily:2026-07-23",
            accountID: accountID
        )

        await metadataStore.setRootID("new-root", for: accountID)
        await metadataStore.setDailyID("new-daily", for: accountID)
        let reloadedStore = try makeMetadataStore()
        let preCommitManifestID = await reloadedStore.fileID(
            for: "manifest",
            accountID: accountID
        )
        XCTAssertEqual(preCommitManifestID, "old-manifest")

        await reloadedStore.commitFolders(
            rootID: "new-root",
            dailyID: "new-daily",
            for: accountID
        )
        let committedFolders = await reloadedStore.folders(for: accountID)
        let manifestID = await reloadedStore.fileID(
            for: "manifest",
            accountID: accountID
        )
        let dailyID = await reloadedStore.fileID(
            for: "daily:2026-07-23",
            accountID: accountID
        )

        XCTAssertEqual(
            committedFolders,
            DriveFolderSet(rootID: "new-root", dailyID: "new-daily")
        )
        XCTAssertNil(manifestID)
        XCTAssertNil(dailyID)
    }

    func testFileIDStatusPersistsMigratesLegacyV2AndClearsOnReset()
        async throws
    {
        let accountID = "google-user-file-id-status"
        let directory = Self.metadataDirectory(for: suiteName)
        addTeardownBlock {
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let legacyState = try JSONSerialization.data(
            withJSONObject: [
                "folders": [
                    "rootID": NSNull(),
                    "dailyID": NSNull(),
                ],
                "fileIDs": ["manifest": "legacy-manifest-id"],
            ]
        )
        defaults.set(
            legacyState,
            forKey: Self.metadataStateKey(for: accountID)
        )

        let migratedStore = try makeMetadataStore()
        let legacySnapshot = await migratedStore.fileIDSnapshot(
            for: "manifest",
            accountID: accountID
        )
        XCTAssertEqual(legacySnapshot.fileID, "legacy-manifest-id")
        XCTAssertEqual(legacySnapshot.status, .committed)

        await migratedStore.reserveFileID(
            "pending-day-id",
            for: "daily:2026-07-24",
            accountID: accountID
        )
        let reloadedStore = try makeMetadataStore()
        let pendingSnapshot = await reloadedStore.fileIDSnapshot(
            for: "daily:2026-07-24",
            accountID: accountID
        )
        XCTAssertEqual(pendingSnapshot.fileID, "pending-day-id")
        XCTAssertEqual(pendingSnapshot.status, .pendingCreate)

        await reloadedStore.commitFolders(
            rootID: "replacement-root",
            dailyID: "replacement-daily",
            for: accountID
        )
        let resetLegacySnapshot = await reloadedStore.fileIDSnapshot(
            for: "manifest",
            accountID: accountID
        )
        let resetPendingSnapshot = await reloadedStore.fileIDSnapshot(
            for: "daily:2026-07-24",
            accountID: accountID
        )
        XCTAssertNil(resetLegacySnapshot.fileID)
        XCTAssertNil(resetLegacySnapshot.status)
        XCTAssertNil(resetPendingSnapshot.fileID)
        XCTAssertNil(resetPendingSnapshot.status)
        XCTAssertNil(
            UserDefaults(suiteName: suiteName)?
                .data(forKey: Self.metadataStateKey(for: accountID))
        )
    }

    private nonisolated static func metadataFileURL(
        suiteName: String,
        accountID: String
    ) -> URL {
        metadataDirectory(for: suiteName).appendingPathComponent(
            "\(metadataStateKey(for: accountID)).json"
        )
    }

    private nonisolated static func metadataStateKey(
        for accountID: String
    ) -> String {
        let digest = SHA256.hash(data: Data(accountID.utf8))
        let namespace = digest.map { String(format: "%02x", $0) }.joined()
        return "drive.metadata.v2.\(namespace)"
    }
}
