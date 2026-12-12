import 'dart:async';
import 'dart:io';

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
import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

/// Opens synchronously on the first connect, then counts the offline
/// recovery attempts, each failing like a real attempt without a network.
class _CountingSocket extends TxSocket {
  _CountingSocket() : super('wss://example.test');
  int connects = 0;
  @override
  void connect() {
    if (++connects == 1) {
      onOpen();
      return;
    }
    final close = onClose;
    Timer.run(() => close(500, 'offline'));
  }

  @override
  void send(dynamic value) {}
  @override
  void close() {}
}

/// Gap #2: a signaling socket that never opened is reported like JS
/// `socketEnded` without `openedAt` — `socket_failed` (attempt, will_retry,
/// close_code 1006, SocketError/45001, extra.elapsed_ms/online/was_clean),
/// never `socket_closed` — and while offline with a live call the client
/// keeps making connect attempts with the JS `reconnectDelay` backoff.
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

  /// Connects [socket] to a closed local port: the attempt fails before the
  /// WebSocket opens.
  Future<void> failedAttempt(TxSocket socket) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = server.port;
    await server.close();
    final closed = Completer<void>();
    socket
      ..hostAddress = 'ws://127.0.0.1:$port'
      ..onOpen = () {}
      ..onMessage = (_) {}
      ..onClose = (_, __) {
        if (!closed.isCompleted) closed.complete();
      }
      ..connect();
    await closed.future.timeout(const Duration(seconds: 10));
  }

  group('socket_failed for a socket that never opened', () {
    late CallReportV2Owner owner;
    setUp(() {
      owner = CallReportV2Owner(
        'fixture',
        const CallReportV2Options(captureOnly: true),
      );
    });
    tearDown(() async {
      owner.shutdown();
      await owner.capturedFrames();
    });

    test('reports socket_failed (JS shape), never socket_closed', () async {
      final socket = TxSocket('ws://unused')
        ..callReportV2Owner = owner
        ..onlineNow = (() => false)
        ..socketFailureWillRetry = (() => true);
      await failedAttempt(socket);
      await failedAttempt(socket);
      await owner.capturedFrames();

      expect(facts().where((f) => f['type'] == 'socketClosed'), isEmpty);
      final failed = facts().where((f) => f['type'] == 'socketFailed').toList();
      expect(failed, hasLength(2));
      expect(failed.map((f) => f['attempt']), [1, 2]);
      final first = failed.first;
      expect(first['will_retry'], isTrue);
      expect(first['close_code'], 1006);
      expect(first['error'], {
        'name': 'SocketError',
        'message': 'WebSocket closed before the connection was established',
        'code': '45001',
      });
      final extra = first['extra'] as Map;
      expect(extra['was_clean'], isFalse);
      expect(extra['online'], isFalse);
      expect(extra['elapsed_ms'], isA<int>());
    });

    test('a bridge without host events keeps the legacy socket_closed',
        () async {
      owner.hostEventFacts = false;
      final socket = TxSocket('ws://unused')..callReportV2Owner = owner;
      await failedAttempt(socket);
      await owner.capturedFrames();
      expect(facts().where((f) => f['type'] == 'socketFailed'), isEmpty);
      final closed = facts().singleWhere((f) => f['type'] == 'socketClosed');
      expect(closed['failed'], isTrue);
      expect(closed['code'], 500);
    });
  });

  test('the offline retry backoff follows JS BaseSession.reconnectDelay', () {
    expect(
      [for (var a = 1; a <= 7; a++) TelnyxClient.offlineReconnectDelay(a, 0.5)],
      const [
        Duration(seconds: 1),
        Duration(seconds: 2),
        Duration(seconds: 4),
        Duration(seconds: 8),
        Duration(seconds: 16),
        Duration(seconds: 30),
        Duration(seconds: 30),
      ],
    );
    expect(
      TelnyxClient.offlineReconnectDelay(1, 0),
      const Duration(milliseconds: 750),
    );
    expect(
      TelnyxClient.offlineReconnectDelay(6, 0.999999).inMilliseconds,
      inInclusiveRange(37499, 37500),
    );
  });

  group('offline recovery loop', () {
    late StreamController<List<ConnectivityResult>> connectivity;
    late TelnyxClient client;
    late _CountingSocket socket;
    late Call call;

    setUp(() async {
      connectivity = StreamController<List<ConnectivityResult>>.broadcast();
      socket = _CountingSocket();
      client = TelnyxClient(connectivityChanges: () => connectivity.stream)
        ..txSocket = socket
        ..offlineReconnectDelayFor = ((_) => const Duration(milliseconds: 5))
        ..connectWithCredential(
          CredentialConfig(
            sipUser: 'user',
            sipPassword: 'pass',
            sipCallerIDName: 'caller',
            sipCallerIDNumber: '100',
            autoReconnect: true,
            reconnectionTimeout: 300,
            debug: false,
            logLevel: LogLevel.none,
          ),
        );
      await pumpEventQueue();
      client.gatewayState = GatewayState.reged;
      final handler = CallHandler((_) {}, null);
      call = Call(socket, client, 'session', '', '', handler, () {}, false);
      handler.call = call;
      call.callId = 'offline-call';
      client.calls['offline-call'] = call;
      call.callHandler.changeState(CallState.newCall);
      call.callHandler.changeState(CallState.active);
      connectivity.add([ConnectivityResult.wifi]);
      await pumpEventQueue();
    });

    tearDown(() async {
      client.dispose();
      await connectivity.close();
    });

    test('keeps making connect attempts while offline, stops when online',
        () async {
      final before = socket.connects;
      connectivity.add([ConnectivityResult.none]);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final offline = socket.connects - before;
      expect(
        offline,
        greaterThanOrEqualTo(2),
        reason: 'JS keeps retrying the socket while offline',
      );

      connectivity.add([ConnectivityResult.wifi]);
      await pumpEventQueue();
      final atOnline = socket.connects;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      // Only the normal network-back reconnect may follow (after its own
      // 1 s delay), never another offline attempt.
      expect(socket.connects, atOnline);
    });

    test('the reconnection timeout still gives up while the loop runs',
        () async {
      connectivity.add([ConnectivityResult.none]);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await client.callReportV2Owner.capturedFrames();
      expect(call.callState, CallState.done);
      final ended =
          facts().singleWhere((f) => f['type'] == 'callEndedWithCause');
      expect(ended['reason'], 'network_lost');
      expect(ended['cause_code'], 102);
      final attempts = socket.connects;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(socket.connects, attempts, reason: 'the loop stops at give-up');
    });
  });
}
