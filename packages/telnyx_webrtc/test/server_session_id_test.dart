import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

class _FeedingSocket extends TxSocket {
  _FeedingSocket() : super('wss://example.test');
  final sent = <String>[];
  @override
  void connect() => onOpen();
  @override
  void send(dynamic value) => sent.add(value.toString());
  @override
  void close() {}
}

/// OVN-FLP-1 B4: the client adopts the server's session id from the login
/// and gateway-state results (JS `this.sessionid = response.sessid`, native
/// `onLoginSuccessful`), so a recovery login presents the session the server
/// can reattach. Other results (PONG) never change it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ReconnectTokenStore.setSecureBackendForTesting(
      InMemorySecureReconnectStorage(),
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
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

  test('login and REGED results set the server session id; PONG does not',
      () async {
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
    final local = client.sessid;

    socket.onMessage(jsonEncode({
      'jsonrpc': '2.0',
      'id': 'login-1',
      'result': {'message': 'logged in', 'sessid': 'server-session-1'},
    }));
    await pumpEventQueue();
    expect(client.sessid, 'server-session-1');
    expect(client.sessid, isNot(local));

    // A PONG echoes whatever the client sent: never adopted.
    socket.onMessage(jsonEncode({
      'jsonrpc': '2.0',
      'id': 'ping-1',
      'result': {'message': 'PONG', 'sessid': 'echoed-session'},
    }));
    await pumpEventQueue();
    expect(client.sessid, 'server-session-1');

    socket.onMessage(jsonEncode({
      'jsonrpc': '2.0',
      'id': 'gw-1',
      'result': {
        'params': {'state': 'REGED'},
        'sessid': 'server-session-2',
      },
    }));
    await pumpEventQueue();
    expect(client.sessid, 'server-session-2');
  });
}
