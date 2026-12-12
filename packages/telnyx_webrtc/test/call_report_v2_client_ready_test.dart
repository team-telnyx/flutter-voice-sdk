import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/gateway_state.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

class _FeedingSocket extends TxSocket {
  _FeedingSocket() : super('wss://example.test');
  final sent = <Map<String, dynamic>>[];
  @override
  void connect() => onOpen();
  @override
  void send(dynamic value) {
    callReportV2Owner?.signalingFrame(value, outbound: true);
    sent.add(jsonDecode(value as String) as Map<String, dynamic>);
  }

  @override
  void close() {}

  void receive(Map<String, dynamic> message) {
    final text = jsonEncode(message);
    callReportV2Owner?.signalingFrame(text, outbound: false);
    onMessage(text);
  }
}

/// JS/native parity: client_ready is reported on the REGED gateway answer,
/// after that frame reached the shared core, so client_ready.extra carries the
/// REGED params (call_report_id, gateway_state, server_result). The
/// `telnyx_rtc.clientReady` notification alone reports nothing.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final nativeCalls = <MethodCall>[];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ReconnectTokenStore.setSecureBackendForTesting(
      InMemorySecureReconnectStorage(),
    );
    nativeCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      return switch (call.method) {
        'configure' => 'native-owner',
        'capturedFrames' => <String>[],
        _ => null,
      };
    });
  });

  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  List<Map> facts() => nativeCalls
      .where((c) => c.method == 'submit')
      .expand((c) => (c.arguments as Map)['facts'] as List)
      .cast<Map>()
      .toList();

  test('clientReady fact follows the mirrored REGED answer, once', () async {
    final socket = _FeedingSocket();
    final client = TelnyxClient(
      connectivityChanges: () => const Stream.empty(),
      callReportV2: const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;
    socket.callReportV2Owner = client.callReportV2Owner;
    addTearDown(client.dispose);
    client.connectWithCredential(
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
    final login = socket.sent.firstWhere((m) => m['method'] == 'login');
    socket.receive({
      'jsonrpc': '2.0',
      'id': login['id'],
      'result': {'message': 'logged in', 'sessid': 'server-session'},
    });
    await pumpEventQueue();
    socket.receive({
      'jsonrpc': '2.0',
      'id': 'ready-1',
      'method': 'telnyx_rtc.clientReady',
      'params': {'reattached_sessions': <Object>[]},
    });
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();
    expect(facts().where((f) => f['type'] == 'clientReady'), isEmpty);

    socket.receive({
      'jsonrpc': '2.0',
      'id': 'gw-1',
      'result': {
        'params': {'state': 'REGED', 'call_report_id': 'cri-1'},
        'sessid': 'server-session',
      },
    });
    await pumpEventQueue();
    // A second REGED answer while registered reports nothing new.
    socket.receive({
      'jsonrpc': '2.0',
      'id': 'gw-2',
      'result': {
        'params': {'state': 'REGED'},
        'sessid': 'server-session',
      },
    });
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();

    final all = facts();
    final ready = [
      for (var i = 0; i < all.length; i++)
        if (all[i]['type'] == 'clientReady') i,
    ];
    expect(ready, hasLength(1));
    final reged = all.indexWhere(
      (f) =>
          f['type'] == 'signalingFrame' &&
          (f['text'] as String).contains('cri-1'),
    );
    expect(reged, isNot(-1));
    expect(reged, lessThan(ready.single));

    // A recovery reconnect keeps the REGED registration: its clientReady
    // notification is the ready point, and it polls the gateway for
    // observation only (JS/native parity).
    socket.receive({
      'jsonrpc': '2.0',
      'id': 'ready-2',
      'method': 'telnyx_rtc.clientReady',
      'params': {
        'reattached_sessions': <Object>['call-1'],
      },
    });
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();
    final polls =
        socket.sent.where((m) => m['method'] == 'telnyx_rtc.gatewayState');
    expect(polls, hasLength(2));
    expect(facts().where((f) => f['type'] == 'clientReady'), hasLength(2));

    // Its answer is reported, never acted on: even a non-REGED state
    // leaves the registration alone.
    final gatewayFacts = facts().where((f) => f['type'] == 'gateway').length;
    socket.receive({
      'jsonrpc': '2.0',
      'id': polls.last['id'],
      'result': {
        'params': {'state': 'FAIL_WAIT'},
        'sessid': 'server-session',
      },
    });
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();
    expect(facts().where((f) => f['type'] == 'gateway'),
        hasLength(gatewayFacts + 1));
    expect(client.gatewayState, GatewayState.reged);
    expect(
      socket.sent.where((m) => m['method'] == 'telnyx_rtc.gatewayState'),
      hasLength(2),
    );
  });
}
