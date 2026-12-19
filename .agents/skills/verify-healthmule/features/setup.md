# Setup

Open Home on an empty simulator. `testSetupRowsShowUntilConnectionsAreReady` waits for `health-connection-row`.
Check `google-connection-row`, enabled Health authorization and absent `sync-now-action`.
After the `--ui-ready` relaunch, require Sync Now and neither setup row.
Compare `setup` and `home-synced`. The latter also seeds a completed sync.
`testDriveRetryShowsProgressAndFailure` checks that Retry becomes available after folder setup fails.
These launches bypass real permission prompts and Google sign-in.
