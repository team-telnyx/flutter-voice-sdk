import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/model/gateway_state.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

class _FeedingSocket extends TxSocket {
  _FeedingSocket() : super('wss://example.test');
  @override
  void connect() => onOpen();
  @override
  void send(dynamic value) {}
  @override
  void close() {}
}

/// OVN-FLP-1: a local `endCall()` reports the cause its BYE sends
/// (NORMAL_CLEARING/16 after answer, USER_BUSY/17 when rejecting a ringing
/// call) and the JS `hangup()` initiator `app:call.hangup`, like JS 2.28.2
/// and native #903.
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

  Future<(TelnyxClient, Call)> liveCall(String id) async {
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
    final call = Call(socket, client, 'session', '', '', handler, () {}, false);
    handler.call = call;
    call.callId = id;
    client.calls[id] = call;
    client.gatewayState = GatewayState.reged;
    return (client, call);
  }

  test('local hangup of an active call reports NORMAL_CLEARING/16', () async {
    final (client, call) = await liveCall('local-hangup-call');
    call.callHandler.changeState(CallState.newCall);
    call.callHandler.changeState(CallState.active);

    call.endCall();
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();

    final ended =
        facts().where((f) => f['type'] == 'callEndedWithCause').single;
    expect(ended['reason'], 'local_hangup');
    expect(ended['cause'], 'NORMAL_CLEARING');
    expect(ended['cause_code'], 16);
    expect(ended['initiator'], 'app:call.hangup');
  });

  test('rejecting a ringing call reports USER_BUSY/17', () async {
    final (client, call) = await liveCall('local-reject-call');
    call.callHandler.changeState(CallState.ringing);

    call.endCall();
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();

    final ended =
        facts().where((f) => f['type'] == 'callEndedWithCause').single;
    expect(ended['cause'], 'USER_BUSY');
    expect(ended['cause_code'], 17);
    expect(ended['initiator'], 'app:call.hangup');
  });
}
