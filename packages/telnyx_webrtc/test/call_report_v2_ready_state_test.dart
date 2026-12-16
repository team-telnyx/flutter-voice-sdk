import 'dart:convert';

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

class _FakeLocalStream extends Fake implements MediaStream {
  final List<MediaStreamTrack> tracks;
  _FakeLocalStream(this.tracks);
  @override
  List<MediaStreamTrack> getAudioTracks() => tracks;
  @override
  List<MediaStreamTrack> getTracks() => tracks;
  @override
  Future<void> dispose() async {}
}

class _FakeTrack extends Fake implements MediaStreamTrack {
  @override
  StreamTrackCallback? onEnded;

  @override
  bool get enabled => true;

  @override
  set enabled(bool b) {}

  @override
  Future<void> stop() async => onEnded?.call();

  void fireEnded() => onEnded?.call();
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
    return [];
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
        _ => null,
      };
    });
  });
  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  Future<List<Map>> factsOf(TelnyxClient client) async {
    await client.callReportV2Owner.capturedFrames();
    return nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .whereType<Map>()
        .where((f) => f['type'] == 'mediaSnapshot')
        .map((f) => jsonDecode(f['payload'] as String) as Map<String, dynamic>)
        .toList();
  }

  group('audio ready states', () {
    test('input_ready_state is live while the mic track runs', () async {
      final client = TelnyxClient(
          connectivityChanges: () => const Stream.empty(),
          callReportV2: const CallReportV2Options(
              captureOnly: true, sdkInstanceId: 'rs'));
      addTearDown(client.dispose);
      final socket = _Socket();
      final handler = CallHandler((_) {}, null);
      final call =
          Call(socket, client, 'session', '', '', handler, () {}, false);
      handler.call = call;
      call.callId = 'ready-live';
      final track = _FakeTrack();
      final peer = _ReportingPeer(_Socket(), client, _FakePeerConnection());
      peer.getUserMediaOverride = (_) async => _FakeLocalStream([track]);
      final stream = await peer.createStream('audio', callId: call.callId);
      final binding = call.callReportV2Binding!;
      peer.bindV2ForTest(binding, epoch: binding.peerCreated());
      peer.bindV2LocalStreamForTest(stream);
      await peer.captureFinalV2Stats(binding.callId);
      final media = await factsOf(client);
      expect(media, hasLength(1), reason: media.toString());
      expect(media.first['changed'], ['initial']);
      final extra = media.first['extra'] as Map;
      expect(extra['input_ready_state'], 'live');
    });

    test('input_ready_state reports ended after the track ends', () async {
      final client = TelnyxClient(
          connectivityChanges: () => const Stream.empty(),
          callReportV2: const CallReportV2Options(
              captureOnly: true, sdkInstanceId: 'rs-ended'));
      addTearDown(client.dispose);
      final socket = _Socket();
      final handler = CallHandler((_) {}, null);
      final call =
          Call(socket, client, 'session', '', '', handler, () {}, false);
      handler.call = call;
      call.callId = 'ready-ended';
      final track = _FakeTrack();
      final peer = _ReportingPeer(_Socket(), client, _FakePeerConnection());
      peer.getUserMediaOverride = (_) async => _FakeLocalStream([track]);
      final stream = await peer.createStream('audio', callId: call.callId);
      final binding = call.callReportV2Binding!;
      peer.bindV2ForTest(binding, epoch: binding.peerCreated());
      peer.bindV2LocalStreamForTest(stream);
      track.fireEnded();
      await peer.captureFinalV2Stats(binding.callId);
      final media = await factsOf(client);
      expect(media, hasLength(1), reason: media.toString());
      final extra = media.first['extra'] as Map;
      expect(extra['input_ready_state'], 'ended');
    });

    test('input_ready_state reports ended when the SDK stops the track',
        () async {
      final client = TelnyxClient(
          connectivityChanges: () => const Stream.empty(),
          callReportV2: const CallReportV2Options(
              captureOnly: true, sdkInstanceId: 'rs-stop'));
      addTearDown(client.dispose);
      final socket = _Socket();
      final handler = CallHandler((_) {}, null);
      final call =
          Call(socket, client, 'session', '', '', handler, () {}, false);
      handler.call = call;
      call.callId = 'ready-stop';
      final track = _FakeTrack();
      final peer = _ReportingPeer(_Socket(), client, _FakePeerConnection());
      peer.getUserMediaOverride = (_) async => _FakeLocalStream([track]);
      final stream = await peer.createStream('audio', callId: call.callId);
      final binding = call.callReportV2Binding!;
      peer.bindV2ForTest(binding, epoch: binding.peerCreated());
      peer.bindV2LocalStreamForTest(stream);
      final started = await peer.startStats(binding.callId, 'peer-1');
      expect(started, isTrue);
      final before = await factsOf(client);
      expect(before, hasLength(1), reason: before.toString());
      expect((before.first['extra'] as Map)['input_ready_state'], 'live');

      peer.close();
      await pumpEventQueue();
      expect(track.onEnded, isNotNull);
      await peer.captureFinalV2Stats(binding.callId);
      final after = await factsOf(client);
      expect(after, hasLength(2), reason: after.toString());
      final extra = after.last['extra'] as Map;
      expect(extra['input_ready_state'], 'ended');
    });

    test('remote_track.ready_state follows the remote track', () async {
      final client = TelnyxClient(
          connectivityChanges: () => const Stream.empty(),
          callReportV2: const CallReportV2Options(
              captureOnly: true, sdkInstanceId: 'rs-remote'));
      addTearDown(client.dispose);
      final socket = _Socket();
      final handler = CallHandler((_) {}, null);
      final call =
          Call(socket, client, 'session', '', '', handler, () {}, false);
      handler.call = call;
      call.callId = 'ready-remote';
      final mic = _FakeTrack();
      final peer = _ReportingPeer(_Socket(), client, _FakePeerConnection());
      peer.getUserMediaOverride = (_) async => _FakeLocalStream([mic]);
      final stream = await peer.createStream('audio', callId: call.callId);
      final binding = call.callReportV2Binding!;
      peer.bindV2ForTest(binding, epoch: binding.peerCreated());
      peer.bindV2LocalStreamForTest(stream);
      final started = await peer.startStats(binding.callId, 'peer-1');
      expect(started, isTrue);
      final track = _FakeTrack();
      peer.trackV2RemoteAudioTrackForTest(track);
      await peer.captureFinalV2Stats(binding.callId);
      final media = await factsOf(client);
      expect(media, hasLength(2), reason: media.toString());
      final extra = media.last['extra'] as Map;
      final remoteTrack = extra['remote_track'] as Map;
      expect(remoteTrack['enabled'], isTrue);
      expect(remoteTrack['ready_state'], 'live');
      // The initial snapshot already reported the mic; the follow-up carries
      // the remote track observation.
      expect(
          (media.first['extra'] as Map).containsKey('remote_track'), isFalse);
    });

    test('remote_track.ready_state reports ended after the track ends',
        () async {
      final client = TelnyxClient(
          connectivityChanges: () => const Stream.empty(),
          callReportV2: const CallReportV2Options(
              captureOnly: true, sdkInstanceId: 'rs-remote-ended'));
      addTearDown(client.dispose);
      final socket = _Socket();
      final handler = CallHandler((_) {}, null);
      final call =
          Call(socket, client, 'session', '', '', handler, () {}, false);
      handler.call = call;
      call.callId = 'ready-remote-ended';
      final mic = _FakeTrack();
      final peer = _ReportingPeer(_Socket(), client, _FakePeerConnection());
      peer.getUserMediaOverride = (_) async => _FakeLocalStream([mic]);
      final stream = await peer.createStream('audio', callId: call.callId);
      final binding = call.callReportV2Binding!;
      peer.bindV2ForTest(binding, epoch: binding.peerCreated());
      peer.bindV2LocalStreamForTest(stream);
      final started = await peer.startStats(binding.callId, 'peer-1');
      expect(started, isTrue);
      final track = _FakeTrack();
      peer.trackV2RemoteAudioTrackForTest(track);
      track.fireEnded();
      await peer.captureFinalV2Stats(binding.callId);
      final media = await factsOf(client);
      expect(media, hasLength(2), reason: media.toString());
      final remoteTrack = (media.last['extra'] as Map)['remote_track'] as Map;
      expect(remoteTrack['ready_state'], 'ended');
    });
  });
}
