import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telnyx_kmp/telnyx_kmp.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('call-report-v2-facts-test');
  final submissions = <MethodCall>[];
  setUp(() {
    submissions.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'submit') submissions.add(call);
      return switch (call.method) {
        'configure' => 'native-session',
        'beginCall' => 'opaque-call-lease',
        'capturedFrames' => <String>[],
        _ => null
      };
    });
  });
  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  Future<Map<String, Object?>> submitOne(TelnyxV2Fact fact) async {
    final client = await TelnyxV2Client.configure(
      nativeClientKey: 'facts-test',
      sdkInstanceId: 'instance',
      sdkVersion: 'test',
      osVersion: 'synthetic',
      captureOnly: true,
      channel: channel,
    );
    await client.submit([fact]);
    final args = submissions.last.arguments as Map;
    final facts = args['facts'] as List;
    expect(facts, hasLength(1));
    return Map<String, Object?>.from(facts.single as Map);
  }

  group('callEndedWithCause', () {
    test('carries cause, codes and initiator as snake_case fields', () async {
      final value = await submitOne(TelnyxV2Fact.callEndedWithCause(
        'handle-1',
        reason: 'remote_hangup',
        lastState: 'active',
        answered: true,
        durationMs: 42000.5,
        cause: 'USER_BUSY',
        causeCode: 17,
        sipCode: 486,
        sipReason: 'Busy Here',
        initiator: 'remote:sip:cause',
      ));
      expect(value['type'], 'callEndedWithCause');
      expect(value['call_handle'], 'handle-1');
      expect(value['reason'], 'remote_hangup');
      expect(value['last_state'], 'active');
      expect(value['answered'], isTrue);
      expect(value['duration_ms'], 42000.5);
      expect(value['cause'], 'USER_BUSY');
      expect(value['cause_code'], 17);
      expect(value['sip_code'], 486);
      expect(value['sip_reason'], 'Busy Here');
      expect(value['initiator'], 'remote:sip:cause');
      expect(DateTime.parse(value['timestamp'] as String).isUtc, isTrue);
    });

    test('omits unset optional cause fields and empty initiator', () async {
      final value = await submitOne(TelnyxV2Fact.callEndedWithCause(
        'handle-2',
        reason: 'local_hangup',
        lastState: 'hangup',
        answered: false,
        durationMs: 0,
        initiator: '',
      ));
      expect(value.containsKey('cause'), isFalse);
      expect(value.containsKey('cause_code'), isFalse);
      expect(value.containsKey('sip_code'), isFalse);
      expect(value.containsKey('sip_reason'), isFalse);
      expect(value.containsKey('initiator'), isFalse);
    });

    test('rejects out-of-range codes and negative durations', () {
      expect(
        () => TelnyxV2Fact.callEndedWithCause(
          'h',
          reason: 'failed',
          lastState: 'hangup',
          answered: false,
          durationMs: 0,
          causeCode: 70000,
        ),
        throwsArgumentError,
      );
      expect(
        () => TelnyxV2Fact.callEndedWithCause(
          'h',
          reason: 'failed',
          lastState: 'hangup',
          answered: false,
          durationMs: 0,
          sipCode: 99999,
        ),
        throwsArgumentError,
      );
      expect(
        () => TelnyxV2Fact.callEndedWithCause(
          'h',
          reason: 'failed',
          lastState: 'hangup',
          answered: false,
          durationMs: -1,
        ),
        throwsArgumentError,
      );
    });
  });

  group('callStarted numbers', () {
    test('carries caller, destination, codecs and header names only', () async {
      final value = await submitOne(TelnyxV2Fact.callStarted(
        'handle-3',
        outbound: true,
        trickleIce: false,
        forceRelay: false,
        isReattach: false,
        iceServersCount: 5,
        customIceServers: false,
        callerNumber: '+15551234567',
        callerName: 'Alice',
        destinationNumber: '+15559999999',
        preferredCodecs: ['opus', 'PCMU'],
        customHeaderNames: ['X-Custom-A', 'X-Custom-B'],
      ));
      expect(value['type'], 'callStarted');
      expect(value['callHandle'], 'handle-3');
      expect(value['caller_number'], '+15551234567');
      expect(value['caller_name'], 'Alice');
      expect(value['destination_number'], '+15559999999');
      expect(value['preferred_codecs'], ['opus', 'PCMU']);
      expect(value['custom_header_names'], ['X-Custom-A', 'X-Custom-B']);
      expect(value.containsKey('secret_value'), isFalse);
    });

    test('omits unset numbers and empty lists', () async {
      final value = await submitOne(TelnyxV2Fact.callStarted(
        'handle-4',
        outbound: false,
        trickleIce: true,
        forceRelay: true,
        isReattach: false,
        iceServersCount: 0,
        customIceServers: true,
      ));
      expect(value.containsKey('caller_number'), isFalse);
      expect(value.containsKey('caller_name'), isFalse);
      expect(value.containsKey('destination_number'), isFalse);
      expect(value.containsKey('preferred_codecs'), isFalse);
      expect(value.containsKey('custom_header_names'), isFalse);
    });

    test('rejects oversized entries and empty strings', () {
      expect(
        () => TelnyxV2Fact.callStarted(
          'h',
          outbound: true,
          trickleIce: false,
          forceRelay: false,
          isReattach: false,
          iceServersCount: 0,
          customIceServers: false,
          callerNumber: 'x' * 1025,
        ),
        throwsArgumentError,
      );
      expect(
        () => TelnyxV2Fact.callStarted(
          'h',
          outbound: true,
          trickleIce: false,
          forceRelay: false,
          isReattach: false,
          iceServersCount: 0,
          customIceServers: false,
          preferredCodecs: List.filled(65, 'opus'),
        ),
        throwsArgumentError,
      );
    });
  });

  group('callWarning', () {
    test('carries code, metric, value and threshold', () async {
      final value = await submitOne(TelnyxV2Fact.callWarning(
        'handle-5',
        code: 31001,
        name: 'HIGH_RTT',
        metric: 'rtt_s',
        value: 0.53,
        threshold: 0.4,
        message: 'RTT above threshold',
      ));
      expect(value['type'], 'callWarning');
      expect(value['call_handle'], 'handle-5');
      expect(value['code'], 31001);
      expect(value['name'], 'HIGH_RTT');
      expect(value['metric'], 'rtt_s');
      expect(value['value'], 0.53);
      expect(value['threshold'], 0.4);
      expect(value['message'], 'RTT above threshold');
    });

    test('omits unset metric fields', () async {
      final value = await submitOne(TelnyxV2Fact.callWarning('h', code: 33008));
      expect(value.containsKey('name'), isFalse);
      expect(value.containsKey('metric'), isFalse);
      expect(value.containsKey('value'), isFalse);
      expect(value.containsKey('threshold'), isFalse);
      expect(value.containsKey('message'), isFalse);
    });

    test('rejects non-finite values and oversized fields', () {
      expect(
        () => TelnyxV2Fact.callWarning('h',
            code: 31001, value: double.negativeInfinity),
        throwsArgumentError,
      );
      expect(
        () => TelnyxV2Fact.callWarning('h', code: 31001, metric: 'm' * 257),
        throwsArgumentError,
      );
      expect(
        () => TelnyxV2Fact.callWarning('h', code: 31001, message: 'x' * 4097),
        throwsArgumentError,
      );
    });
  });

  group('iceCandidate', () {
    test('carries the candidate line and local-only fields', () async {
      final value = await submitOne(TelnyxV2Fact.iceCandidate(
        'handle-6',
        candidateLine:
            'candidate:842163049 1 udp 1677729535 192.0.2.1 43434 typ srflx raddr 0.0.0.0 rport 0 generation 0',
        side: 'local',
        url: 'stun:stun.telnyx.com:3478',
        signaled: true,
        sinceGatheringStartedMs: 1234.5,
        sdpMid: '0',
        sdpMLineIndex: 0,
        iceGatheringState: 'gathering',
      ));
      expect(value['type'], 'iceCandidate');
      expect(value['call_handle'], 'handle-6');
      expect(value['candidate_line'], contains('typ srflx'));
      expect(value['side'], 'local');
      expect(value['url'], 'stun:stun.telnyx.com:3478');
      expect(value['signaled'], isTrue);
      expect(value['since_gathering_started_ms'], 1234.5);
      expect(value['sdp_mid'], '0');
      expect(value['sdp_m_line_index'], 0);
      expect(value['ice_gathering_state'], 'gathering');
    });

    test('rejects unknown sides and malformed payloads', () {
      expect(
        () => TelnyxV2Fact.iceCandidate(
          'h',
          candidateLine: 'candidate:1 1 udp 100 127.0.0.1 5000 typ host',
          side: 'peer',
        ),
        throwsArgumentError,
      );
      expect(
        () => TelnyxV2Fact.iceCandidate('h', candidateLine: '', side: 'local'),
        throwsArgumentError,
      );
    });
  });

  group('mediaSnapshot', () {
    test('encodes the contract-shaped payload as JSON', () async {
      final value = await submitOne(TelnyxV2Fact.mediaSnapshot('handle-7', {
        'changed': ['initial'],
        'sending': true,
      }));
      expect(value['type'], 'mediaSnapshot');
      expect(value['call_handle'], 'handle-7');
      final decoded =
          jsonDecode(value['payload'] as String) as Map<String, Object?>;
      expect(decoded['changed'], ['initial']);
      expect(decoded['sending'], isTrue);
    });

    test('rejects empty payloads and empty changed lists', () {
      expect(
        () => TelnyxV2Fact.mediaSnapshot('h', <String, Object?>{}),
        throwsArgumentError,
      );
      expect(
        () => TelnyxV2Fact.mediaSnapshot(
            'h', <String, Object?>{'changed': <String>[]}),
        throwsArgumentError,
      );
    });
  });

  group('error', () {
    test('carries coded error fields with serialized details', () async {
      final value = await submitOne(TelnyxV2Fact.error(
        'handle-8',
        name: 'PEER_CONNECTION_FAILED',
        message: 'the peer connection failed',
        code: '44004',
        isFatal: true,
        details: {'attempt': 2},
      ));
      expect(value['type'], 'error');
      expect(value['call_handle'], 'handle-8');
      expect(value['name'], 'PEER_CONNECTION_FAILED');
      expect(value['message'], 'the peer connection failed');
      expect(value['code'], '44004');
      expect(value['is_fatal'], isTrue);
      expect(jsonDecode(value['details'] as String), {'attempt': 2});
    });

    test('defaults is_fatal to false and omits unset fields', () async {
      final value = await submitOne(TelnyxV2Fact.error('h', message: 'boom'));
      expect(value['is_fatal'], isFalse);
      expect(value.containsKey('name'), isFalse);
      expect(value.containsKey('code'), isFalse);
      expect(value.containsKey('details'), isFalse);
    });
  });

  group('logEntry', () {
    test('carries level and message with the wire vocabulary', () async {
      final value =
          await submitOne(TelnyxV2Fact.logEntry('warn', 'something degraded'));
      expect(value['type'], 'logEntry');
      expect(value['level'], 'warn');
      expect(value['message'], 'something degraded');
    });

    test('rejects oversized messages', () {
      expect(() => TelnyxV2Fact.logEntry('info', 'x' * (16 * 1024 + 1)),
          throwsArgumentError);
    });
  });

  group('networkChanged', () {
    test('carries the observed network facts', () async {
      final value = await submitOne(TelnyxV2Fact.networkChanged(
        networkType: 'wifi',
        online: true,
        initial: true,
        effectiveType: '4g',
        downlinkMbps: 24.5,
        trigger: 'connectivity_change',
        connectionType: 'wifi',
      ));
      expect(value['type'], 'networkChanged');
      expect(value['network_type'], 'wifi');
      expect(value['online'], isTrue);
      expect(value['initial'], isTrue);
      expect(value['effective_type'], '4g');
      expect(value['downlink_mbps'], 24.5);
      expect(value['trigger'], 'connectivity_change');
      expect(value['connection_type'], 'wifi');
    });

    test('rejects unknown effective types', () {
      expect(
        () => TelnyxV2Fact.networkChanged(
            networkType: 'wifi', online: true, effectiveType: '6g'),
        throwsArgumentError,
      );
    });
  });

  group('withPayload', () {
    test('adds fields and extra to any fact and drops empty maps', () async {
      final enriched = await submitOne(TelnyxV2Fact.callEndedWithCause(
        'handle-fields',
        reason: 'remote_hangup',
        lastState: 'active',
        answered: true,
        durationMs: 10,
      ).withPayload(fields: {
        'dtls_state': 'connected',
      }, extra: {
        'final_stats': true,
      }));
      expect(enriched['fields'], {'dtls_state': 'connected'});
      expect(enriched['extra'], {'final_stats': true});
      final plain = await submitOne(
          TelnyxV2Fact.callState('handle-fields2', V2CallState.active));
      expect(plain.containsKey('fields'), isFalse);
      expect(plain.containsKey('extra'), isFalse);
    });

    test('empty maps stay absent', () async {
      final value = await submitOne(
          TelnyxV2Fact.clientReady().withPayload(fields: {}, extra: {}));
      expect(value.containsKey('fields'), isFalse);
      expect(value.containsKey('extra'), isFalse);
    });
  });

  group('callIdentifiers', () {
    test('carries the signaling identifiers that were reported', () async {
      final value = await submitOne(TelnyxV2Fact.callIdentifiers(
        'handle-ids',
        telnyxLegId: 'leg-1',
        telnyxSessionId: 'session-1',
        sipCallId: 'sip-1',
      ));
      expect(value['type'], 'callIdentifiers');
      expect(value['call_handle'], 'handle-ids');
      expect(value['telnyx_leg_id'], 'leg-1');
      expect(value['telnyx_session_id'], 'session-1');
      expect(value['sip_call_id'], 'sip-1');
    });

    test('omits unknown identifiers', () async {
      final value =
          await submitOne(TelnyxV2Fact.callIdentifiers('handle-ids2'));
      expect(value.containsKey('telnyx_leg_id'), isFalse);
      expect(value.containsKey('telnyx_session_id'), isFalse);
      expect(value.containsKey('sip_call_id'), isFalse);
    });
  });

  group('peerStates', () {
    test('carries the observed JS state names', () async {
      final value = await submitOne(TelnyxV2Fact.peerStates(
        'handle-peer',
        signalingState: 'stable',
        iceConnectionState: 'connected',
        iceGatheringState: 'complete',
        connectionState: 'connecting',
      ));
      expect(value['type'], 'peerStates');
      expect(value['call_handle'], 'handle-peer');
      expect(value['signaling_state'], 'stable');
      expect(value['ice_connection_state'], 'connected');
      expect(value['ice_gathering_state'], 'complete');
      expect(value['connection_state'], 'connecting');
    });

    test('omits unreported states', () async {
      final value = await submitOne(
          TelnyxV2Fact.peerStates('handle-peer2', connectionState: 'new'));
      expect(value.containsKey('signaling_state'), isFalse);
      expect(value.containsKey('ice_connection_state'), isFalse);
      expect(value.containsKey('ice_gathering_state'), isFalse);
      expect(value['connection_state'], 'new');
    });
  });

  group('nextLogin', () {
    test('announces the login frame with the resume session and rpc id',
        () async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'configure' => 'native-session',
          _ => null,
        };
      });
      addTearDown(() => TestDefaultBinaryMessengerBinding
          .instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null));
      final client = await TelnyxV2Client.configure(
        nativeClientKey: 'facts-test-login',
        sdkInstanceId: 'instance',
        sdkVersion: 'test',
        osVersion: 'synthetic',
        captureOnly: true,
        channel: channel,
      );
      await client.nextLogin('server-session-1', 'rpc-1');
      final call = calls.lastWhere((c) => c.method == 'nextLogin');
      expect(call.arguments['resumeSessionId'], 'server-session-1');
      expect(call.arguments['rpcId'], 'rpc-1');
    });
  });
}
