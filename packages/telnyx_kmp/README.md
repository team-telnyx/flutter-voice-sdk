# Call Report V2 native candidate

This **unpublished, source-only companion** is the native reporting bridge for the Flutter SDK.
Dart forwards a finite set of typed host observations; KMP owns the V2 contract, SDK/call identity,
sequence, sanitization, metrics, call totals and separate authenticated telemetry socket.
V1 signaling and reporting remain active. Flutter web is excluded.

## Ownership and bounds

`CallReportV2Options` defaults to enabled with instance-scoped console mirroring.
`captureOnly` keeps capture without uploading; `consoleMirroring: false` disables console copies.
Native registry owners survive Flutter-engine detach. Explicit client disposal shuts down the owner.
To adopt a pre-engine owner, supply the **complete matching immutable configuration**: native key,
SDK instance ID/version, OS version, environment, initial login type, capture/enable flags.
A key alone cannot adopt an arbitrary owner, and two accounts must use separate SDK instances.

Dart scheduling is bounded to 128 pending operations; native process admission is 64 ordinary
operations with a separate bounded shutdown lane. Facts are limited to 100 per batch and 256KiB
encoded UTF-8. Missing/invalid enums, stale handles and nonfinite numeric stats fail at the native
boundary. The complete batch is validated before effects. Native initialization and requests have
three-second bridge deadlines. Auth overflow and failed operations fail closed, issuing native
shutdown rather than silently retaining old credentials. Detach rejects pending channel results;
it does not destroy a reusable native owner.

Each real Call has an immutable opaque binding. Actual reattachment invalidates the previous
binding; peer creation increments a local callback epoch and tells KMP to reset/carry the stats
baseline. Duplicate terminal callbacks cannot lazily recreate ended calls. Raw stats are sampled
at 1Hz, with one in-flight read and a one-second bound; teardown obtains a fresh bounded final
sample before peer disposal. Reporting failures never block the native call lifecycle.

## Published dependency and optional local candidate

The default Android dependency is the published Telnyx shared module 0.2.10 from JitPack
(`com.github.team-telnyx.telnyx-shared-module:observability-api:0.2.10`); iOS consumes the
release podspec of `TelnyxSharedModule` 0.2.10. A local candidate checkout can still be
substituted by the validation host's `telnyxSharedCandidateRoot` Gradle property, which
swaps the same published coordinate for the exact local KMP source. No candidate binaries
are committed.

```sh
cd example
# Optional: substitute the published 0.2.10 artifact with a local KMP candidate checkout.
ORG_GRADLE_PROJECT_telnyxSharedCandidateRoot=/absolute/path/to/kmp-candidate \
  flutter test integration_test/v2_bridge_test.dart -d emulator-5554
flutter test integration_test/v2_bridge_test.dart -d <ios-simulator-id>
```

The real-engine fixture checks native owner adoption, typed call creation and states, peer
replacement totals, stale-lease rejection without owner poisoning, timestamps/sequences,
credential absence and shutdown/restart. This does not establish backend acceptance or device
push delivery. Those remain real-call/APNs/FCM gates.

## Actual SDK hooks and remaining acceptance gates

The production Dart SDK forwards SDK-created, app lifecycle, call-start/state/metrics/end,
actual native WebSocket connect/open/close/failure/send/receive, authenticated and anonymous
login, gateway/ready and server-confirmed signaling context. Native KMP owns login/ready dedupe,
auth revocation, credential ordering, reconnect socket timing, identity, sequencing and sanitizer.
Auth and all host facts carry their original UTC callback timestamp, not native drain time.
Explicit user disconnect suspends reporting; subsequent authenticated configuration installs new
credentials before resume. Anonymous configuration revokes the previous authenticated sender.

Real Peer ICE connection callbacks carry an immutable peer epoch, rejecting replacement callbacks.
Existing per-call LatencyTracker measurements feed finite canonical timing fields; KMP owns the
accumulating timing payload. No second Dart reporting clock/reducer was introduced. Client/Call/Peer/
Socket console observations are mirrored through an **instance-scoped** logger sink; unowned global
utility logs are deliberately not broadcast into every account. KMP sanitizes before capture/upload.
Malformed/non-object/oversized signaling observations and oversized UTF-8 logs are skipped before
native admission so they cannot poison an otherwise healthy owner. Original signaling delivery and
V1 logger/reporting behavior are unchanged.

This is not a claim that all 32 canonical events have a truthful mobile source. Push-before-engine
native ingress, detailed device/route events and physical FCM/APNs/CallKit/ConnectionService paths
need acceptance against their owning application/native lifecycle. No provisional authenticated
owner is invented. `sdk_created` measures the actual reporting-owner constructor setup using a monotonic stopwatch;
it does not claim to measure asynchronous native initialization or the entire application startup; terminal duration reuses V1 tracking and is zero when unavailable. Raw
arbitrary client/call options are not accepted across the bridge. Canonical voice audio/ICE options
are mapped from actual SDK options; unsupported optional fields remain null. Flutter web remains V1.

A local candidate is not a distributed package: public source/binary dependency adoption and release
approval remain separate. No PR/push/release is authorized by this local integration work. Live
backend ingestion/rendered reports, actual phone calls and resource budgets remain external
acceptance gates and must not be inferred from simulator or loopback success.

For a newly configured Flutter SDK client, the normal entrypoint is:

```dart
final client = TelnyxClient(
  callReportV2: const CallReportV2Options(captureOnly: true),
);
```

Explicit pre-engine adoption additionally supplies `nativeClientKey`, `sdkInstanceId`,
`osVersion` and `initialLoginType` matching the native slot. The native bootstrap must use the
Flutter SDK flavor/version, not attempt to adopt an unrelated Android/iOS SDK instance.

## Log forwarding caps

Forwarded SDK log lines (`CallReportV2Owner.consoleLog`) leave as categorized `logs` events:
levels map to the shared vocabulary (trace/verbose -> debug, debug, info, warn/warning -> warn,
error) and only debug, info, warn and error lines are forwarded; the KMP `categorizeLog` derives
the JS category (call/connection/ice/media/warning/error/general). Two caps apply before a line
leaves:

- **16 KiB per line.** Larger lines are skipped, never truncated.
- **Rate cap: 50 lines/s, burst 100.** A token bucket admits lines; beyond it lines are dropped
  and counted, and when the bucket refills one `V2 log rate cap: dropped N lines` info line
  reports how many lines were dropped.

