# Recovery

From Home check sync progress, manual failure and blocked upload in captures 03–05.
Require disabled sync during progress, Try Again for manual failure and no retry offer for a permanent block.
`testFailedHealthCheckKeepsGoogleRecoveryReachable` checks Google recovery alongside the Health error.

Trace `AppModel` through `LiveSyncCoordinator` to `SyncEngine` and `FileSyncStore`.
`testEveryRequestedDateIsDurableBeforeFirstAnchorCommit` checks staging before advancing Health anchors.
`responseLossRetriesSameDailyArtifactThenPublishesManifest` checks daily retry before publication.
`testAmbiguousCreateReservationSurvivesRelaunchAndCommitsAfterRetry` checks `DriveAPIClient` against scripted responses.
Require `DriveMetadataStore` to retain the reserved ID across reload and commit it on retry.
These tests use separate fixtures. They cannot count files in real Drive.
