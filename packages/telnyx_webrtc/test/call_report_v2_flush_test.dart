import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

/// t057: `TelnyxClient.awaitCallReportV2Flush` is the drain-then-linger flush
/// contract awaited before an app-owned call foreground service stops. The
/// shared reporting runtime exposes no acknowledgement or in-flight count, so
/// a flush is exactly the bounded drain of the pending queue plus the 2 s
/// proxy-forwarding linger, hard-capped at 4 s overall. The reporting owner's
/// `flushWaitFor` seam keeps the waits deterministic: the tests advance a
/// fake clock instead of sleeping real time.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  var hangSubmissions = false;
  final hangingSubmission = Completer<Object?>();

  Future<Object?> nativeReply(MethodCall call) async {
    if (call.method == 'submit' && hangSubmissions) {
      // Never completes: the observation stays queued forever.
      return hangingSubmission.future;
    }
    return switch (call.method) {
      'configure' => 'native-owner',
      'capturedFrames' => <String>[],
      _ => null,
    };
  }

  setUp(() {
    // VSDK-1197 push/reconnect identity checks read SharedPreferences.
    SharedPreferences.setMockInitialValues({});
    hangSubmissions = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, nativeReply);
  });

  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  test('flush is prompt when reporting is disabled', () async {
    final client = _Client(const CallReportV2Options(enabled: false));
    await pump();
    final result = <bool?>[];
    unawaited(client.awaitCallReportV2Flush().then(result.add));
    await pump();
    expect(result.single, isTrue, reason: 'nothing to wait for');
    client.dispose();
  });

  test('flush is prompt when the configuration is capture-only', () async {
    final clock = _FakeClock();
    final client = _Client(const CallReportV2Options(captureOnly: true))
      ..bindFakeWaitFor(clock);
    await pump();
    // A queued capture-only observation must not extend the flush: nothing is
    // sent to the server while the queue drains into capture buffers.
    client.callReportV2Owner.consoleLog('info', 'captured');
    await pump();
    final result = <bool?>[];
    unawaited(client.awaitCallReportV2Flush().then(result.add));
    await pump();
    expect(result.single, isTrue);
    expect(clock.now, Duration.zero);
    client.dispose();
  });

  test('flush is prompt after the owner was shut down', () async {
    final client = _Client(const CallReportV2Options());
    await pump();
    client.dispose();
    final result = <bool?>[];
    unawaited(client.awaitCallReportV2Flush().then(result.add));
    await pump();
    expect(result.single, isTrue);
    client.dispose();
  });

  test('flush drains then lingers before returning true', () async {
    final clock = _FakeClock();
    final client = _Client(const CallReportV2Options())..bindFakeWaitFor(clock);
    await pump();
    client.callReportV2Owner.consoleLog('info', 'observation');
    // Let the observation reach the telemetry transport before flushing.
    await pump();
    final result = <bool?>[];
    unawaited(client.awaitCallReportV2Flush().then(result.add));
    expect(result, isEmpty, reason: 'the flush is not synchronous');
    await pump();
    expect(result.single, isTrue, reason: 'the queue drained');
    expect(
      clock.now,
      TelnyxClient.callReportV2FlushLinger,
      reason: 'an idle queue only consumes the linger',
    );
    client.dispose();
  });

  test('flush is bounded when the drain never completes', () async {
    final clock = _FakeClock();
    final client = _Client(const CallReportV2Options())..bindFakeWaitFor(clock);
    await pump();
    hangSubmissions = true;
    client.callReportV2Owner.consoleLog('info', 'stuck');
    await pump();
    final result = <bool?>[];
    unawaited(client.awaitCallReportV2Flush().then(result.add));
    expect(result, isEmpty, reason: 'the flush is not synchronous');
    await pump();
    expect(
      result.single,
      isFalse,
      reason: 'the drain never completed, but the linger still ran',
    );
    expect(
      clock.now,
      CallReportV2Owner.flushDrainCap + TelnyxClient.callReportV2FlushLinger,
      reason: 'drain budget (2 s, capped at 1.5 s) plus the 2 s linger stay '
          'inside the 4 s overall cap',
    );
    client.dispose();
  });

  test('a smaller timeout shortens the drain budget but never the linger',
      () async {
    final clock = _FakeClock();
    final client = _Client(const CallReportV2Options())..bindFakeWaitFor(clock);
    await pump();
    hangSubmissions = true;
    client.callReportV2Owner.consoleLog('info', 'stuck');
    await pump();
    final result = <bool?>[];
    unawaited(
      client
          .awaitCallReportV2Flush(timeout: const Duration(milliseconds: 100))
          .then(result.add),
    );
    await pump();
    expect(
      result.single,
      isFalse,
      reason: 'a zero drain budget cannot unblock a stuck queue',
    );
    expect(
      clock.now,
      TelnyxClient.callReportV2FlushLinger,
      reason: 'the drain budget is clamped to zero and the linger is kept',
    );
    client.dispose();
  });
}

/// Lets every scheduled microtask run; the channel round-trips complete
/// without needing a longer delay because the flush waits are faked.
Future<void> pump() async {
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

/// The fake clock behind the reporting owner's `flushWaitFor` seam: every
/// wait consumes exactly its own duration of fake time, so the flush's
/// consumed time is observable through [now] while it still completes
/// deterministically without real sleeping.
final class _FakeClock {
  Duration _now = Duration.zero;

  Duration get now => _now;

  Future<void> waitFor(Duration duration) {
    _now += duration;
    return Future<void>.value();
  }
}

class _Client extends TelnyxClient {
  _Client(CallReportV2Options options)
      : super(
          connectivityChanges: () => const Stream.empty(),
          callReportV2: options,
        );

  void bindFakeWaitFor(_FakeClock clock) {
    callReportV2Owner.flushWaitFor = clock.waitFor;
  }
}
