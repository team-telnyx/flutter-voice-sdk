import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

/// OVN-FLP-2: the call's timing marks accumulate on the report binding and
/// leave once as one call_timings host event (schema fields top-level, the
/// telemetry's own marks under `extra`), with `complete=false` when the call
/// ends before the emission conditions held.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final nativeCalls = <MethodCall>[];

  setUp(() {
    nativeCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      return switch (call.method) {
        'configure' => 'native-owner',
        'beginCall' => 'native-call-lease',
        'capturedFrames' => <String>[],
        _ => null,
      };
    });
  });

  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  List<Map> allFacts() => nativeCalls
      .where((c) => c.method == 'submit')
      .expand((c) => (c.arguments as Map)['facts'] as List)
      .cast<Map>()
      .toList();

  List<Map> timingsFacts() => allFacts()
      .where((f) => f['type'] == 'hostEvent' && f['event'] == 'call_timings')
      .toList();

  Map<String, Object?> decodedTimings(Map fact) {
    final decoded = jsonDecode(fact['payload'] as String) as Map;
    return Map<String, Object?>.from(decoded);
  }

  CallReportV2Call timedCall(CallReportV2Owner owner, String id) {
    final call = owner.beginCall(
      id,
      outbound: true,
      iceServersCount: 1,
      customIceServers: false,
    );
    call.timing('peer_created_ms', 5);
    call.timing('sdp_sent_ms', 60);
    call.timing('dtls_connected_ms', 6100);
    return call;
  }

  test('emits one call_timings with schema fields and extras placement',
      () async {
    final owner = CallReportV2Owner(
      'test',
      const CallReportV2Options(
          captureOnly: true, sdkInstanceId: 'instance-timings'),
    )..hostEventFacts = true;
    addTearDown(owner.shutdown);
    final call = timedCall(owner, 'timed-call-1');
    call.timing('ice_checking_ms', 5980);
    call.timing('peer_connecting_ms', 5990);
    // Not yet: the call is not active.
    call.timing('first_packet_sent_ms', 6200);
    expect(timingsFacts(), isEmpty);
    call.state(CallState.active);
    call.timing('ice_connected_ms', 6050);
    expect(timingsFacts(), isEmpty);
    // The post-ICE stats sample completes the conditions.
    call.stats(0, const {'in.packetsReceived': 120.0}, 1000, null);
    call.statsSampleObserved();
    await pumpEventQueue();
    final emitted = timingsFacts();
    expect(emitted, hasLength(1));
    expect(emitted.single['call_handle'], 'native-call-lease');
    final decoded = decodedTimings(emitted.single);
    expect(decoded['complete'], isTrue);
    expect(decoded['dtls_connected_ms'], 6100.0);
    expect(decoded['ice_connected_ms'], 6050.0);
    expect(decoded['first_packet_received_ms'], isNull);
    expect(decoded.containsKey('first_packet_sent_ms'), isFalse);
    final extra = decoded['extra'] as Map;
    expect(extra, {
      'ice_checking_ms': 5980.0,
      'peer_connecting_ms': 5990.0,
      'first_packet_sent_ms': 6200.0,
    });
  });

  test('first-packet marks come from the V2 stats samples, first mark wins',
      () async {
    final owner = CallReportV2Owner(
      'test',
      const CallReportV2Options(
          captureOnly: true, sdkInstanceId: 'instance-first-packet'),
    )..hostEventFacts = true;
    addTearDown(owner.shutdown);
    final call = timedCall(owner, 'timed-call-2');
    call.state(CallState.active);
    call.timing('ice_connected_ms', 6000);
    // First sample with no packets: nothing is marked.
    call.stats(
        0,
        const {
          'out.packetsSent': 0.0,
          'in.packetsReceived': 0.0,
        },
        1000,
        null);
    // The sample after ICE connected completes the conditions without marks.
    call.statsSampleObserved();
    await pumpEventQueue();
    final first = decodedTimings(timingsFacts().single);
    expect(first['first_packet_sent_ms'], isNull);
    expect(first['first_packet_received_ms'], isNull);
    expect(timingsFacts(), hasLength(1));
    // A later sample cannot re-open the timings.
    call.stats(
        0,
        const {
          'out.packetsSent': 500.0,
          'in.packetsReceived': 900.0,
        },
        1000,
        null);
    await pumpEventQueue();
    expect(timingsFacts(), hasLength(1));
  });

  test('one call_timings only, never twice, once complete=true was sent',
      () async {
    final owner = CallReportV2Owner(
      'test',
      const CallReportV2Options(
          captureOnly: true, sdkInstanceId: 'instance-once'),
    )..hostEventFacts = true;
    addTearDown(owner.shutdown);
    final call = timedCall(owner, 'timed-call-3');
    call.state(CallState.active);
    call.timing('ice_connected_ms', 6000);
    call.stats(0, const {'in.packetsReceived': 5.0}, 1000, null);
    call.statsSampleObserved();
    await pumpEventQueue();
    expect(timingsFacts(), hasLength(1));
    call.stats(0, const {'in.packetsReceived': 6.0}, 1000, null);
    call.timing('call_active_ms', 6400);
    call.state(CallState.held);
    await pumpEventQueue();
    expect(timingsFacts(), hasLength(1));
    // Ending after the emission sends no second call_timings.
    call.beginEnd();
    call.ended(
      reason: 'local_hangup',
      lastState: CallState.active,
      answered: true,
      durationMs: 6400,
    );
    await pumpEventQueue();
    expect(timingsFacts(), hasLength(1));
    expect(decodedTimings(timingsFacts().single)['complete'], isTrue);
  });

  test(
      'call_timings stays pending without ICE connected and reports on the '
      'fallback timer', () async {
    final owner = CallReportV2Owner(
      'test',
      const CallReportV2Options(
          captureOnly: true, sdkInstanceId: 'instance-fallback'),
    )..hostEventFacts = true;
    addTearDown(owner.shutdown);
    owner.callTimingsFallbackDelay = const Duration(milliseconds: 10);
    final call = timedCall(owner, 'timed-call-4');
    call.state(CallState.active);
    // No ice_connected_ms mark: the sample evidence can never complete.
    call.stats(0, const {'in.packetsReceived': 5.0}, 1000, null);
    await pumpEventQueue();
    expect(timingsFacts(), isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await pumpEventQueue();
    final emitted = timingsFacts();
    expect(emitted, hasLength(1));
    final decoded = decodedTimings(emitted.single);
    expect(decoded['complete'], isTrue);
    expect(decoded['dtls_connected_ms'], 6100.0);
  });

  test('a call that ends early reports its marks with complete=false',
      () async {
    final owner = CallReportV2Owner(
      'test',
      const CallReportV2Options(
          captureOnly: true, sdkInstanceId: 'instance-early-end'),
    )..hostEventFacts = true;
    addTearDown(owner.shutdown);
    final call = timedCall(owner, 'timed-call-5');
    call.timing('first_packet_sent_ms', 6200);
    call.state(CallState.active);
    // Never ICE connected: the emission conditions never held.
    call.beginEnd();
    call.ended(
      reason: 'local_hangup',
      lastState: CallState.active,
      answered: true,
      durationMs: 6400,
    );
    await pumpEventQueue();
    final timings = timingsFacts();
    expect(timings, hasLength(1));
    final decoded = decodedTimings(timings.single);
    expect(decoded['complete'], isFalse);
    expect(decoded['dtls_connected_ms'], 6100.0);
    expect(decoded['ice_connected_ms'], isNull);
    expect((decoded['extra'] as Map)['first_packet_sent_ms'], 6200.0);
    // The timings fact leaves in the same batch as the terminal fact.
    final submissions =
        nativeCalls.where((c) => c.method == 'submit').toList(growable: false);
    final timingBatch = submissions
        .lastWhere((c) => (c.arguments['facts'] as List)
            .whereType<Map>()
            .any((f) => f['event'] == 'call_timings'))
        .arguments['facts'] as List;
    expect(timingBatch, hasLength(2));
    expect((timingBatch.first as Map)['event'], 'call_timings');
    expect((timingBatch.first as Map)['call_handle'], 'native-call-lease');
    expect((timingBatch.last as Map)['type'], 'callEndedWithCause');
  });

  test('a replaced (reattach) segment reports its marks with complete=false',
      () async {
    final owner = CallReportV2Owner(
      'test',
      const CallReportV2Options(
          captureOnly: true, sdkInstanceId: 'instance-reattach'),
    )..hostEventFacts = true;
    addTearDown(owner.shutdown);
    final first = timedCall(owner, 'timed-call-6');
    first.state(CallState.active);
    // The first segment's native lease must exist before the reattach, like
    // the production order (the bridge attributes only to known leases).
    await owner.capturedFrames();
    final second = owner.beginCall(
      'timed-call-6',
      outbound: true,
      iceServersCount: 1,
      customIceServers: false,
    );
    await pumpEventQueue();
    final timings = timingsFacts();
    expect(timings, hasLength(1));
    expect(decodedTimings(timings.single)['complete'], isFalse);
    expect(second.valid, isTrue);
    expect(first.valid, isFalse);
  });
}
