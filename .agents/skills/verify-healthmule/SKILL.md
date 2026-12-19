---
name: verify-healthmule
description: Verify HealthMule setup, settings, recovery and export retries after changes to AppModel, HealthKit, Drive, sync storage, UI fixtures or simulator tooling. Run the iPhone journey and the bounded manifest model.
---

Users must be able to recover from failed setup and retry the latest export.
A late result for older contents can silently clear or block a pending manifest.

## Simulator

Use a clean checkout with full Xcode 27.2, iOS 27.2 and jq. No ports, accounts or signing secrets are needed.
Use separate checkouts and simulator IDs for simultaneous runs. Never use a personal simulator.

From the repository root, check the revision, toolchain and seed before launching:

```sh
git rev-parse HEAD
git status --short
scripts/xcodebuild.sh -version
git grep -n -e 'ui-health-readable' -e 'ui-testing' -- HealthMuleApp/App/AppModel.swift HealthMuleUITests
```

Run in Bash. Preserve any earlier `.artifacts/FullVerify.xcresult` elsewhere first.

```bash
(
  set -e
  sim=$(scripts/xcrun.sh simctl create 'iPhone SE HealthMule' com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation com.apple.CoreSimulator.SimRuntime.iOS-27-2)
  trap 'scripts/xcrun.sh simctl delete "$sim"' EXIT
  export SIMULATOR_UDID="$sim" HEALTHMULE_TEST_WORKERS=1
  make verify-full harness
  scripts/xcrun.sh xcresulttool get test-results summary --path .artifacts/FullVerify.xcresult
)
```

Require zero unexpected failures. Keep the strict wrong-protection control in `ProtectedStorageTests`.
Review all 14 named states in the printed harness directory. Keep `summary.json`, `attachments/manifest.json`, PNGs and the result bundle locally.
Report missing states, skips and failures. Never publish raw bundles or user data.

`HealthMuleApp` starts `AppModel.live()`. `HealthMuleUITests.swift` launches with `--ui-testing` and resets fixture preferences on every launch.
Follow [setup](features/setup.md), [settings](features/settings.md) and [recovery](features/recovery.md).
Independent launches show fixture states. Use the store reopen tests for persistence.

**Red control:** In a disposable checkout remove `, "--ui-health-readable"` only from the launch in `testReadableHealthMetricsRenderOnMetricsScreen`.
Run the simulator block. Require a `bodyMass` label failure. Restore the launch and run again.

## Manifest retry

In `model/` run the negative control first, then the real configuration in an isolated Node environment:

```sh
npx --yes --ignore-scripts everystate@0.4.13 -config Broken.cfg Manifest.tla
npx --yes --ignore-scripts everystate@0.4.13 Manifest.tla
```

Require exit 12 for `OnlyCurrentResult` on the first command: Start → Refresh → CommitOrRecover → Complete.
Run the second separately and require exit 0.
Exit 13 means liveness failed. Treat other nonzero codes as a broken run.
Keep both outputs with the revision. Replay from the repo root:

```sh
scripts/swift.sh test --filter lateManifestResultCannotSettleRefreshedContents
```

| Model action | `Sources/HealthMuleCore/Sync/FileSyncStore.swift` and tests |
| --- | --- |
| Start | `dueArtifacts` returns a snapshot before `SyncEngine.uploadPending` awaits the destination. |
| Refresh | `refreshPendingManifest` writes changed bytes at the same revision. |
| CommitOrRecover | `commitStagedArtifactState` updates the index. `interruptedPendingManifestRefreshPreservesRetryState` reopens after the file write. |
| Interrupt | Lose the outstanding result. `cancellationAfterSuccessfulUpsertLeavesArtifactPending` checks cancellation before acknowledgement. |
| Complete | `currentUploadState` guards `markUploaded` and `markFailed`. The replay checks both late results, reopens, accepts the current upload and reopens again. |

The model starts with one pending revision. It allows two payloads, one outstanding request and at most one interruption.
Settlement means success or a permanent block. Fair progress assumes a retry runs and receives a terminal result.
The model excludes backoff, concurrent writers, account changes and remote ordering. It cannot establish reachability through the serialized coordinator.

## Evidence and upkeep

Synced at `830529ab317b6cf584b7ed9cc0265e08b67ca5e2` for the app, tests, scripts and sync code named above.
The iPhone SE run caught the missing Body mass label, then passed with all 14 captures after restoration.
Both stale-result cases failed before the store guard and passed with it. The corrected model reached 18 distinct states.

Record revision, commands, environment, expected and observed results, substitutions and private evidence paths.
Report CI, signed build availability and authenticated use separately.
For a signed revision follow [device testing](../../../docs/DEVICE_TESTING.md) with a dedicated authorized account and synthetic day.
Check one daily file, its manifest and stable file identity after relaunch and a second sync.
Stop if identity, allowed writes or completion are uncertain. Report HealthKit delivery, OAuth, Drive and Watch as unverified without device evidence.

On failure replay the base branch's check against the candidate. Report the first failing action and user impact.
Keep assertions intact. Run `sync-verify-skill` in Update mode when covered files or fixtures change.
