import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/model/tx_ice_server.dart';
import 'package:telnyx_webrtc/peer/peer.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final nativeCalls = <MethodCall>[];
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    nativeCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      return switch (call.method) {
        'configure' => 'native-owner',
        'beginCall' => 'native-call-lease',
        'capturedFrames' => <String>[],
        _ => null
      };
    });
  });
  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  group('CallReportV2MediaTracker', () {
    test('the first snapshot waits for sending and carries initial', () {
      final tracker = CallReportV2MediaTracker();
      // Rule 2: no device-only initial record — a snapshot without `sending`
      // must be withheld.
      expect(
        tracker.next(const {'sending': null, 'dtls_state': 'connected'}),
        isEmpty,
      );
      final initial = tracker.next(const {'sending': true});
      expect(initial, hasLength(1));
      expect(initial.single['changed'], ['initial']);
      expect(initial.single['sending'], isTrue);
      // The audio-area facts ride the initial record when observed.
      final withAudio = CallReportV2MediaTracker().next(const {
        'sending': true,
        'direction': 'sendrecv',
        'input_settings': {'sample_rate': 48000.0},
        'requested_direction': 'sendrecv',
      });
      expect(withAudio.single['direction'], 'sendrecv');
      expect((withAudio.single['extra'] as Map)['requested_direction'],
          'sendrecv');
    });

    test('rebuilt but equal objects are not a change', () {
      // Every stats sample rebuilds its maps and lists; only a real value
      // change reopens a group.
      Map<String, Object?> observed(double sampleRate) => {
            'sending': true,
            'input_settings': {'sample_rate': sampleRate},
            'remote_track': {'enabled': true, 'ready_state': 'live'},
            'codec_in': {'mime_type': 'audio/opus', 'clock_rate': 48000.0},
            'local_candidate': {'type': 'host', 'protocol': 'udp'},
            'remote_candidate': {'type': 'srflx', 'protocol': 'udp'},
            'send_parameters': {
              'codecs': [
                {'mime_type': 'audio/opus', 'payload_type': 111.0},
              ],
            },
          };
      final tracker = CallReportV2MediaTracker();
      // `initial` carries the audio area; the codec and pair groups observed
      // in the same sample are their own first records, not swallowed.
      final first = tracker.next(observed(48000));
      expect([
        for (final r in first) r['changed']
      ], [
        ['initial'],
        ['codec'],
        ['candidate_pair'],
      ]);
      expect(first.first.containsKey('codec_in'), isFalse);
      expect(tracker.next(observed(48000)), isEmpty);
      expect(tracker.next(observed(48000)), isEmpty);
      final changed = tracker.next(observed(16000));
      expect(changed, hasLength(1));
      expect(changed.single['changed'], ['sending']);
    });

    test('an oversized codec record keeps its other extras', () {
      final big = List.generate(
        400,
        (i) => {'uri': 'urn:ietf:params:rtp-hdrext:$i', 'id': i.toDouble()},
      );
      final payload = <String, Object?>{
        'changed': ['codec'],
        'codec_out': {'mime_type': 'audio/opus'},
        'extra': {
          'mid': '0',
          'ssrc_out': 1234.0,
          'send_parameters': {'header_extensions': big},
        },
      };
      expect(v2MediaSnapshotSize(payload), greaterThan(16 * 1024));
      final bounded = v2BoundedMediaSnapshot(payload)!;
      expect(v2MediaSnapshotSize(bounded), lessThanOrEqualTo(16 * 1024));
      expect(bounded['extra'], {'mid': '0', 'ssrc_out': 1234.0});
      expect(bounded['codec_out'], {'mime_type': 'audio/opus'});
      final small = <String, Object?>{
        'changed': ['codec'],
        'extra': {'mid': '0'},
      };
      expect(identical(v2BoundedMediaSnapshot(small), small), isTrue);
      // A platform object that is not JSON-shaped is skipped, never thrown
      // (it would cost every other group of the stats sample).
      expect(
        v2BoundedMediaSnapshot({
          'changed': ['codec'],
          'extra': {'send_parameters': RTCRtpParameters()},
        }),
        isNull,
      );
    });

    test('media-interrupting ICE states log at warn level', () {
      // KMP files warn-level lines under the `warning` category, like the
      // native ICE disconnected warning.
      expect(
        peerIceWarning(RTCIceConnectionState.RTCIceConnectionStateDisconnected),
        contains('ICE connection disconnected'),
      );
      expect(
        peerIceWarning(RTCIceConnectionState.RTCIceConnectionStateFailed),
        contains('ICE connection failed'),
      );
      for (final state in [
        RTCIceConnectionState.RTCIceConnectionStateNew,
        RTCIceConnectionState.RTCIceConnectionStateChecking,
        RTCIceConnectionState.RTCIceConnectionStateConnected,
        RTCIceConnectionState.RTCIceConnectionStateCompleted,
        RTCIceConnectionState.RTCIceConnectionStateClosed,
      ]) {
        expect(peerIceWarning(state), isNull);
      }
    });

    test('a pair-state flip on the same pair is no pair record', () {
      Map<String, Object?> observed(String pairState, {String remote = 'r1'}) =>
          {
            'sending': true,
            'pair_id': 'pair-$remote',
            'local_candidate': {'type': 'host', 'foundation': 'l1'},
            'remote_candidate': {'type': 'srflx', 'foundation': remote},
            'pair_state': pairState,
            'pair_nominated': true,
          };
      final tracker = CallReportV2MediaTracker();
      final first = tracker.next(observed('succeeded'));
      expect(first.last['changed'], ['candidate_pair']);
      expect(tracker.next(observed('in-progress')), isEmpty);
      expect(tracker.next(observed('succeeded')), isEmpty);
      final moved = tracker.next(observed('in-progress', remote: 'r2'));
      expect(moved, hasLength(1));
      expect(moved.single['changed'], ['candidate_pair']);
      expect(moved.single['extra'], {
        'pair_state': 'in-progress',
        'pair_nominated': true,
      });
      expect(moved.single['pair_changes'], 2.0);
      expect(
        (moved.single['previous_remote_candidate'] as Map)['foundation'],
        'r1',
      );
    });

    test('each changed group goes in its own snapshot', () {
      final tracker = CallReportV2MediaTracker();
      tracker.next(const {'sending': true});
      // The first observation of a state is a change of its own.
      tracker.next(const {'sending': true, 'dtls_state': 'connected'});
      // Nothing changed on this interval: no snapshot at all.
      expect(tracker.next(const {'sending': true, 'dtls_state': 'connected'}),
          isEmpty);
      final sending =
          tracker.next(const {'sending': false, 'dtls_state': 'connected'});
      expect(sending, hasLength(1));
      expect(sending.single['changed'], ['sending']);
      expect(sending.single['sending'], isFalse);
      expect(sending.single.containsKey('dtls_state'), isFalse);
      expect(sending.single.containsKey('codec_in'), isFalse);
      expect(sending.single.containsKey('local_candidate'), isFalse);
      // A peer-state change is its own record, with the previous state.
      final dtls = tracker.next(const {
        'sending': false,
        'dtls_state': 'failed',
        'ice_state': 'failed',
      });
      expect(dtls, hasLength(1));
      final peer = dtls.single;
      expect(peer['changed'], ['ice_state', 'dtls_state']);
      expect(peer['dtls_state'], 'failed');
      expect(peer['ice_state'], 'failed');
      expect(peer['previous_dtls_state'], 'connected');
      expect(peer.containsKey('sending'), isFalse);
    });

    test('the codec record carries the codecs and its rtp parameters extra',
        () {
      final tracker = CallReportV2MediaTracker();
      tracker.next(const {'sending': true});
      final codec = tracker.next(const {
        'sending': true,
        'codec_in': const {
          'mime_type': 'audio/opus',
          'clock_rate': 48000.0,
          'channels': 2.0,
          'payload_type': 111.0,
        },
        'codec_out': const {
          'mime_type': 'audio/opus',
          'clock_rate': 48000.0,
          'channels': 2.0,
          'payload_type': 111.0,
        },
        'target_bitrate_bps': 32000.0,
        'mid': '0',
        'ssrc_out': 4277678318.0,
        'send_parameters': const {
          'codecs': [
            {
              'payload_type': 111.0,
              'mime_type': 'audio/opus',
              'clock_rate': 48000.0,
              'channels': 2.0,
            }
          ],
          'encodings': [
            {'active': true, 'priority': 'medium'}
          ],
          'header_extensions': ['urn:ietf:params:rtp-hdrext:ssrc-audio-level'],
          'rtcp_reduced_size': true,
        },
      });
      expect(codec, hasLength(1));
      final record = codec.single;
      expect(record['changed'], ['codec']);
      expect(record['codec_in'], isNotNull);
      expect(record['target_bitrate_bps'], 32000.0);
      final extra = record['extra'] as Map;
      expect(extra['mid'], '0');
      expect(extra['ssrc_out'], 4277678318.0);
      expect((extra['send_parameters'] as Map)['encodings'], isNotNull);
      expect(record.containsKey('sending'), isFalse);
    });

    test('the candidate-pair record needs both sides and counts changes', () {
      final tracker = CallReportV2MediaTracker();
      tracker.next(const {'sending': true});
      // Only one side: the pair record is withheld, like the JS `_pairArea`.
      expect(
        tracker.next(const {
          'sending': true,
          'local_candidate': {'candidate_type': 'host', 'protocol': 'udp'},
        }),
        isEmpty,
      );
      final first = tracker.next(const {
        'sending': true,
        'local_candidate': {
          'candidate_type': 'host',
          'protocol': 'udp',
          'url': 'stun:stun.l.example:19302',
        },
        'remote_candidate': {'candidate_type': 'srflx', 'protocol': 'udp'},
        'pair_id': 'pair-1',
        'pair_state': 'succeeded',
        'pair_nominated': true,
      });
      expect(first, hasLength(1));
      final record = first.single;
      expect(record['changed'], ['candidate_pair']);
      expect(record['pair_changes'], 1.0);
      expect((record['local_candidate'] as Map)['url'],
          'stun:stun.l.example:19302');
      expect((record['extra'] as Map)['pair_state'], 'succeeded');
      expect((record['extra'] as Map)['pair_nominated'], isTrue);
      // A new pair carries the previous candidates and the increased count.
      final second = tracker.next(const {
        'sending': true,
        'local_candidate': {'candidate_type': 'relay', 'protocol': 'udp'},
        'remote_candidate': {'candidate_type': 'relay', 'protocol': 'udp'},
        'pair_id': 'pair-2',
        'pair_state': 'succeeded',
        'pair_nominated': true,
      });
      expect(second, hasLength(1));
      final pairRecord = second.single;
      expect(pairRecord['pair_changes'], 2.0);
      expect(pairRecord['previous_local_candidate'], {
        'candidate_type': 'host',
        'protocol': 'udp',
        'url': 'stun:stun.l.example:19302'
      });
      expect(pairRecord['previous_remote_candidate'],
          {'candidate_type': 'srflx', 'protocol': 'udp'});
    });

    test('a peer connection state change is its own typed record', () {
      final tracker = CallReportV2MediaTracker();
      tracker.next(const {'sending': true, 'peer_connection_state': 'new'});
      final change = tracker.next(const {
        'sending': true,
        'peer_connection_state': 'connecting',
      });
      expect(change, hasLength(1));
      final record = change.single;
      expect(record['changed'], isEmpty);
      expect(record['peer_connection_state'], 'connecting');
      expect(record['previous_peer_connection_state'], 'new');
    });

    test('an unchanged interval never produces a record', () {
      final tracker = CallReportV2MediaTracker();
      tracker.next(const {'sending': true, 'dtls_state': 'connected'});
      expect(
        tracker.next(const {'sending': true, 'dtls_state': 'connected'}),
        isEmpty,
      );
      // Unmeasurable values (null) are not reported as changes either.
      expect(
        tracker.next(const {
          'sending': true,
          'dtls_state': 'connected',
          'codec_in': null,
        }),
        isEmpty,
      );
    });

    test('reset starts a fresh first snapshot for a new peer', () {
      final tracker = CallReportV2MediaTracker();
      tracker.next(const {'sending': true, 'dtls_state': 'connected'});
      tracker.reset();
      // After a reset the next measurable snapshot is again the initial one.
      final initial = tracker.next(const {'sending': true});
      expect(initial, hasLength(1));
      expect(initial.single['changed'], ['initial']);
      expect(initial.single['sending'], isTrue);
      // And a subsequent change reports only the changed group again.
      final next = tracker.next(const {'sending': false});
      expect(next.single['changed'], ['sending']);
      expect(next.single['sending'], isFalse);
    });
  });

  group('peer configuration and rtp parameter derivations', () {
    test('v2PeerConfigurationFor reports only the configuration the SDK set',
        () {
      // The real peer configuration carries TxIceServer.toWebRTCMap() maps.
      final config = v2PeerConfigurationFor({
        'iceServers': [
          const TxIceServer(
            urls: ['stun:stun.telnyx.com:3478'],
          ).toWebRTCMap(),
          const TxIceServer(
            urls: ['turn:turn.telnyx.com:3478?transport=udp'],
            username: 'u',
            credential: 'secret',
          ).toWebRTCMap(),
          {'urls': 'stun:single.example:3478'},
        ],
        'sdpSemantics': 'unified-plan',
        'bundlePolicy': 'balanced',
        'rtcpMuxPolicy': 'require',
        'iceCandidatePoolSize': 0,
      });
      expect((config!['ice_servers'] as List).first, {
        'url': 'stun:stun.telnyx.com:3478',
        'has_credential': false,
      });
      expect((config['ice_servers'] as List)[1], {
        'url': 'turn:turn.telnyx.com:3478?transport=udp',
        'has_credential': true,
      });
      expect((config['ice_servers'] as List).last, {
        'url': 'stun:single.example:3478',
        'has_credential': false,
      });
      expect(jsonEncode(config), isNot(contains('secret')));
      // Typed servers are accepted too.
      expect(
        v2PeerConfigurationFor(const {
          'iceServers': [
            TxIceServer(urls: ['stun:typed.example:3478']),
          ],
        })!['ice_servers'],
        [
          {'url': 'stun:typed.example:3478', 'has_credential': false},
        ],
      );
      expect(config['sdp_semantics'], 'unified-plan');
      expect(config['bundle_policy'], 'balanced');
      expect(config['rtcp_mux_policy'], 'require');
      expect(config['ice_candidate_pool_size'], 0.0);
      expect(config.containsKey('ice_transport_policy'), isFalse);
      // A forced-relay configuration carries its transport policy.
      final relay = v2PeerConfigurationFor(const {
        'iceTransportPolicy': 'relay',
      });
      expect(relay!['ice_transport_policy'], 'relay');
      expect(relay.containsKey('ice_servers'), isFalse);
      // Policies the SDK did not set stay absent.
      expect(relay.containsKey('bundle_policy'), isFalse);
      expect(relay.containsKey('rtcp_mux_policy'), isFalse);
      expect(relay.containsKey('ice_candidate_pool_size'), isFalse);
    });

    test('v2RtpParametersFor reports only the values the platform gave', () {
      final parameters = RTCRtpParameters(
        transactionId: null,
        rtcp: RTCRTCPParameters('cname', true),
        headerExtensions: [
          RTCHeaderExtension(
              uri: 'urn:ietf:params:rtp-hdrext:ssrc-audio-level', id: 1),
        ],
        encodings: [
          RTCRtpEncoding(
            active: true,
            priority: RTCPriorityType.medium,
            networkPriority: RTCPriorityType.high,
            ssrc: 4277678318,
          )
        ],
        codecs: [
          RTCRTPCodec(
            payloadType: 111,
            name: 'opus',
            kind: 'audio',
            clockRate: 48000,
            numChannels: 2,
            parameters: {'minptime': '10', 'useinbandfec': '1'},
          )
        ],
      );
      final mapped = v2RtpParametersFor(parameters);
      expect((mapped!['codecs'] as List).single, {
        'payload_type': 111.0,
        'mime_type': 'opus',
        'clock_rate': 48000.0,
        'channels': 2.0,
        'sdp_fmtp_line': 'minptime=10;useinbandfec=1',
      });
      expect((mapped['encodings'] as List).single, {
        'active': true,
        'priority': 'medium',
        'network_priority': 'high',
        'ssrc': 4277678318.0,
      });
      expect(mapped['header_extensions'],
          ['urn:ietf:params:rtp-hdrext:ssrc-audio-level']);
      expect(mapped['rtcp_reduced_size'], isTrue);
    });
  });

  group('CallReportV2Call media and candidate facts', () {
    test('ice candidates and media snapshots reach the native channel',
        () async {
      final owner = CallReportV2Owner(
          'test', const CallReportV2Options(captureOnly: true));
      final call = owner.beginCall(
        'media-fact-call',
        outbound: true,
        iceServersCount: 2,
        customIceServers: false,
      );
      await owner.capturedFrames();
      final epoch = call.peerCreated();
      call.iceCandidate(
        epoch,
        candidateLine: 'candidate:1 1 udp 100 192.0.2.5 5000 typ host',
        side: 'local',
        signaled: true,
        sdpMid: '0',
        sdpMLineIndex: 0,
        iceGatheringState: 'gathering',
      );
      call.mediaSnapshot(epoch, {
        'changed': ['initial'],
        'sending': true,
      });
      await owner.capturedFrames();
      final facts = nativeCalls
          .where((c) => c.method == 'submit')
          .expand((c) => (c.arguments as Map)['facts'] as List)
          .cast<Map>()
          .toList();
      final ice = facts.where((f) => f['type'] == 'iceCandidate').toList();
      expect(ice, hasLength(1));
      expect(ice.single['candidate_line'], contains('typ host'));
      expect(ice.single['side'], 'local');
      expect(ice.single['signaled'], isTrue);
      expect(ice.single['ice_gathering_state'], 'gathering');
      final snapshot =
          facts.where((f) => f['type'] == 'mediaSnapshot').toList();
      expect(snapshot, hasLength(1));
      expect(snapshot.single.containsKey('payload'), isTrue);
      owner.shutdown();
      await owner.capturedFrames();
    });

    test('facts from a stale peer epoch are dropped', () async {
      final owner = CallReportV2Owner(
          'test', const CallReportV2Options(captureOnly: true));
      final call = owner.beginCall(
        'stale-epoch-call',
        outbound: true,
        iceServersCount: 2,
        customIceServers: false,
      );
      await owner.capturedFrames();
      call.peerCreated();
      call.iceCandidate(
        99,
        candidateLine: 'candidate:1 1 udp 100 192.0.2.5 5000 typ host',
        side: 'local',
      );
      call.mediaSnapshot(99, {
        'changed': ['initial'],
        'sending': true,
      });
      await owner.capturedFrames();
      final facts = nativeCalls
          .where((c) => c.method == 'submit')
          .expand((c) => (c.arguments as Map)['facts'] as List)
          .cast<Map>()
          .where((f) =>
              f['type'] == 'iceCandidate' || f['type'] == 'mediaSnapshot');
      expect(facts, isEmpty);
      owner.shutdown();
      await owner.capturedFrames();
    });
  });
}
