import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

/// Gap #3: like JS, a network drop keeps the old leg `active` while offline;
/// it moves `active -> recovering` only when recovery resolves (at the
/// reattach, just before its `call_ended`, or when the call ends while still
/// recovering), and the reattached leg goes `recovering -> active`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final nativeCalls = <MethodCall>[];
  late CallReportV2Owner owner;
  var leases = 0;

  setUp(() {
    nativeCalls.clear();
    leases = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      return switch (call.method) {
        'configure' => 'native-owner',
        'beginCall' => 'lease-${++leases}',
        'capturedFrames' => <String>[],
        _ => null,
      };
    });
    owner = CallReportV2Owner(
      'fixture',
      const CallReportV2Options(captureOnly: true),
    );
  });

  tearDown(() async {
    owner.shutdown();
    await owner.capturedFrames();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  /// `call_state` names and `call_ended` markers of one lease, in order.
  List<String> timeline(String lease) => nativeCalls
      .where((c) => c.method == 'submit')
      .expand((c) => (c.arguments as Map)['facts'] as List)
      .cast<Map>()
      // call_state carries `callHandle`, call_ended `call_handle`.
      .where((f) => (f['callHandle'] ?? f['call_handle']) == lease)
      .map(
        (f) => switch (f['type']) {
          'callState' => f['state'] as String,
          'callEndedWithCause' => 'ended:${f['last_state']}',
          _ => null,
        },
      )
      .whereType<String>()
      .toList();

  CallReportV2Call begin() => owner.beginCall(
        'call',
        outbound: false,
        iceServersCount: 0,
        customIceServers: false,
      );

  test('the old leg stays active while offline and recovers in place',
      () async {
    begin()
      ..state(CallState.active)
      ..state(CallState.dropped)
      ..state(CallState.reconnecting);
    await owner.capturedFrames();
    expect(timeline('lease-1'), ['active']);
  });

  test('a recovery that resumes in place never reports recovering', () async {
    begin()
      ..state(CallState.active)
      ..state(CallState.dropped)
      ..state(CallState.reconnecting)
      ..state(CallState.active);
    await owner.capturedFrames();
    expect(timeline('lease-1'), ['active']);
  });

  test('reattach: old leg active->recovering, new leg recovering->active',
      () async {
    begin()
      ..state(CallState.active)
      ..state(CallState.dropped);
    await owner.capturedFrames();
    expect(timeline('lease-1'), ['active']);

    final replacement = begin()
      ..state(CallState.connecting)
      ..state(CallState.active);
    await owner.capturedFrames();
    expect(timeline('lease-1'), ['active', 'recovering', 'ended:recovering']);
    expect(timeline('lease-2'), ['recovering', 'active']);
    expect(replacement.lastNonTerminalWireStateName, 'active');
  });

  test('ending while still offline reports recovering before hangup', () async {
    final call = begin()
      ..state(CallState.active)
      ..state(CallState.dropped)
      ..state(CallState.done);
    expect(call.destroy(), isTrue);
    expect(call.lastNonTerminalWireStateName, 'recovering');
    await owner.capturedFrames();
    expect(timeline('lease-1'), ['active', 'recovering', 'hangup', 'destroy']);
  });

  test('a give-up that ends straight from DROPPED reports recovering first',
      () async {
    final call = begin()
      ..state(CallState.active)
      ..state(CallState.dropped);
    expect(call.destroy(), isTrue);
    expect(call.lastNonTerminalWireStateName, 'recovering');
    await owner.capturedFrames();
    expect(timeline('lease-1'), ['active', 'recovering', 'destroy']);
  });
}
