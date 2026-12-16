import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart'
    show ConnectivityResult;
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
import 'package:telnyx_webrtc/utils/logging/log_level.dart';
import 'package:telnyx_webrtc/utils/websocket_utils.dart';

class _SilentSocket extends TxSocket {
  _SilentSocket() : super('wss://example.test');
  @override
  void connect() => onOpen();
  @override
  void send(dynamic value) {}
  @override
  void close() {}
}

/// OVN-FLP-1 B2: a network loss during a call reports the JS/native coded
/// errors in the call's report: WEBSOCKET_ERROR (45002) for the dart:io
/// transport failure (a 1002 close) and NETWORK_OFFLINE (48001) when the
/// device is confirmed offline.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final nativeCalls = <MethodCall>[];
  late StreamController<List<ConnectivityResult>> connectivity;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ReconnectTokenStore.setSecureBackendForTesting(
      InMemorySecureReconnectStorage(),
    );
    connectivity = StreamController<List<ConnectivityResult>>.broadcast();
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

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await connectivity.close();
  });

  Iterable<String?> errorCodes() => nativeCalls
      .where((c) => c.method == 'submit')
      .expand((c) => (c.arguments as Map)['facts'] as List)
      .cast<Map>()
      .where((f) => f['type'] == 'error')
      .map((f) => f['code'] as String?);

  Future<TelnyxClient> clientWithCall(String id) async {
    final client = TelnyxClient(connectivityChanges: () => connectivity.stream)
      ..txSocket = _SilentSocket()
      ..connectWithCredential(
        CredentialConfig(
          sipUser: 'user',
          sipPassword: 'pass',
          sipCallerIDName: 'caller',
          sipCallerIDNumber: '100',
          notificationToken: 'token',
          autoReconnect: true,
          reconnectionTimeout: 60000,
          debug: false,
          logLevel: LogLevel.none,
        ),
      );
    await pumpEventQueue();
    client.gatewayState = GatewayState.reged;
    final handler = CallHandler((_) {}, null);
    final call =
        Call(client.txSocket, client, 'session', '', '', handler, () {}, false);
    handler.call = call;
    call.callId = id;
    client.calls[id] = call;
    call.callHandler.changeState(CallState.newCall);
    call.callHandler.changeState(CallState.active);
    await pumpEventQueue();
    return client;
  }

  test('a dart:io transport failure (1002 close) is a transport error', () {
    expect(WebSocketUtils.isTransportError(1002), isTrue);
    expect(WebSocketUtils.isTransportError(1000), isFalse);
    expect(WebSocketUtils.isTransportError(1006), isFalse);
  });

  test('a 1002 socket close in a call reports WEBSOCKET_ERROR 45002', () async {
    final client = await clientWithCall('ws-error-call');
    addTearDown(client.dispose);

    client.txSocket.onClose(1002, 'Closed for unknown reason');
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();

    expect(errorCodes(), contains('45002'));
  });

  test('a confirmed offline drop in a call reports NETWORK_OFFLINE 48001',
      () async {
    final client = await clientWithCall('offline-call');
    addTearDown(client.dispose);

    connectivity.add([ConnectivityResult.none]);
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();

    expect(errorCodes(), contains('48001'));
  });
}
