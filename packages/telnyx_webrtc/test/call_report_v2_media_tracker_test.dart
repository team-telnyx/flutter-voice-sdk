import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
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
        tracker.next(sending: null, dtlsState: 'connected'),
        isNull,
      );
      final initial = tracker.next(sending: true);
      expect(initial, isNotNull);
      expect(initial!['changed'], ['initial']);
      expect(initial['sending'], isTrue);
    });

    test('later snapshots carry only the groups that changed', () {
      final tracker = CallReportV2MediaTracker();
      tracker.next(sending: true);
      // Nothing changed on this interval: no snapshot at all.
      expect(tracker.next(sending: true), isNull);
      final sending = tracker.next(sending: false);
      expect(sending, isNotNull);
      expect(sending!['changed'], ['sending']);
      expect(sending['sending'], isFalse);
      expect(sending.containsKey('dtls_state'), isFalse);
      expect(sending.containsKey('codec_in'), isFalse);
      expect(sending.containsKey('local_candidate'), isFalse);
      // Both dtls and sending changed on this interval: both groups travel.
      final both = tracker.next(
        sending: false,
        dtlsState: 'failed',
        codecIn: const {
          'mime_type': 'audio/opus',
          'clock_rate': 48000.0,
          'channels': 2.0,
          'payload_type': 111.0,
        },
        localCandidate: const {'candidate_type': 'host', 'protocol': 'udp'},
        remoteCandidate: const {'candidate_type': 'srflx', 'protocol': 'udp'},
      );
      expect(both, isNotNull);
      final changed = both!['changed'] as List;
      expect(changed, containsAll(['dtls_state', 'codec', 'candidate_pair']));
      expect(changed, isNot(contains('sending')));
      expect(both['dtls_state'], 'failed');
      expect(both['codec_in'], isNotNull);
      expect(both['local_candidate'], isNotNull);
      expect(both['remote_candidate'], isNotNull);
      expect(both.containsKey('sending'), isFalse);
    });

    test('an unchanged interval never produces an empty changed record', () {
      final tracker = CallReportV2MediaTracker();
      tracker.next(sending: true, dtlsState: 'connected');
      expect(
        tracker.next(sending: true, dtlsState: 'connected'),
        isNull,
      );
      // Unmeasurable values (null) are not reported as changes either.
      expect(
        tracker.next(sending: true, dtlsState: 'connected', codecIn: null),
        isNull,
      );
    });

    test('the candidate-pair group needs both sides', () {
      final tracker = CallReportV2MediaTracker();
      tracker.next(sending: true);
      expect(
        tracker.next(
          sending: true,
          localCandidate: const {'candidate_type': 'host', 'protocol': 'udp'},
        ),
        isNull,
      );
    });

    test('reset starts a fresh first snapshot for a new peer', () {
      final tracker = CallReportV2MediaTracker();
      tracker.next(sending: true, dtlsState: 'connected');
      tracker.reset();
      // After a reset the next measurable snapshot is again the initial one.
      final initial = tracker.next(sending: true);
      expect(initial!['changed'], ['initial']);
      expect(initial['sending'], isTrue);
      // And a subsequent change reports only the changed group again.
      final next = tracker.next(sending: false);
      expect(next!['changed'], ['sending']);
      expect(next['sending'], isFalse);
    });
  });

  group('CallReportV2Call media and candidate facts', () {
    test('ice candidates and media snapshots reach the native channel',
        () async {
      final owner =
          CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));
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
      final owner =
          CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));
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
          .where((f) => f['type'] == 'iceCandidate' || f['type'] == 'mediaSnapshot');
      expect(facts, isEmpty);
      owner.shutdown();
      await owner.capturedFrames();
    });
  });
}
