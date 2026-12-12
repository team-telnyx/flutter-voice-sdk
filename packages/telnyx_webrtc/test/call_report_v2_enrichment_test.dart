import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/model/tx_ice_server.dart';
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

/// OVN-FLP-2: the JS session and call enrichment facts — `login_started`
/// announced before each login frame, `sdk_created` carrying what the
/// platform really reported, `call_started` carrying the ICE servers and the
/// raw app options, `call_ended` carrying the final-stats outcome,
/// `gateway_state` naming its source and `socket_closed` naming its
/// cleanliness.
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
        'downlink' => 145.662,
        'permissions' => const {
            'microphone_permission': 'granted',
            'camera_permission': 'denied',
          },
        'audioInputFormat' => const {'sampleRate': 48000, 'channelCount': 1},
        _ => null,
      };
    });
  });

  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  List<Map> facts() => nativeCalls
      .where((c) => c.method == 'submit')
      .expand((c) => (c.arguments as Map)['facts'] as List)
      .whereType<Map>()
      .toList();

  group('login_started', () {
    test('announced before each login frame with that frame rpc id', () async {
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
      await client.callReportV2Owner.capturedFrames();
      final announcement = nativeCalls
          .lastWhere((c) => c.method == 'nextLogin')
          .arguments as Map;
      expect(announcement['rpcId'], login['id']);
      expect(announcement['resumeSessionId'], isNull);
      // nextLogin precedes the configure* that emits login_started
      // (KMP API C3).
      final announceIndex =
          nativeCalls.lastIndexWhere((c) => c.method == 'nextLogin');
      final configureIndex =
          nativeCalls.lastIndexWhere((c) => c.method == 'configureSip');
      expect(announceIndex, greaterThanOrEqualTo(0));
      expect(configureIndex, greaterThan(announceIndex));
    });

    test('token login announced before its configure with the frame rpc id',
        () async {
      final socket = _FeedingSocket();
      final client = TelnyxClient(
        connectivityChanges: () => const Stream.empty(),
        callReportV2: const CallReportV2Options(captureOnly: true),
      )
        ..callReportV2Owner.hostEventFacts = true
        ..txSocket = socket;
      socket.callReportV2Owner = client.callReportV2Owner;
      addTearDown(client.dispose);
      client.connectWithToken(
        TokenConfig(
          sipToken: 'token-value',
          sipCallerIDName: 'caller',
          sipCallerIDNumber: '100',
          notificationToken: 'token',
          debug: false,
          logLevel: LogLevel.none,
        ),
      );
      await pumpEventQueue();
      final login = socket.sent.firstWhere((m) => m['method'] == 'login');
      await client.callReportV2Owner.capturedFrames();
      final announceIndex =
          nativeCalls.lastIndexWhere((c) => c.method == 'nextLogin');
      final configureIndex =
          nativeCalls.lastIndexWhere((c) => c.method == 'configureToken');
      final announcement = nativeCalls[announceIndex].arguments as Map;
      expect(announcement['rpcId'], login['id']);
      expect(announcement['resumeSessionId'], isNull);
      expect(configureIndex, greaterThan(announceIndex));
    });
  });

  group('call_started enrichment', () {
    test('carries the effective ICE servers and the raw app options', () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(
            captureOnly: true, sdkInstanceId: 'instance-started'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      owner.beginCall(
        'call-enriched',
        outbound: true,
        iceServersCount: 2,
        customIceServers: false,
        callerName: 'V2 Caller',
        callerNumber: '1000',
        destinationNumber: '1001',
        customHeaderNames: const ['X-test'],
        iceServers: const [
          TxIceServer(urls: ['stun:stun.telnyx.com:3478']),
          TxIceServer(
            urls: ['turn:turn.telnyx.com:3478'],
            username: 'u',
            credential: 'secret',
          ),
        ],
        rawCallOptions: const {
          'callerName': 'V2 Caller',
          'callerNumber': '1000',
          'destinationNumber': '1001',
          'mutedMicOnStart': false,
        },
      );
      await owner.capturedFrames();
      final started = facts().firstWhere((f) => f['type'] == 'callStarted');
      final fields = started['fields'] as Map;
      expect((fields['raw_call_options'] as Map)['callerName'], 'V2 Caller');
      expect((fields['raw_call_options'] as Map)['mutedMicOnStart'], isFalse);
      final extra = started['extra'] as Map;
      final servers = extra['ice_servers'] as List;
      expect(servers.first, {
        'url': 'stun:stun.telnyx.com:3478',
        'has_credential': false,
      });
      expect(servers.last, {
        'url': 'turn:turn.telnyx.com:3478',
        'has_credential': true,
      });
    });
  });

  group('call_ended enrichment', () {
    test('carries the final-stats outcome', () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(
            captureOnly: true, sdkInstanceId: 'instance-ended'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      final call = owner.beginCall('call-ended-extra',
          outbound: true, iceServersCount: 1, customIceServers: false);
      await owner.capturedFrames();
      call.beginEnd();
      call.ended(
        reason: 'local_hangup',
        lastState: CallState.active,
        answered: true,
        durationMs: 6400,
        extra: const {'final_stats': true, 'stats_failures': 2},
      );
      await owner.capturedFrames();
      final ended = facts().lastWhere((f) => f['type'] == 'callEndedWithCause');
      expect(ended['extra'], {'final_stats': true, 'stats_failures': 2});
    });
  });

  group('session enrichment', () {
    test('gateway_state names its observation source', () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(
            captureOnly: true, sdkInstanceId: 'instance-gateway'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      owner.gateway('REGED', source: 'result');
      await owner.capturedFrames();
      final fact = facts().firstWhere((f) => f['type'] == 'gateway');
      expect(fact['extra'], {'source': 'result'});
    });

    test('socket_closed names its cleanliness', () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(
            captureOnly: true, sdkInstanceId: 'instance-closed'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      owner.socketClosed(code: 1000);
      owner.socketClosed(code: 1006);
      owner.socketClosed();
      await owner.capturedFrames();
      final closes = facts().where((f) => f['type'] == 'socketClosed').toList();
      expect(closes[0]['extra'], {'was_clean': true});
      expect(closes[1]['extra'], {'was_clean': false});
      expect(closes[2]['extra'], {'was_clean': false});
    });

    test('network_changed carries the platform downstream estimate', () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(
            captureOnly: true, sdkInstanceId: 'instance-downlink'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      owner.networkChanged(networkType: 'wifi', online: true, initial: true);
      await pumpEventQueue();
      await pumpEventQueue();
      await owner.capturedFrames();
      final fact = facts().firstWhere((f) => f['type'] == 'networkChanged');
      expect(fact['downlink_mbps'], 145.662);
    });

    test('sdk_created carries what the platform reported', () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(sdkInstanceId: 'instance-sdk-created'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      await owner.sdkCreatedEnrichmentForTest;
      owner.configureSip('user', 'pass');
      await owner.capturedFrames();
      final created = facts().firstWhere((f) => f['type'] == 'sdkCreated');
      final extra = created['extra'] as Map;
      expect(extra['microphone_permission'], 'granted');
      expect(extra['camera_permission'], 'denied');
    });

    test('the audio device module recording format is read once', () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(sdkInstanceId: 'instance-audio-format'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      await owner.sdkCreatedEnrichmentForTest;
      expect(owner.audioInputFormat, {'sampleRate': 48000, 'channelCount': 1});
      expect(
        nativeCalls.where((c) => c.method == 'audioInputFormat'),
        hasLength(1),
      );
    });
  });
}
