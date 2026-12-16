import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/tx_ice_server.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';
import 'package:telnyx_webrtc/utils/v2_session_timeline.dart';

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

/// OVN-FLP-1: the JS session events the KMP 0.2.10 bridge never synthesizes
/// (sdk_creation_started, session_timings, gateway_check_*) leave as strict
/// host events, like React Native #187 (OVN-RNP-1 edae023/c287630).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final nativeCalls = <MethodCall>[];

  group('V2SessionTimeline', () {
    test('one session_timings per connect chain, closed at client_ready', () {
      var now = 1000;
      final events = <(String, Map<String, Object?>)>[];
      final timeline = V2SessionTimeline(
        (e, p) => events.add((e, p)),
        now: () => now,
        creationStartedAt: 900,
      )..created();
      now = 1100;
      timeline
        ..connectCalled()
        ..socketStarting();
      now = 1150;
      timeline.socketOpened();
      now = 1160;
      timeline.frame({'id': 'l1', 'method': 'login'}, outbound: true);
      now = 1260;
      timeline.frame(
        {
          'id': 'l1',
          'result': {'message': 'logged in', 'sessid': 's'},
        },
        outbound: false,
      );
      now = 1300;
      timeline.clientReady();

      expect(events.single.$1, 'session_timings');
      expect(events.single.$2, {
        'is_reconnect': false,
        'time_to_ready_ms': 400,
        'connect_to_ready_ms': 200,
        'app_wait_ms': 100,
        'socket_connect_ms': 50,
        'login_ms': 100,
        'login_to_ready_ms': 40,
        'socket_attempts': 1,
        'login_attempts': 1,
      });

      // The next chain is a reconnect.
      timeline
        ..socketStarting()
        ..clientReady();
      expect(events.last.$2['is_reconnect'], isTrue);
      expect(events.last.$2.containsKey('app_wait_ms'), isFalse);
    });

    test('gateway checks are numbered per login and matched by rpc id', () {
      var now = 0;
      final events = <(String, Map<String, Object?>)>[];
      final timeline =
          V2SessionTimeline((e, p) => events.add((e, p)), now: () => now);
      timeline.frame(
        {'id': 'g1', 'method': 'telnyx_rtc.gatewayState'},
        outbound: true,
      );
      now = 25;
      timeline.frame(
        {
          'id': 'g1',
          'result': {
            'params': {'state': 'REGED', 'dc': 'at1-prod', 'region': 'us-east'},
          },
        },
        outbound: false,
      );
      timeline
        ..frame({'id': 'g2', 'method': 'telnyx_rtc.gatewayState'},
            outbound: true)
        ..frame(
          {
            'id': 'g2',
            'error': {'code': -32000, 'message': 'boom'},
          },
          outbound: false,
        );

      expect(events.map((e) => e.$1), [
        'gateway_check_started',
        'gateway_check_succeeded',
        'gateway_check_started',
        'gateway_check_failed',
      ]);
      expect(events[0].$2, {
        'check_number': 1,
        'extra': {'rpc_id': 'g1'},
      });
      expect(events[1].$2['state'], 'REGED');
      expect(events[1].$2['raw_state'], 'REGED');
      expect(events[1].$2['response_time_ms'], 25);
      expect((events[1].$2['extra'] as Map)['server_result'], {
        'state': 'REGED',
        'dc': 'at1-prod',
        'region': 'us-east',
      });
      expect(events[2].$2['check_number'], 2);
      expect((events[3].$2['error'] as Map)['code'], '-32000');
    });

    test('raw client options redact secrets and the push token', () {
      final raw = v2RawClientOptions(
        v2ClientOptionsOf(
          CredentialConfig(
            sipUser: 'user',
            sipPassword: 'secret-pass',
            sipCallerIDName: 'n',
            sipCallerIDNumber: '1',
            notificationToken: 'push-token',
            debug: false,
            logLevel: LogLevel.info,
            iceServers: const [
              TxIceServer(
                urls: ['turn:u:p@turn.example:3478'],
                username: 'u',
                credential: 'c',
              ),
            ],
          ),
        ),
      );
      final text = jsonEncode(raw);
      expect(text, isNot(contains('secret-pass')));
      expect(text, isNot(contains('push-token')));
      expect(text, isNot(contains('"c"')));
      expect(raw['sipPassword'], '[REDACTED]');
      expect(raw['notificationToken'], '[REDACTED]');
      expect(raw['sipUser'], 'user');
    });
  });

  group('owner wiring', () {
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

    test(
        'connect reports sdk_creation_started before sdk_created, then '
        'gateway checks and session_timings', () async {
      final socket = _FeedingSocket();
      final client = TelnyxClient(
        connectivityChanges: () => const Stream.empty(),
        callReportV2: const CallReportV2Options(captureOnly: true),
      )
        ..callReportV2Owner.hostEventFacts = true
        ..txSocket = socket;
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
      client.callReportV2Owner.clientReady();
      await pumpEventQueue();
      await client.callReportV2Owner.capturedFrames();

      final all = facts();
      final types = [
        for (final f in all) f['type'] == 'hostEvent' ? f['event'] : f['type'],
      ];
      expect(
        types.indexOf('sdk_creation_started'),
        lessThan(types.indexOf('sdkCreated')),
      );
      final started =
          all.firstWhere((f) => f['event'] == 'sdk_creation_started');
      final payload = jsonDecode(started['payload'] as String) as Map;
      expect((payload['options'] as Map)['login_type'], 'sip_credentials');
      expect((payload['options'] as Map)['push_provider'], 'fcm');
      expect(started['payload'], isNot(contains('"pass"')));
      expect(types, contains('session_timings'));
      final timings = jsonDecode(
        all.firstWhere((f) => f['event'] == 'session_timings')['payload']
            as String,
      ) as Map;
      expect(timings['login_attempts'], 1);
      expect(timings['is_reconnect'], isFalse);
    });

    test('no host events where the bridge cannot map them (iOS)', () async {
      final client = TelnyxClient(
        connectivityChanges: () => const Stream.empty(),
        callReportV2: const CallReportV2Options(captureOnly: true),
      )
        ..callReportV2Owner.hostEventFacts = false
        ..txSocket = _FeedingSocket();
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
      client.callReportV2Owner.clientReady();
      await pumpEventQueue();
      expect(facts().where((f) => f['type'] == 'hostEvent'), isEmpty);
    });
  });

  group('session events stamped during a call', () {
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

    List<Map> submitFacts() => nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .whereType<Map>()
        .toList();

    Map hostEvent(String event) => submitFacts()
        .where((f) => f['type'] == 'hostEvent' && f['event'] == event)
        .single;

    void connectChain(CallReportV2Owner owner) {
      owner.connectCalled();
      owner.signalingFrame(
          jsonEncode({'id': 'g1', 'method': 'telnyx_rtc.gatewayState'}),
          outbound: true);
      owner.signalingFrame(
          jsonEncode({
            'id': 'g1',
            'result': {
              'params': {'state': 'REGED'},
            },
          }),
          outbound: false);
      owner.clientReady();
    }

    test(
        'gateway checks, session_timings and socket_failed carry the live call handle',
        () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(
            captureOnly: true, sdkInstanceId: 'instance-stamped'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      owner.beginCall(
        'live-call',
        outbound: true,
        iceServersCount: 1,
        customIceServers: false,
      );
      connectChain(owner);
      owner.socketFailed(
        attempt: 1,
        willRetry: true,
        online: true,
        elapsedMs: 5,
      );
      await owner.capturedFrames();

      expect(hostEvent('gateway_check_started')['call_handle'],
          'native-call-lease');
      expect(hostEvent('gateway_check_succeeded')['call_handle'],
          'native-call-lease');
      expect(hostEvent('session_timings')['call_handle'], 'native-call-lease');
      final failed =
          submitFacts().firstWhere((f) => f['type'] == 'socketFailed');
      expect(failed['call_handle'], 'native-call-lease');
    });

    test('with no live call the session events stay session-wide', () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(
            captureOnly: true, sdkInstanceId: 'instance-session-wide'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      connectChain(owner);
      owner.socketFailed(
        attempt: 1,
        willRetry: true,
        online: true,
        elapsedMs: 5,
      );
      await owner.capturedFrames();

      for (final event in [
        'gateway_check_started',
        'gateway_check_succeeded',
        'session_timings'
      ]) {
        expect(hostEvent(event).containsKey('call_handle'), isFalse);
      }
      final failed =
          submitFacts().firstWhere((f) => f['type'] == 'socketFailed');
      expect(failed.containsKey('call_handle'), isFalse);
    });
  });
}
