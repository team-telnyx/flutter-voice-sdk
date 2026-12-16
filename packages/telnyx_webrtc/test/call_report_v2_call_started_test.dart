import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/model/audio_codec.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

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

  Future<List<Map>> callStartedFacts() async {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final facts = nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .cast<Map>();
    return facts.where((f) => f['type'] == 'callStarted').toList();
  }

  test('outbound call_started carries local caller and remote destination',
      () async {
    final client = _ConnectedClient(const CallReportV2Options(
        captureOnly: true, sdkInstanceId: 'instance-outbound'));
    final socket = _Socket();
    final handler = CallHandler((_) {}, null);
    final call = Call(socket, client, 'session', '', '', handler, () {}, false);
    handler.call = call;
    call
      ..sessionCallerName = 'Local User'
      ..sessionCallerNumber = '+15550000001'
      ..sessionDestinationNumber = '+15550000002'
      ..customHeaders = {'X-Custom-Trace': 'secret-value-never-sent'}
      ..reportingPreferredCodecs = const [
        AudioCodec(mimeType: 'audio/opus', clockRate: 48000, channels: 2),
      ]
      ..reportingCustomHeaders = {'X-Custom-Trace': 'secret-value-never-sent'};
    call.callId = 'outbound-call-id';
    final started = await callStartedFacts();
    expect(started, hasLength(1));
    expect(started.single['direction'], 'outbound');
    expect(started.single['caller_number'], '+15550000001');
    expect(started.single['caller_name'], 'Local User');
    expect(started.single['destination_number'], '+15550000002');
    expect(started.single['preferred_codecs'], ['audio/opus']);
    expect(started.single['custom_header_names'], ['X-Custom-Trace']);
    expect(
      started.single.containsKey('X-Custom-Trace'),
      isFalse,
      reason: 'custom header values must never be reported',
    );
    expect(started.single['isReattach'], isFalse);
    client.dispose();
  });

  test('inbound call facts name the remote caller, never header values',
      () async {
    final client = _ConnectedClient(const CallReportV2Options(
        captureOnly: true, sdkInstanceId: 'instance-inbound'));
    final socket = _Socket();
    final handler = CallHandler((_) {}, null);
    final call = Call(socket, client, 'session', '', '', handler, () {}, false)
      ..reportingCallerName = 'Remote Caller'
      ..reportingCallerNumber = '+15550000003'
      ..reportingDestinationNumber = '+15550000004';
    handler.call = call;
    call.callId = 'incoming-call-id';
    final started = await callStartedFacts();
    expect(started, hasLength(1));
    expect(started.single['direction'], 'inbound');
    expect(started.single['caller_name'], 'Remote Caller');
    expect(started.single['caller_number'], '+15550000003');
    expect(started.single['destination_number'], '+15550000004');
    expect(started.single.containsKey('preferred_codecs'), isFalse);
    expect(started.single.containsKey('custom_header_names'), isFalse);
    client.dispose();
  });
}
