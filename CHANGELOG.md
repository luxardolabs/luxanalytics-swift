# Changelog

All notable changes to LuxAnalytics will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## 1.1.2 — 2026-12-23: `is_testflight` is true on TestFlight builds

The `is_testflight` value on every event now means what it says. No public API changes, and nothing to change in an adopting app: update the package to 1.1.2.

### Fixed
- **`is_testflight` was `false` on TestFlight builds**, and `true` on development and ad hoc builds. It is now `true` for TestFlight installs (and App Review, which runs in the same App Store sandbox), and `false` for App Store, development, ad hoc, enterprise and Simulator builds
  - **Events already stored keep their old value.** A `true` from 1.1.1 or earlier means a development or ad hoc build; a `false` can be TestFlight or the App Store. Filter by `app_version` before comparing across the upgrade
  - The new detection hasn't yet been confirmed on a TestFlight install: the Simulator can't produce that result

### Changed
- **The SDK asks StoreKit which App Store environment the app runs in** (`AppTransaction.shared`), which may contact Apple. `track` can wait up to a second for the answer at the start of a launch; the event's timestamp is taken before the wait. Until StoreKit answers, and when it can't (offline before it has cached an answer, or signed out of the App Store), the value is `false`

### Tests
- The TestFlight check: each App Store environment with and without a provisioning profile, a slow answer, and no answer
- `make ios-check` runs the unit tests (luxios 0.17.0), and its contract stage, red in 1.1.1, is settled: luxios accepts that a client library has no API contract of its own

### Release actions
- LUXANALYTI-77: tell consumers what `is_testflight` now means, that stored events keep their old value, and that the SDK asks StoreKit (written above, under Fixed and Changed). After the release, ship it in a TestFlight build of LuxBox and confirm its events arrive with `is_testflight` = `true`

## 1.1.1 — 2026-12-03: queued events survive quitting mid-send, first-unlock launches and Keychain failures

Queued events survive an app quitting mid-send, a launch before the device's first unlock, and a failing Keychain; and the queue is no longer rewritten whole on every event. No public API changes, and nothing to change in an adopting app: update the package to 1.1.1.

### Fixed
- **Events lost when the app quits mid-send.** A batch left the saved queue as its send began, so an app terminated, or whose background time ran out, before the server answered lost that batch. A batch now stays in the saved queue until the server answers; if the app is ended first, the next launch sends it again, and the server drops any event it already has by its `id`
- **A launch before the device's first unlock** (a background launch after a reboot) could write over the saved queue: the queue couldn't be read, and its first save after the unlock replaced it. Until the saved queue can be read, events tracked now wait in memory under the hard limit and nothing is sent; once the device unlocks, the saved events go first and the waiting ones follow. `clearQueue()` before the unlock deletes the saved queue
- **A Keychain that fails for good** (a missing entitlement, for example) no longer stops sending: events are sent from memory and nothing is saved for that run. The saved queue is left as it was, and `clearQueue()` still deletes it
- **`clearQueue()` during a send** (the opt-out flow): if the server then answered 429, 408, 5xx or with a network error, the cleared events came back into the queue and were saved. They now stay gone, and aren't reported again as failed or abandoned
- **The hard limit counts a batch on its way.** Batches in flight were saved on top of a full queue, so the saved queue could grow past `maxQueueSizeHard`. The overflow strategy now applies to them too, and with a hard limit at or below `batchSize`, an event tracked during a send follows the configured strategy instead of being dropped as `.dropNewest`
- **A lowered `maxQueueSizeHard` applies to a queue saved under a higher limit**, by the overflow strategy, when the SDK is configured
- **Expired saved events are dropped with the app's configured `eventTTL`**, not the 7-day default, whenever the queue first opens
- An event that leaves the queue is reported once: one dropped by the overflow strategy, or by `clearQueue()`, while its batch is on its way isn't reported again as failed or abandoned (if that send succeeds, it is still reported in `eventsSent`)

### Changed
- **The queue is saved in batches while the app is active.** Tracking, sending and every server answer re-encrypted and rewrote the whole saved queue, a cost that grew with the queue (up to 10,000 events at the default hard limit). While the app is active, changes are now saved together, about once a second, and right away when it resigns active, enters the background, gets a memory warning or terminates. While it isn't active (in the background, or launched into it), every change is saved at once. If the app crashes in the foreground, events tracked in its last second may be lost
- **`QueueStats` counts a batch on its way.** `totalEvents`, the ages and `totalSizeBytes` cover pending events and any batch in flight, as the hard limit does, and the ages are those of the oldest and newest event
- **`eventQueued` is sent only for an event the queue kept.** An event the hard limit drops (`.dropNewest`) is reported in `eventsDropped` only

### Tests
- The suite no longer touches the device or the real Keychain: the device context is fixed and the Keychain is an in-memory stand-in, and suites that share the SDK's global state reset it, awaited, around every test
- New suites cover the saved queue across launches, a launch before first unlock, a failing Keychain, the batched save through the app's lifecycle, and a seeded random sequence of app actions in which every kept event is accounted for exactly once
- `ContractTests` holds the request body the SDK builds (`Wire.body(for:)`) to the server's event format

### Release actions
- LUXANALYTI-189: tell consumers how queued events now behave: a batch is resent after a crash, the before-first-unlock and Keychain-failure behaviour, `QueueStats` including the batch in flight, `eventQueued` only for kept events, a lowered hard limit applied (written above, under Fixed and Changed)
- LUXANALYTI-188: tell consumers when the queue is saved: batched while the app is active, at once otherwise, and the ~1 s foreground-crash window (written above, under Changed)

### Known reds
- The luxios gate's contract stage is red: luxios refuses `CONTRACT_FACTS=none` for a library that uses `URLSession`, though a client SDK has no API spec of its own. Escalated to the luxios maintainer (LUXANALYTI-181); everything else in `make ios-check` is green

## [1.1.0] - 2026-10-08

First release of the `luxanalytics-swift` repository, which starts a new single-commit history. The 1.0.x versions belonged to the old history and are not reused. The Swift package, product, and module are still named `LuxAnalytics`.

### Added
- `AnalyticsEventNotification.eventsAbandoned(_:lastError:)`: events dropped after running out of retries, with the last attempt's error. They used to be reported as `eventsDropped(count: 1, reason: .dropOldest)`, indistinguishable from queue overflow. Adding a case is source-breaking for an exhaustive `switch` over the notifications, so it lands before 1.1.0
- `LuxAnalytics.resetDeviceID()` replaces the device ID with a new random one. The ID lives in the Keychain and otherwise survives reinstalls; this lifecycle is now documented in [Privacy & Security](docs/PRIVACY.md#the-device-id)

### Documentation
- **The docs were rewritten from the code.** The old `docs/wiki/` (22 pages, ~17,000 lines, written in one day in July 2025) documented dozens of APIs the SDK never had, such as `getPerformanceMetrics()`, error cases like `queueFull`, and metrics like `cpuUsagePercentage`. Of its 269 Swift examples, 67 compiled. It is replaced by `docs/GUIDE.md`, `CONFIGURATION.md`, `PRIVACY.md`, `REFERENCE.md`, `TROUBLESHOOTING.md` and `MAINTAINING.md`, with `CHANGELOG.md` and `CONTRIBUTING.md` moved to the root
- `make docs-check`, part of `make ios-check`, compiles every Swift example in the docs against the SDK, checks every API listing against the compiler-emitted public interface, and checks every relative link and anchor

### Removed
- **Internals are no longer public.** `LuxAnalyticsQueue`, `QueuedEvent`, the `CircuitBreaker` actor, `AsyncTimer`, `SecureLogger`, `BackgroundTaskManager`, `AppAnalyticsContext`, `LuxAnalyticsDiagnostics`, `PIIFilter.filter(_:)`, the `LuxAnalytics.notifyEvent…` functions and the `UIDevice.modelCode()` extension were public, which let an app dequeue events without sending them, inject fake notifications into `eventStream`, or call a method the SDK had added to its own `UIDevice`. The public API is now what [the Reference](docs/REFERENCE.md) documents. `CircuitBreakerState` and `CircuitBreakerMetrics` stay public, since `getCircuitBreakerStatus()` returns them
- `LuxAnalyticsEvents.notifyEventDropped(_:reason:)` and `notifyEventExpired(_:)`. The first ignored its `reason`; both were internal helpers
- **Certificate pinning** (`CertificatePinningConfig` and the `certificatePinning:` configuration parameter). It hashed the whole certificate, so every certificate renewal broke the pin, and the only fix was an app update. Apps that want pinning should use App Transport Security's `NSPinnedDomains`: it pins public keys, supports backup and CA pins, and is verified to cover the SDK's requests. See [Pinning Your Own Server](docs/PRIVACY.md#pinning-your-own-server)
- **Migration of the pre-encryption queue.** SDK versions that kept the queue in plaintext under `com.luxardolabs.LuxAnalytics.eventQueue` no longer have it moved to the encrypted store; the SDK reads only the encrypted queue. Events left in such a queue are not sent, and the plaintext copy is deleted the first time the queue loads, so unencrypted events don't stay on the device
- `AnalyticsConfig`: unused public API left over from HMAC authentication. It read `LUX_API_URL`, `LUX_HMAC_SECRET` and `LUX_KEY_ID` from the app's Info.plist and crashed (`fatalError`) when one was missing. Nothing in the SDK or its known adopters used it, and an app bundle can't keep a shared secret. The SDK authenticates with the DSN's public id

### Changed
- License changed from GPL-3.0 to MIT
- Privacy manifest: Product Interaction and Other Usage Data are declared **not linked** (they were linked, while Device ID was not), and the App Functionality purpose is removed. Every collected type is now not linked, not tracking, purpose Analytics, as comparable anonymous analytics SDKs declare it. [Privacy](docs/PRIVACY.md#your-app-store-privacy-answers) maps this to App Store Connect answers
- `QueueStats.failedBatchCount` is replaced by `retryingEvents` (queued events waiting to be retried). `failedBatchCount` was always 0: nothing ever recorded a failed batch
- Repository renamed to `luxardolabs/luxanalytics-swift`; install with `.package(url: "https://github.com/luxardolabs/luxanalytics-swift", from: "1.1.0")`
- README links to the [server](https://github.com/luxardolabs/luxanalytics) and its event-format spec
- `LuxAnalyticsVersion`, `AsyncTimer` and `LuxAnalyticsDebug` are caseless enums instead of structs. They only ever had static members, so this only affects code that instantiated them, which did nothing
- `LuxAnalyticsDebug` reports go to the unified log (`os.Logger`, subsystem `com.luxardolabs.LuxAnalytics`, category `Debug`, notice level) instead of `print()`. They still show in Xcode's console
- `trackWithRedaction(_:metadata:redactFields:)` no longer defaults `metadata`; a `trackWithRedaction(_:redactFields:)` overload covers the no-metadata call, so existing call sites compile unchanged
- All `URLSession` use lives in `NetworkTransport.swift`. The request body is encoded directly with `JSONEncoder` (sorted keys) instead of a dictionary round trip; the wire format is unchanged

- Privacy manifest declares only the required-reason API the SDK uses (UserDefaults, CA92.1). The FileTimestamp and SystemBootTime declarations were removed; neither API is called, directly or in the compiled binary
- `AnalyticsActor` no longer needs `@preconcurrency import Foundation`: observer tokens cross into the actor in a documented `@unchecked Sendable` wrapper

### Fixed
- **Rate-limited events were eventually abandoned.** A 429 counted as a failed attempt, so six in a row abandoned the events, though the server's contract is "retry after the reset". A 429 now puts the batch back in order without spending the retry limit
- Event names made only of the control characters U+001C–U+001F passed `track`'s check, but the server's trim removes them too, so one such event made the server reject (422) its whole batch. `track` now treats them as blank
- After a 413, the smaller batch size never recovered for the rest of the session. It now doubles back after each accepted batch, and resets once the oversized event is dropped
- Events put back on the queue after a 413 or 429 now respect `maxQueueSizeHard`
- With `debugLogging` on, `setUser` and `setSession` logged the raw id; the log now only says whether one is set
- **A batch over the server's body limit is split, not dropped.** The server answers 413 for a body over 10 MB (checked after decompression too), and its event format says to split the batch; the SDK dropped it like any other 4xx. Now the events go back to the head of the queue unchanged and later flushes send half as many; only a single event over the limit is dropped
- **One invalid event no longer loses its whole batch.** The server rejects a batch with 422 if any event in it is invalid, and the SDK drops a batch on 4xx, so an event with a blank name took up to 49 valid events with it. `track` now checks the server's rules and throws the new `LuxAnalyticsError.invalidEvent` instead of queueing such an event: a blank name, a name, user id or session id over 255 code points, or a NUL character in them or in the metadata
- A flush never sends more than the server's 1,000-event batch limit, even when `batchSize` is larger
- **`maxQueueSizeHard`, `overflowStrategy` and `eventTTL` now take effect.** All three were accepted by `LuxAnalyticsConfiguration` and ignored: the queue had no size limit (an offline device kept growing it, rewriting the whole encrypted queue on every event), and expiry used the default 7 days, only at launch. The hard limit and strategy are applied on every enqueue; the TTL is applied at initialization and before every flush
- **Events from the previous session could be lost at launch.** The persisted queue was loaded by a `Task` started in the queue's `init`. Whether an `enqueue` could run first depended on task scheduling: in testing the load usually won, but when it ran late, the enqueue saved a queue holding only the new event and every saved event was lost (reproduced in the host-app check by delaying the old load 100 ms). The queue now loads on first use, before any read or write
- **`LuxAnalytics.enableBackgroundProcessing()` now schedules a background flush.** It registered the `BGProcessingTask` handler, but nothing ever submitted the first request (the handler only rescheduled itself), so the handler never ran. A task that expired could also be completed twice; it is now completed exactly once
- `eventsDropped` notifications report the strategy that dropped the events; one path always reported `.dropOldest`
- **Diagnostics now report real numbers.** `totalBatchesSent`, `totalBatchesFailed`, `averagePayloadSize`, `compressionRatio`, `averageFlushDuration` and `averageCompressionTime` were never recorded, so `getMetrics()`/`exportDiagnostics()` always showed 0 (or a 1.0 ratio). The send path records them now; `averagePayloadSize` is the uncompressed JSON size, and `compressionRatio` covers compressed batches only
- **A 429 (rate limited) no longer drops events.** It was handled like any other 4xx, so the batch was discarded. It is now requeued without counting against the circuit breaker. A 408 is retried too. Other 4xx responses (400, 401, 404, 422) are still dropped, matching the server's ingest errors (server changelog 2026.10.0, LUXANALYTI-61)
- **Retry backoff now works.** A failed event waits 2^n seconds (±25% jitter, max 5 minutes) before it is resent, and the queue sends ready events around it. Before, `nextRetryDelay()` was never applied and a failed batch went out again on the very next flush. `QueuedEvent` gains `notBefore`; queues persisted by older versions decode with it nil
- - `Retry-After` is honoured, as delay-seconds or an HTTP-date and capped at one hour: flushes to that endpoint wait until it has passed
- A non-HTTP response is now treated as a transport failure, so the batch is requeued. Before, its events were dropped silently
- **Compressed bodies are now zlib format (RFC 1950)**, which is what `Content-Encoding: deflate` means (RFC 9110 §8.4.1.2). The SDK used the Compression framework's `COMPRESSION_ZLIB`, which writes raw DEFLATE (RFC 1951) with no zlib wrapper, so the body didn't match its header and the server only accepted it through a raw-DEFLATE fallback. It now uses the system zlib (`compress2`)
- `PIIFilter` now redacts phone numbers written `(555) 123-4567`. The pattern began with `\b` before `(`, which can never match after a space, so that format passed through `sanitize`, `trackSanitized` and `containsPII` untouched
- Payloads that don't shrink when compressed (already-compressed or random data) no longer fail to compress; the output buffer is sized with `compressBound`
- Compressing empty data returns nil instead of force-unwrapping a nil buffer

### Tests
- Suites that share global singletons are nested under one serialized parent. Before, they raced each other in parallel and failed intermittently
- The event `id` is pinned as the server's idempotency key: tests check it is sent, unchanged across retries and through queue persistence
- `PIIFilter` had no tests (0% coverage). Its public API is now covered for each PII kind, for ordinary text it must leave alone, and for metadata keys and values
- New wire-payload tests: a single event is sent bare, a batch is wrapped in `events`, keys are sorted, and compression produces zlib format (RFC 1950)

## [1.0.2] - 2026-06-30

### Fixed
- Circuit breaker no longer latches open permanently: `GlobalCircuitBreaker.isOpen` now consults `shouldAllowRequest()`, restoring the `resetTimeout`-based open→half-open recovery
- Debug logging now works: `SecureLogger` reads its flag from an `Atomic<Bool>` instead of a hardcoded `false` stub, so `debugLogging: true` produces output again
- Device-ID Keychain write is now idempotent (delete-before-add) and checks `SecItemAdd` status, so a rotated ID actually persists instead of silently failing with `errSecDuplicateItem`
- Server response bodies are redacted via `SecureLogger` before entering `LuxAnalyticsError`, preventing potential PII leakage to SDK consumers through `eventsFailed`
- `eventStream` no longer drops events emitted immediately after subscription: `EventManager` is now `Mutex`-backed with synchronous observer registration
- `AsyncTimer` cancels its inner task on stream termination (no orphaned task per session)
- `BackgroundTaskManager` guards against double `endBackgroundTask` on late expiration
- Removed a reference to the undefined `LuxAnalytics.flushAsync()` (latent build break on non-iOS platforms)

### Changed
- `QueueEncryption` caches the symmetric key in a `Mutex`, hitting the Keychain once per process instead of on every enqueue/flush
- `LuxAnalyticsError` now explicitly conforms to `Sendable`

### Tests
- Replaced the stale XCTest suite (which no longer compiled against the current API) with a Swift Testing suite of 32 tests covering configuration, circuit-breaker recovery, redaction, event-stream delivery, queue, and encryption; verified on iOS 26 / Swift 6

## [1.0.1] - 2026-03-28

### Added
- Explicit `platform` field (`"ios"`) in event metadata context, aligning with server v1.0.3 promoted-column schema

### Changed
- Replaced deprecated `UIScreen.main` with `UIWindowScene.screen` for screen resolution detection
- Replaced `UIDevice.current.systemVersion` with `ProcessInfo.operatingSystemVersion` for OS version reporting
- Device ID is now persisted in Keychain (survives app reinstalls); falls back to `identifierForVendor` as seed on first generation
- Notification observers in `AnalyticsActor` are now proper actor-isolated state instead of `nonisolated(unsafe)`
- Simplified notification observer cleanup — `NotificationCenter.removeObserver` is thread-safe, removed unnecessary MainActor hop
- URLSession cache in `CertificatePinning` now uses Swift 6 `Mutex` (Synchronization framework) instead of `NSLock` + `nonisolated(unsafe)`

### Fixed
- 5xx server errors and network failures now emit `eventsFailed` notifications via `eventStream` — previously these were silently requeued with no app-visible signal
- Potential race condition with `nonisolated(unsafe)` storage of `[NSObjectProtocol]` in `AnalyticsActor`
- Potential race condition with `nonisolated(unsafe)` URLSession cache dictionary in `CertificatePinning`

## [1.0.0] - 2025-07-13

### 🎉 Initial Release

LuxAnalytics v1.0.0 is the first public release of our privacy-first analytics SDK for iOS 18+, built exclusively with Swift 6 and modern concurrency patterns. This release achieves **zero compilation warnings** with full iOS 18 and Swift 6 strict concurrency compliance.

### Added

#### Core Features
- **100% Async/Await API** - All public APIs use modern Swift concurrency
- **Actor-based Architecture** - Thread-safe by design with full actor isolation
- **DSN-based Configuration** - Simple setup with `https://publicId@domain.com/api/v1/events/projectId`
- **Automatic Event Batching** - Smart batching with configurable batch sizes (default: 50 events)
- **Persistent Queue** - Events survive app restarts with AES-256-GCM encryption
- **Offline Support** - Network monitoring with automatic retry when connectivity returns
- **Circuit Breaker** - Protects against failing endpoints with automatic recovery
- **Exponential Backoff** - Smart retry logic with jitter for failed requests
- **Background Processing** - Automatic flush on app background/terminate

#### Privacy & Security
- **Automatic PII Filtering** - Redacts emails, phone numbers, SSNs, credit cards, etc.
- **Queue Encryption** - All persisted events are encrypted with AES-256-GCM
- **Certificate Pinning** - Optional SSL certificate validation
- **Secure Logging** - All debug logs automatically sanitize sensitive data
- **Basic Authentication** - Simple and secure DSN-based auth

#### Developer Experience
- **Real-time Event Monitoring** - AsyncStream for observing event flow
- **Comprehensive Diagnostics** - Built-in metrics and health monitoring
- **Debug Utilities** - Tools for troubleshooting integration issues
- **Swift 6 Compliance** - Full strict concurrency checking with zero warnings
- **iOS 18 Best Practices** - All deprecated APIs replaced with modern alternatives
- **Perfect Build Quality** - Zero compilation warnings on iOS 18.5 + Swift 6
- **Zero Dependencies** - No external dependencies required

#### Configuration Options
- `autoFlushInterval` - Automatic flush interval (default: 30 seconds)
- `maxQueueSize` - Queue size triggering flush (default: 500 events)
- `batchSize` - Events per request (default: 50)
- `requestTimeout` - Network timeout (default: 60 seconds)
- `compressionEnabled` - Zlib compression support (default: true)
- `eventTTL` - Event expiration (default: 7 days)
- `overflowStrategy` - Queue overflow handling (dropOldest, dropNewest, dropAll)

### API Changes from Development Versions

#### Breaking Changes (if upgrading from pre-release versions)
- `LuxAnalytics.shared` is now async - use `await LuxAnalytics.shared`
- `initialize()` is now async - use `await LuxAnalytics.initialize()`
- `setUser()` and `setSession()` are now async - use `await`
- Removed all synchronous API alternatives
- Removed HMAC authentication in favor of DSN-based auth
- `flush()` replaces `flushAsync()` - all operations are async

#### New APIs
- `quickStart(dsn:debugLogging:)` - Simple one-line initialization
- `getCircuitBreakerStatus()` - Monitor endpoint health
- `healthCheck()` - Overall SDK health status
- `LuxAnalyticsEvents.eventStream` - Real-time event monitoring
- `LuxAnalyticsVersion.current` - SDK version information

### Requirements
- iOS 18.0+
- Swift 6.0+
- Xcode 16.0+

### Known Issues
- No macOS support (iOS only)
- Requires async context for all operations
- No synchronous API alternatives

### Migration Notes
This is the initial public release.