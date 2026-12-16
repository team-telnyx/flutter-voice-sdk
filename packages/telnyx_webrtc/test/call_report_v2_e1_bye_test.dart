import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_kmp/telnyx_kmp.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/model/gateway_state.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

/// A signaling socket that opens synchronously and hands frames to the
/// client's message handler.
class _FeedingSocket extends TxSocket {
  _FeedingSocket() : super('wss://example.test');
  @override
  void connect() => onOpen();
  @override
  void send(dynamic value) {}
  @override
  void close() {}
}

/// W32 FIX4B E1: a server BYE before answer (bad destination) is
/// `remote_hangup` — never failed/rejected — with the cause fields passed
/// through and the JS state path new -> requesting -> trying -> hangup ->
/// destroy, without any error event.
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
        _ => null,
      };
    });
  });

  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  Iterable<Map> facts() => nativeCalls
      .where((c) => c.method == 'submit')
      .expand((c) => (c.arguments as Map)['facts'] as List)
      .cast<Map>();

  test(
      'invite reply then remote BYE before answer reports the JS E1 state path '
      'and a remote_hangup call_ended', () async {
    SharedPreferences.setMockInitialValues({});
    ReconnectTokenStore.setSecureBackendForTesting(
      InMemorySecureReconnectStorage(),
    );
    final socket = _FeedingSocket();
    final client = TelnyxClient(
      connectivityChanges: () => const Stream.empty(),
      callReportV2: const CallReportV2Options(captureOnly: true),
    )
      ..txSocket = socket
      ..connectWithCredential(
        CredentialConfig(
          sipUser: 'user',
          sipPassword: 'pass',
          sipCallerIDName: 'caller',
          sipCallerIDNumber: '100',
          notificationToken: 'token',
          debug: false,
          logLevel: LogLevel.none,
        ),
      );
    await pumpEventQueue();
    addTearDown(client.dispose);
    final handler = CallHandler((_) {}, null);
    final call = Call(socket, client, 'session', '', '', handler, () {}, false)
      ..sessionDestinationNumber = '+15550004040';
    handler.call = call;
    call.callId = 'e1-call';
    client.calls['e1-call'] = call;
    client.gatewayState = GatewayState.reged;

    // Outbound dial: new state, then the invite is sent (requesting).
    call.callHandler.changeState(CallState.newCall);
    call.callReportV2Binding?.wireState(V2CallState.requesting);

    // The gateway answers the invite (CALL CREATED).
    socket.onMessage(jsonEncode({
      'jsonrpc': '2.0',
      'id': 'invite-1',
      'result': {
        'callID': 'e1-call',
        'callState': 'CALL CREATED',
      }
    }));

    // The server rejects the destination with a BYE before answer.
    socket.onMessage(jsonEncode({
      'jsonrpc': '2.0',
      'id': 9,
      'method': 'telnyx_rtc.bye',
      'params': {
        'callID': 'e1-call',
        'cause': 'UNALLOCATED_NUMBER',
        'causeCode': 1,
        'sipCode': 404,
        'sipReason': 'Invalid destination number D11',
        'sip_call_id': 'sip-e1',
      }
    }));

    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();

    final stateFacts = facts()
        .where((f) => f['type'] == 'callState')
        .map((f) => f['state'] as String)
        .toList();
    expect(stateFacts, ['new', 'requesting', 'trying', 'hangup', 'destroy'],
        reason: stateFacts.toString());

    final ended =
        facts().where((f) => f['type'] == 'callEndedWithCause').single;
    expect(ended['reason'], 'remote_hangup');
    expect(ended['answered'], isFalse);
    expect(ended['cause'], 'UNALLOCATED_NUMBER');
    expect(ended['cause_code'], 1);
    expect(ended['sip_code'], 404);
    expect(ended['sip_reason'], 'Invalid destination number D11');
    expect(ended['last_state'], 'trying');
    expect(ended['initiator'], 'remote:telnyx_rtc.bye');
    expect(facts().where((f) => f['type'] == 'error'), isEmpty);
  });
}
