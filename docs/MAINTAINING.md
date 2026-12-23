# Maintaining

How to build, test, check and release the SDK. For contributor expectations, see [CONTRIBUTING.md](../CONTRIBUTING.md).

## Layout

| Path | What |
|---|---|
| `Sources/LuxAnalytics/` | The SDK (one module, iOS 18+). `NetworkTransport.swift` is the only file that touches `URLSession`; `Wire.swift` builds every request body. |
| `Tests/LuxAnalyticsTests/` | Swift Testing suites. Suites that touch the SDK's singletons are nested under `GlobalStateTests`, which runs them one at a time, resets the SDK before and after each test, and gives each a fixed device context and an in-memory Keychain. |
| `ContractTests/` | A headless SwiftPM package that compiles `Wire.swift` and `AnalyticsEvent.swift` on the Mac and holds the bodies they build to `scripts/contract_facts.py`. Run it with `swift test` in that directory. |
| `Tests/HostApp/` | A small app for checks that need a real app: Keychain, relaunch, reinstall, lifecycle, background tasks |
| `scripts/build.sh` | `build` (library and tests) or `test`, with `xcodebuild` against the iOS Simulator |
| `scripts/contract_facts.py` | The SDK's request bodies: each field's key, type and whether it may be null or left out |
| `scripts/docs-check.py` | Compiles every Swift example in the docs |
| `scripts/host-check.sh` | Builds and runs `Tests/HostApp` on the Simulator |
| `docs/` | The documentation; `CHANGELOG.md` and `CONTRIBUTING.md` are at the root |

## Make targets

| Target | What it does |
|---|---|
| `make ios-check` | The gate: docs-check, then luxios's lint, format, architecture, build (with 0 concurrency warnings allowed) and unit-test stages. Run it before every commit. The unit stage runs the `LuxAnalyticsUnit` test plan, which leaves out the suites that need a live server; add any new one to the plan's `skippedTests`. The library declares no API contract of its own (`CONTRACT_FACTS=none`). |
| `make docs-check` | Compile every ` ```swift ` block in `README.md` and `docs/` against the SDK as an app would, and check every ` ```swift interface ` listing against the compiler's public interface. |
| `make test` | The test suite on the iOS Simulator (default `iPhone 17 Pro`; set `LUXANALYTICS_TEST_DEST` to change it). |
| `make integration` | The test suite, plus tests that send real requests to the dev server. |
| `make host-check` | Build `Tests/HostApp` from the SDK sources and run it on the Simulator through three launches (first launch, relaunch, and after uninstall and reinstall). Set `LUXANALYTICS_HOST_DEVICE` to choose the simulator. |
| `make ios-format` | Rewrite sources to the canonical format (swift-format). |

## Local settings

Settings that name private hosts live in an untracked `Makefile.local`. Copy `Makefile.local.example` and fill in:

| Setting | Used by | Value |
|---|---|---|
| `LUXANALYTICS_DEV_URL` | `make integration` | The dev server's base URL |
| `LUXANALYTICS_DEV_DSN` | `make integration` | The DSN of the dev `sdk-integration` app |

Without them `make integration` and the dev-server tests fail; nothing is silently skipped.

## The luxios gate

The SDK follows luxios, the fleet's iOS standard. The pin is `LUXIOS_VERSION` in the `Makefile`, and the luxios checkout is the one `git config luxios.path` names, or else `../luxios` (override with `LUXIOS=`). `make ios-check` stops if that checkout's `VERSION` doesn't match the pin.

`scripts/contract_facts.py` states the wire format the server accepts: `EventCreate` for one event and `BatchEventRequest` for several. `swift test` in `ContractTests/` holds the bodies `Wire.body(for:)` builds to it: every key, its type, and that each required field is sent. When the wire format changes on either side, update `scripts/contract_facts.py` in the same change and run `ContractTests`. Editing that file is the contract change.

## Tests

- `make test` runs everything that doesn't need a server. The dev-server suites report themselves skipped.
- `make integration` also sends real requests to the dev server: refused credentials, accepted and compressed batches, duplicate event ids, validation errors, and a full track-then-flush.
- The SwiftPM test bundle has no Keychain entitlement, so `GlobalStateTests` runs on an in-memory Keychain (`Tests/LuxAnalyticsTests/InMemoryKeychain.swift`): the queue really encrypts and saves in tests. The real Keychain queries are held by `KeychainBehaviourTests` through recording stand-ins for the Security functions. `make host-check` covers the real Keychain itself: its first launch deletes any stored key, as a fresh install has none, then checks queue encryption with a new key, the queue surviving a relaunch (and loading before the first enqueue), the device ID surviving a relaunch and a reinstall, and a flush when the app enters the background.
- The host app is built with `swiftc`, not an Xcode project. Simulator entitlements (an application identifier, for Keychain access) are linked into a `__TEXT,__entitlements` section, the way Xcode does it for simulator builds.
- `make host-check` reports one check as skipped: background task submission. The Simulator can't schedule background work (`BGTaskScheduler.Error.unavailable`; Apple's header names the Simulator as a cause), so verify `enableBackgroundProcessing()` on a device. A skip is reported with its reason and is never counted as a pass.

## Releasing

1. Update `VERSION`, `LuxAnalyticsVersion.current` and the `CHANGELOG.md` heading together.
2. `make ios-check`, `make integration` and `make host-check` must pass.
3. Tag the release commit `vX.Y.Z`. Tags are immutable: never move or reuse one.
4. Versions on this repository start at 1.1.0. The 1.0.x numbers belonged to the old history and are never reused: SwiftPM caches would point one version at two different commits.

Work is tracked in the **LuxAnalytics** project in LuxPM.
