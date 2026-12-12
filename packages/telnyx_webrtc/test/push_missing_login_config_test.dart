import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/model/push_notification.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';

class _CountingSocket extends TxSocket {
  _CountingSocket() : super('wss://example.test');
  int connects = 0;
  final messages = <Map<String, dynamic>>[];
  @override
  void connect() => connects++;
  @override
  void close() {}
  @override
  void send(dynamic data) => messages.add(jsonDecode(data as String));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _CountingSocket socket;
  late TelnyxClient client;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ReconnectTokenStore.setSecureBackendForTesting(
      InMemorySecureReconnectStorage(),
    );
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    socket = _CountingSocket();
    client = TelnyxClient(connectivityChanges: () => const Stream.empty())
      ..txSocket = socket;
  });

  tearDown(() {
    client.dispose();
    debugDefaultTargetPlatformOverride = null;
  });

  // W10 Samsung push answer: the host passed no config (its stored
  // credentials could not be read), the SDK still opened a socket, the open
  // callback silently did nothing (no login), and 10 s later the pending
  // answer timeout sent a BYE on a socket that never logged in.
  for (final mode in <String>['answer', 'decline', 'plain']) {
    test('push $mode without any login config never opens a socket', () async {
      final metadata = PushMetaData(callId: 'incoming', voiceSdkId: 'test-sdk-id')
        ..isAnswer = mode == 'answer'
        ..isDecline = mode == 'decline';
      await client.handlePushNotification(metadata, null, null);
      await pumpEventQueue();

      expect(socket.connects, 0);
      expect(socket.messages, isEmpty);
    });
  }
}
