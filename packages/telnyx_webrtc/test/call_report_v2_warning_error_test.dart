import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error_codes.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'package:telnyx_webrtc/utils/stats/call_report_collector.dart';
import 'package:telnyx_webrtc/utils/stats/quality_warning_monitor.dart';

class _Socket extends TxSocket {
  _Socket() : super('wss://example.test');
  final sent = <String>[];
  @override
  void send(dynamic value) => sent.add(value as String);
  @override
  void close() {}
}

class _ConnectedClient extends TelnyxClient {
  _ConnectedClient(CallReportV2Options options)
      : super(
            connectivityChanges: () => const Stream.empty(),
            callReportV2: options);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final nativeCalls = <MethodCall>[];
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    nativeCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      return switch (call.method) {
        'configure' => 'native-owner',
        'beginCall' => 'native-call-lease',
        'capturedFrames' => <String>[],
        _ => null
      };
    });
  });
  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  Future<List<Map>> facts() async {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    return nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .cast<Map>()
        .toList();
  }

  StatsInterval intervalWithRtt(double rtt) => StatsInterval(
        intervalStartUtc: '2026-12-02T10:00:00.000Z',
        intervalEndUtc: '2026-12-02T10:00:01.000Z',
        connection: ConnectionStats(roundTripTimeAvg: rtt),
      );

  test('quality warnings carry metric, value and threshold as call_warning',
      () async {
    final client = _ConnectedClient(
        const CallReportV2Options(captureOnly: true, sdkInstanceId: 'w'));
    final socket = _Socket();
    final handler = CallHandler((_) {}, null);
    final call = Call(socket, client, 'session', '', '', handler, () {}, false);
    handler.call = call;
    call.callId = 'warning-call';
    final monitor = QualityWarningMonitor(
      callId: call.callId!,
      onWarning: (warning) => client.emitTelnyxWarning(
        warning,
        callId: call.callId,
        source: 'quality_warning_monitor',
      ),
    );
    for (var i = 0; i < 3; i++) {
      monitor.checkStats(intervalWithRtt(0.6));
      await pumpEventQueue();
    }
    final warnings = (await facts())
        .where((f) => f['type'] == 'callWarning')
        .cast<Map>()
        .toList();
    expect(warnings, hasLength(1));
    expect(warnings.single['code'], 31001);
    expect(warnings.single['name'], 'HIGH_RTT');
    expect(warnings.single['metric'], 'rtt_s');
    expect(warnings.single['value'], 0.6);
    expect(warnings.single['threshold'], 0.4);
    // B1/B2: the fact is stamped with the call's own native handle.
    expect(warnings.single['call_handle'], 'native-call-lease');
    expect(warnings.single.containsKey('callHandle'), isFalse);
    client.dispose();
  });

  test('warnings without a live call never fabricate attribution', () async {
    final client = _ConnectedClient(
        const CallReportV2Options(captureOnly: true, sdkInstanceId: 'w2'));
    final monitor = QualityWarningMonitor(callId: 'unknown-call');
    for (var i = 0; i < 3; i++) {
      monitor.checkStats(intervalWithRtt(0.6));
      await pumpEventQueue();
    }
    final warnings = (await facts())
        .where((f) => f['type'] == 'callWarning')
        .cast<Map>()
        .toList();
    expect(warnings, isEmpty);
    client.dispose();
  });

  test('coded SDK errors report the error fact family', () async {
    final client = _ConnectedClient(
        const CallReportV2Options(captureOnly: true, sdkInstanceId: 'e'));
    final socket = _Socket();
    final handler = CallHandler((_) {}, null);
    final call = Call(socket, client, 'session', '', '', handler, () {}, false);
    handler.call = call;
    call.callId = 'error-call';
    client.emitStructuredErrorCode(
      TelnyxErrorCodes.peerClosedDuringInit,
      callId: call.callId,
      message: 'peer closed while initializing',
    );
    final errors =
        (await facts()).where((f) => f['type'] == 'error').cast<Map>().toList();
    expect(errors, hasLength(1));
    expect(errors.single['code'], '44005');
    expect(errors.single['name'], 'PEER_CLOSED_DURING_INIT');
    expect(errors.single['message'], 'peer closed while initializing');
    expect(errors.single['is_fatal'], isTrue);
    // B1/B2: the fact is stamped with the call's own native handle.
    expect(errors.single['call_handle'], 'native-call-lease');
    expect(errors.single.containsKey('callHandle'), isFalse);
    client.dispose();
  });

  test(
      'session errors raised while a call is live are stamped with that call '
      '(B1/B2 untokenized errors)', () async {
    final client = _ConnectedClient(
        const CallReportV2Options(captureOnly: true, sdkInstanceId: 'u'));
    final socket = _Socket();
    final handler = CallHandler((_) {}, null);
    final call = Call(socket, client, 'session', '', '', handler, () {}, false);
    handler.call = call;
    call.callId = 'live-call';
    client.emitStructuredErrorCode(
      TelnyxErrorCodes.webSocketError,
      message: 'signaling request ping timed out',
    );
    final errors =
        (await facts()).where((f) => f['type'] == 'error').cast<Map>().toList();
    expect(errors, hasLength(1));
    expect(errors.single['call_handle'], 'native-call-lease');
    expect(errors.single['message'], 'signaling request ping timed out');
    client.dispose();
  });

  test(
      'session errors without a live call stay unreported (no call-less facts)',
      () async {
    final client = _ConnectedClient(
        const CallReportV2Options(captureOnly: true, sdkInstanceId: 'u2'));
    client.emitStructuredErrorCode(
      TelnyxErrorCodes.webSocketError,
      message: 'socket gone',
    );
    final errors =
        (await facts()).where((f) => f['type'] == 'error').cast<Map>().toList();
    expect(errors, isEmpty);
    client.dispose();
  });
}
