# HealthMule agent guide

HealthMule exports a read-only allowlist of Apple Health metrics as daily JSON
files in the user's own Google Drive. There is no developer backend.

## Start here

- `make project` generates the Xcode project with the pinned XcodeGen.
  Another XcodeGen version rewrites the whole project file.
- `make run` builds and launches in Simulator.
- `make verify` is the required gate before any push.

Open [Google OAuth setup](docs/GOOGLE_OAUTH.md) to connect a real Drive
account, and the [physical-device checklist](docs/DEVICE_TESTING.md) for what
only a signed device can prove.

## Toolchain

- `make verify` needs `jq` and Swift with the bundled SwiftParser and SwiftSyntax modules. It runs on Linux. iPhone and Watch builds
  need full Xcode with the iOS and watchOS SDKs.
- Call `swift`, `xcodebuild`, and `xcrun` through the `scripts/` wrappers.
  They find `/Applications/Xcode*.app` when `xcode-select` points at
  CommandLineTools.
- `make test`, `make smoke`, `make harness`, and `make run` need `xcode-select`
  on a full Xcode.

## Validation

`make verify` parses app and iOS test sources without type-checking them.
App, Watch, and UI changes also need `make build` or `make smoke`.
`make verify-full` adds the Xcode unit and UI test suites. `make harness`
captures the visual-review screenshots under `.artifacts/agent-harness`.

## Delivery

- Open a pull request; merge after the required `verify` check passes.
- Upload to TestFlight with `gh workflow run testflight.yml --ref main`.
  External testing and App Store submission are manual.

## Repo rules

- Logs carry no health values, OAuth tokens, record bodies, or raw metadata.
- Older builds cannot read the v2 sync index. To roll back past it, restore
  the frozen `sync-state.v1.json`, or delete the index and let the app recover
  from the `daily/<date>.json` files.
- OAuth config lives in ignored `Config/Secrets.xcconfig`, signing in ignored
  `Config/Signing.xcconfig`, runtime tokens in Keychain.
