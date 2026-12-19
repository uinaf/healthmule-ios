![healthmule-ios — private Apple Health exports to Google Drive.](https://uinaf.dev/og/banner/healthmule-ios.png)

# HealthMule

An iPhone and Apple Watch app that exports a small, read-only set of Apple
Health metrics as daily JSON files in your Google Drive.

- The iPhone reads HealthKit, holds the Google grant, and uploads to Drive.
- The Watch shows sanitized sync status and can request a sync.
- No developer backend, analytics, ads, or telemetry.

## Quick start

Requires full Xcode with the iOS and watchOS SDKs and Simulator runtimes for
the deployment targets in [`project.yml`](project.yml).

```sh
make project
make run
make verify
```

[Contributing](CONTRIBUTING.md) lists the other targets.
[Google OAuth setup](docs/GOOGLE_OAUTH.md) connects a real Drive account.

## Privacy

- HealthKit access is read-only and limited to the types in
  [`HealthMetric`](HealthMuleApp/HealthKit/HealthMetric.swift).
- Google access uses only the `drive.file` scope.
- Logs and diagnostics carry no health values, OAuth tokens, exported records,
  or raw HealthKit metadata.
- Local health staging uses file protection and is excluded from backups.

## Website

The [website](https://healthmule.uinaf.dev),
[privacy policy](https://healthmule.uinaf.dev/privacy/), and
[terms](https://healthmule.uinaf.dev/terms/) are static files in `website/`,
served by the Worker in [wrangler.jsonc](wrangler.jsonc). Cloudflare Workers
Builds deploys changes to `website/` or `wrangler.jsonc` on `main`.
Preview with the site's security headers:

```sh
npx --yes wrangler@4.176.0 dev --port 8765
```

## Documentation

- [Google OAuth setup](docs/GOOGLE_OAUTH.md)
- [Physical-device checklist](docs/DEVICE_TESTING.md)
- [Security reporting](https://github.com/uinaf/.github/blob/main/SECURITY.md)
- [MIT License](LICENSE)
