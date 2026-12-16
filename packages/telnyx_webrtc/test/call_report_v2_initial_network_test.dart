import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

class _QuietSocket extends TxSocket {
  _QuietSocket() : super('wss://example.test');
  @override
  void connect() {
    callReportV2Owner?.socketStarting('wss://example.test');
    onOpen();
  }

  @override
  void send(dynamic value) {}
  @override
  void close() {}
}

/// JS/native parity: the first connect reports the current network
/// (`network_changed` initial, with the platform downlink estimate) ahead of
/// socket_connect_started, so the shared core can derive `online` for the
/// socket and call events. The connectivity stream's first matching report is
/// not reported again.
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
        'downlink' => 145.5,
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

  CredentialConfig config() => CredentialConfig(
        sipUser: 'user',
        sipPassword: 'pass',
        sipCallerIDName: 'caller',
        sipCallerIDNumber: '100',
        notificationToken: 'token',
        debug: false,
        logLevel: LogLevel.none,
      );

  test('initial network_changed precedes socket_connect_started, once',
      () async {
    final changes = StreamController<List<ConnectivityResult>>.broadcast();
    addTearDown(changes.close);
    final socket = _QuietSocket();
    final client = TelnyxClient(
      connectivityChanges: () => changes.stream,
      connectivityCheck: () async => [ConnectivityResult.wifi],
      callReportV2: const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;
    socket.callReportV2Owner = client.callReportV2Owner;
    addTearDown(client.dispose);
    client.connectWithCredential(config());
    await pumpEventQueue();
    // The stream's first report of the same network is deduplicated.
    changes.add([ConnectivityResult.wifi]);
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();

    final all = facts();
    final network = [
      for (var i = 0; i < all.length; i++)
        if (all[i]['type'] == 'networkChanged') i,
    ];
    final socketStart = all.indexWhere((f) => f['type'] == 'socketStarting');
    expect(network, hasLength(1));
    expect(socketStart, isNot(-1));
    expect(network.single, lessThan(socketStart));
    final fact = all[network.single];
    expect(fact['network_type'], 'wifi');
    expect(fact['online'], isTrue);
    expect(fact['initial'], isTrue);
    expect(fact['trigger'], 'initial');
    expect(fact['downlink_mbps'], 145.5);
  });

  test('an unavailable connectivity check reports no invented network',
      () async {
    final socket = _QuietSocket();
    final client = TelnyxClient(
      connectivityChanges: () => const Stream.empty(),
      connectivityCheck: () async => throw StateError('no plugin'),
      callReportV2: const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;
    socket.callReportV2Owner = client.callReportV2Owner;
    addTearDown(client.dispose);
    client.connectWithCredential(config());
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();

    expect(facts().where((f) => f['type'] == 'networkChanged'), isEmpty);
    expect(facts().where((f) => f['type'] == 'socketStarting'), isNotEmpty);
  });
}
