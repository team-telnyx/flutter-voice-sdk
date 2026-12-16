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
import 'package:telnyx_webrtc/src/recovery/call_recovery_binding.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

/// A signaling socket that connects without touching the network and records
/// outbound frames.
class _SilentSocket extends TxSocket {
  _SilentSocket() : super('wss://example.test');
  final sent = <String>[];
  @override
  void connect() => onOpen();
  @override
  void send(dynamic value) => sent.add(value as String);
  @override
  void close() {}
}

/// W32 FIX4B B4: a network drop is a recoverable state, not a terminal one —
/// the V2 report keeps the call recovering (no `call_ended`) and the call
/// ends `network_lost` (RECOVERY_ON_TIMER_EXPIRE/102,
/// sdk:reconnection-timeout) only when recovery gives up.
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

  Iterable<Map> states() =>
      facts().where((f) => f['type'] == 'callState').cast<Map>();

  Iterable<Map> ended() =>
      facts().where((f) => f['type'] == 'callEndedWithCause').cast<Map>();

  /// A connected client whose stored login config is settled (the login is
  /// sent once the mock socket opens); network events may follow immediately.
  Future<TelnyxClient> connectedClient({int? reconnectionTimeout}) async {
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
          reconnectionTimeout: reconnectionTimeout,
          debug: false,
          logLevel: LogLevel.none,
        ),
      );
    await pumpEventQueue();
    return client;
  }

  Call liveCall(TelnyxClient client, String id) {
    client.gatewayState = GatewayState.reged;
    final handler = CallHandler((_) {}, null);
    final call =
        Call(client.txSocket, client, 'session', '', '', handler, () {}, false);
    handler.call = call;
    call.callId = id;
    client.calls[id] = call;
    call.callHandler.changeState(CallState.newCall);
    call.callHandler.changeState(CallState.active);
    return call;
  }

  test('a network drop keeps the call recovering without ending it', () async {
    final client = await connectedClient();
    addTearDown(client.dispose);
    final call = liveCall(client, 'recovering-call');
    await pumpEventQueue();
    expect(ended(), isEmpty);

    // Airplane mode: the active call is dropped by the client monitor.
    connectivity.add([ConnectivityResult.none]);
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();

    expect(call.callState, CallState.dropped);
    // Gap #3: like JS the reported leg stays `active` while offline;
    // `recovering` is reported only once recovery resolves.
    expect(
      states().map((f) => f['state']),
      isNot(contains('recovering')),
      reason: states().toString(),
    );
    expect(states().last['state'], 'active');
    expect(ended(), isEmpty,
        reason: 'a dropped network must not end the call immediately');
    expect(
      facts().where((f) => f['type'] == 'callEnded').toList(),
      isEmpty,
    );
  });

  test(
      'giving up at the reconnection timeout ends network_lost with '
      'RECOVERY_ON_TIMER_EXPIRE/102', () async {
    final client = await connectedClient(reconnectionTimeout: 60);
    addTearDown(client.dispose);
    final call = liveCall(client, 'give-up-call');

    connectivity.add([ConnectivityResult.none]);
    await pumpEventQueue();
    expect(call.callState, CallState.dropped);
    expect(ended(), isEmpty, reason: 'no call_ended at the drop');

    // The reconnection timer gives up well inside a 60 ms test window.
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await client.callReportV2Owner.capturedFrames();
    expect(call.callState, CallState.done);

    final end = ended().single;
    expect(end['reason'], 'network_lost');
    expect(end['cause'], 'RECOVERY_ON_TIMER_EXPIRE');
    expect(end['cause_code'], 102);
    expect(end['last_state'], 'recovering');
    expect(end['initiator'], 'sdk:reconnection-timeout');
    expect(end['answered'], isTrue);
    // Recovery resolved by giving up: active -> recovering -> hangup.
    expect(
      states().map((f) => f['state']).skipWhile((s) => s != 'active'),
      ['active', 'recovering', 'hangup', 'destroy'],
    );
  });

  test(
      'socket_closed path: a closed signaling socket keeps the call active '
      'and a recovery give-up ends it network_lost exactly once', () async {
    final client = await connectedClient(reconnectionTimeout: 60000);
    addTearDown(client.dispose);
    final call = liveCall(client, 'socket-closed-call');

    // The signaling socket dies while the OS still reports connectivity.
    client.txSocket.onClose(1006, 'abnormal closure');
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();
    expect(ended(), isEmpty, reason: 'no call_ended at socket_closed');
    expect(states().last['state'], 'active');

    // The per-call reconnect/reattach fallback gave up.
    CallRecoveryBinding(call, client).onRecoveryFailed();
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();

    expect(call.callState, CallState.dropped);
    expect(client.calls.containsKey('socket-closed-call'), isFalse);
    final end = ended().single;
    expect(end['reason'], 'network_lost');
    expect(end['cause'], 'RECOVERY_ON_TIMER_EXPIRE');
    expect(end['cause_code'], 102);
    expect(end['initiator'], 'sdk:reconnection-timeout');
    expect(end['last_state'], 'recovering');
    expect(end['answered'], isTrue);
  });

  test('ending a recovering call locally still reports network_lost', () async {
    final client = await connectedClient(reconnectionTimeout: 60000);
    addTearDown(client.dispose);
    final call = liveCall(client, 'local-hangup-during-drop');

    connectivity.add([ConnectivityResult.none]);
    await pumpEventQueue();
    expect(call.callState, CallState.dropped);

    call.endCall();
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();
    expect(ended().single['reason'], 'network_lost');
    expect(ended().single['last_state'], 'recovering');
  });
}
