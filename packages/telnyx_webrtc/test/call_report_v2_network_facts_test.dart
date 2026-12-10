import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart'
    show ConnectivityResult;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

/// A signaling socket that connects without touching the network and records
/// outbound frames.
class _SilentSocket extends TxSocket {
  _SilentSocket() : super('wss://example.test');
  @override
  void connect() => onOpen();
  @override
  void send(dynamic value) {}
  @override
  void close() {}
}

/// W32 FIX4B B2: connectivity transitions are reported as V2 `network_changed`
/// facts — including the offline transition (online -> offline/none), which
/// the SDK previously never emitted at all.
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

  Iterable<Map> facts() => nativeCalls
      .where((c) => c.method == 'submit')
      .expand((c) => (c.arguments as Map)['facts'] as List)
      .cast<Map>();

  Iterable<Map> networkFacts() =>
      facts().where((f) => f['type'] == 'networkChanged');

  TelnyxClient connectedClient() {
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
          debug: false,
          logLevel: LogLevel.none,
        ),
      );
    return client;
  }

  test(
      'connectivity transitions emit network_changed facts, including the '
      'offline transition', () async {
    final client = connectedClient();
    addTearDown(() {
      client.dispose();
    });

    await pumpEventQueue();
    connectivity.add([ConnectivityResult.wifi]);
    await pumpEventQueue();
    connectivity.add([ConnectivityResult.wifi]);
    await pumpEventQueue();
    // Airplane mode: the only reported type flips to none.
    connectivity.add([ConnectivityResult.none]);
    await pumpEventQueue();
    connectivity.add([ConnectivityResult.none]);
    await pumpEventQueue();
    // Recovery, deduplicated per transition.
    connectivity.add([ConnectivityResult.mobile]);
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();

    expect(networkFacts().map((f) => f['network_type']).toList(),
        ['wifi', 'none', 'cellular'],
        reason: facts().map((f) => f['type']).toList().toString());
    expect(networkFacts().map((f) => f['online']).toList(), [true, false, true],
        reason: facts().toString());
    expect(
        networkFacts().map((f) => f['initial']).toList(), [true, false, false]);
    expect(networkFacts().map((f) => f['trigger']).toList(),
        ['initial', 'offline', 'online']);
  });
}
