import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/peer/peer.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

class _Socket extends TxSocket {
  _Socket() : super('wss://example.test');
  final sent = <String>[];
  @override
  void send(dynamic value) => sent.add(value as String);
  @override
  void close() {}
}

class _ConnectedClient extends TelnyxClient {
  _ConnectedClient(CallReportV2Options options)
      : super(
            connectivityChanges: () => const Stream.empty(),
            callReportV2: options);
}

class _FakePeerConnection extends RTCPeerConnection {
  @override
  RTCSignalingState? get signalingState => null;

  @override
  RTCIceGatheringState? get iceGatheringState => null;

  @override
  RTCIceConnectionState? get iceConnectionState => null;

  @override
  RTCPeerConnectionState? get connectionState => null;

  @override
  Map<String, dynamic> get getConfiguration => {};

  @override
  Future<void> dispose() async {}

  @override
  Future<void> setConfiguration(Map<String, dynamic> configuration) async {}

  @override
  Future<RTCSessionDescription> createOffer([
    Map<String, dynamic>? constraints,
  ]) async {
    throw UnimplementedError();
  }

  @override
  Future<RTCSessionDescription> createAnswer([
    Map<String, dynamic>? constraints,
  ]) async {
    throw UnimplementedError();
  }

  @override
  Future<void> addStream(MediaStream stream) async {}

  @override
  Future<void> removeStream(MediaStream stream) async {}

  @override
  Future<RTCSessionDescription?> getLocalDescription() async {
    return null;
  }

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {}

  @override
  Future<RTCSessionDescription?> getRemoteDescription() async {
    return null;
  }

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {}

  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async {}

  @override
  List<MediaStream?> getLocalStreams() {
    return [];
  }

  @override
  List<MediaStream?> getRemoteStreams() {
    return [];
  }

  @override
  Future<RTCDataChannel> createDataChannel(
    String label,
    RTCDataChannelInit dataChannelDict,
  ) async {
    throw UnimplementedError();
  }

  @override
  Future<void> restartIce() async {}

  @override
  Future<void> close() async {}

  @override
  RTCDTMFSender createDtmfSender(MediaStreamTrack track) {
    throw UnimplementedError();
  }

  @override
  Future<List<RTCRtpSender>> getSenders() async {
    return [];
  }

  @override
  Future<List<RTCRtpReceiver>> getReceivers() async {
    return [];
  }

  @override
  Future<List<RTCRtpTransceiver>> getTransceivers() async {
    return [];
  }

  @override
  Future<RTCRtpSender> addTrack(
    MediaStreamTrack track, [
    MediaStream? stream,
  ]) async {
    throw UnimplementedError();
  }

  @override
  Future<bool> removeTrack(RTCRtpSender sender) async {
    return true;
  }

  @override
  Future<RTCRtpTransceiver> addTransceiver({
    MediaStreamTrack? track,
    RTCRtpMediaType? kind,
    RTCRtpTransceiverInit? init,
  }) async {
    throw UnimplementedError();
  }

  @override
  Future<List<StatsReport>> getStats([MediaStreamTrack? track]) async {
    return [
      StatsReport('inbound-audio', 'inbound-rtp', 0, {
        'kind': 'audio',
        'packetsReceived': 90,
        'jitter': 0.01,
      }),
      StatsReport('playout-audio', 'media-playout', 0, {
        // Deliberately no `kind`/`mediaType` member: the playout row must not
        // be gated on mediaType.
        'playedSamples': 48000,
        'playedSamplesDuration': 1.0,
        'synthesizedSamples': 120,
        'synthesizedSamplesDuration': 0.0025,
        'totalSamplesCount': 48120,
        'totalPlayoutDelay': 0.5,
        'jitterBufferDelay': 0.12,
        'jitterBufferEmittedCount': 48000,
      }),
      StatsReport('source-audio', 'media-source', 0, {
        'audioLevel': 0.25,
        'totalAudioEnergy': 3.5,
        'totalSamplesDuration': 1.0,
      }),
      StatsReport('transport-1', 'transport', 0, {
        'dtlsState': 'connected',
        'selectedCandidatePairId': 'pair-1',
      }),
      StatsReport('pair-1', 'candidate-pair', 0, {
        'selected': true,
        'localCandidateId': 'local-1',
        'remoteCandidateId': 'remote-1',
        // JS camelCase pair counters, summed over all pairs as pairs.*.
        'requestsSent': 3,
        'requestsReceived': 5,
        'responsesSent': 6,
        'responsesReceived': 4,
        'consentRequestsSent': 7,
        'bytesSent': 1000,
        'bytesReceived': 2000,
        'packetsSent': 11,
        'packetsReceived': 12,
        'packetsDiscardedOnSend': 13,
        'bytesDiscardedOnSend': 14,
      }),
      StatsReport('pair-2', 'candidate-pair', 0, {
        'state': 'succeeded',
        'requestsSent': 1,
        'responsesReceived': 2,
      }),
      StatsReport('local-1', 'local-candidate', 0, {
        'candidateType': 'host',
        'protocol': 'udp',
        'ip': '192.0.2.10',
        'port': 50000,
        'priority': 100,
        'foundation': 'foundation-1',
      }),
      StatsReport('local-srflx-stats', 'local-candidate', 0, {
        'candidateType': 'srflx',
        'protocol': 'udp',
        'ip': '203.0.113.9',
        'port': 55001,
        'priority': 300,
        'foundation': 'foundation-3',
        'url': 'stun:stun.telnyx.com:3478',
      }),
      StatsReport('local-relay-stats', 'local-candidate', 0, {
        'candidateType': 'relay',
        'protocol': 'udp',
        'ip': '198.51.100.77',
        'port': 55002,
        'priority': 400,
        'foundation': 'foundation-4',
        'relayProtocol': 'udp',
        'url': 'turn:turn.telnyx.com:3478?transport=udp',
      }),
      StatsReport('remote-1', 'remote-candidate', 0, {
        'candidateType': 'srflx',
        'protocol': 'udp',
        'ip': '198.51.100.5',
        'port': 44444,
        'priority': 200,
        'foundation': 'foundation-2',
      }),
    ];
  }
}

class _ReportingPeer extends Peer {
  _ReportingPeer(TxSocket socket, TelnyxClient client, RTCPeerConnection? pc)
      : super(socket, false, client, false, false) {
    peerConnection = pc;
  }
}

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

  test('media-playout and media-source numbers are sampled without kind',
      () async {
    final client = _ConnectedClient(
        const CallReportV2Options(captureOnly: true, sdkInstanceId: 'play'));
    final handler = CallHandler((_) {}, null);
    final call =
        Call(_Socket(), client, 'session', '', '', handler, () {}, false);
    handler.call = call;
    call.callId = 'playout-call';
    final peer = _ReportingPeer(_Socket(), client, _FakePeerConnection());
    final binding = call.callReportV2Binding!;
    final epoch = binding.peerCreated();
    peer.bindV2ForTest(binding, epoch: epoch);
    await peer.captureFinalV2Stats(binding.callId);
    await client.callReportV2Owner.capturedFrames();
    final facts = nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .cast<Map>();
    final stats = facts.where((f) => f['type'] == 'stats').toList();
    expect(stats, isNotEmpty);
    final numbers = stats.last['numbers'] as Map;
    expect(numbers['play.playedSamples'], 48000.0);
    expect(numbers['play.synthesizedSamples'], 120.0);
    expect(numbers['play.jitterBufferDelay'], 0.12);
    expect(numbers['play.totalPlayoutDelay'], 0.5);
    expect(numbers['src.audioLevel'], 0.25);
    // The audio RTP report keeps flowing through the existing gate.
    expect(numbers['in.packetsReceived'], 90.0);
    // JS pairs.* totals use the raw stats keys, summed over ALL pairs.
    expect(numbers['pairs.requestsSent'], 4.0);
    expect(numbers['pairs.requestsReceived'], 5.0);
    expect(numbers['pairs.responsesSent'], 6.0);
    expect(numbers['pairs.responsesReceived'], 6.0);
    expect(numbers['pairs.consentRequestsSent'], 7.0);
    expect(numbers['pairs.bytesSent'], 1000.0);
    expect(numbers['pairs.bytesReceived'], 2000.0);
    expect(numbers['pairs.packetsSent'], 11.0);
    expect(numbers['pairs.packetsReceived'], 12.0);
    expect(numbers['pairs.packetsDiscardedOnSend'], 13.0);
    expect(numbers['pairs.bytesDiscardedOnSend'], 14.0);
    // No snake_case pair totals: the KMP core reads the raw JS keys.
    expect(numbers.containsKey('pairs.requests_sent'), isFalse);
    expect(numbers.containsKey('pairs.responses_received'), isFalse);
    // Rule 2: without a local audio track there is no measurable `sending`,
    // so no device-only initial media snapshot is emitted.
    final media = facts.where((f) => f['type'] == 'mediaSnapshot').toList();
    expect(media, isEmpty);
    // The remote candidate of the selected pair is still reported.
    final remote =
        facts.where((f) => f['type'] == 'iceCandidate').cast<Map>().toList();
    expect(remote.single['side'], 'remote');
    expect(remote.single['candidate_line'], contains('typ srflx'));
    client.dispose();
  });

  test('local srflx/relay candidates carry the stats url and relay protocol',
      () async {
    final client = _ConnectedClient(
        const CallReportV2Options(captureOnly: true, sdkInstanceId: 'ice-url'));
    final handler = CallHandler((_) {}, null);
    final call =
        Call(_Socket(), client, 'session', '', '', handler, () {}, false);
    handler.call = call;
    call.callId = 'ice-url-call';
    final peer = _ReportingPeer(_Socket(), client, _FakePeerConnection());
    final binding = call.callReportV2Binding!;
    final epoch = binding.peerCreated();
    peer.bindV2ForTest(binding, epoch: epoch);
    peer.reportV2LocalIceCandidate(RTCIceCandidate(
        'candidate:1 1 udp 1694498815 203.0.113.9 55001 typ srflx generation 0',
        '0',
        0));
    peer.reportV2LocalIceCandidate(RTCIceCandidate(
        'candidate:2 1 udp 41885439 198.51.100.77 55002 typ relay raddr 203.0.113.9 rport 55001 generation 0',
        '0',
        0));
    peer.reportV2LocalIceCandidate(RTCIceCandidate(
        'candidate:3 1 udp 2130706431 192.168.1.4 51000 typ host generation 0',
        '0',
        0));
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();
    final facts = nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .whereType<Map>()
        .where((f) => f['type'] == 'iceCandidate' && f['side'] == 'local')
        .toList();
    expect(facts, hasLength(3), reason: facts.toString());
    final byType = <String, Map>{};
    for (final fact in facts) {
      final line = fact['candidate_line'] as String;
      byType[line.contains('typ srflx')
          ? 'srflx'
          : line.contains('typ relay')
              ? 'relay'
              : 'host'] = fact;
    }
    expect(byType['srflx']?['url'], 'stun:stun.telnyx.com:3478');
    expect(byType['srflx']?.containsKey('relay_protocol'), isFalse);
    expect(byType['relay']?['url'], 'turn:turn.telnyx.com:3478?transport=udp');
    expect(byType['relay']?['relay_protocol'], 'udp');
    // Host candidates never carry a url, like JS.
    expect(byType['host']?.containsKey('url'), isFalse);
    client.dispose();
  });
}
