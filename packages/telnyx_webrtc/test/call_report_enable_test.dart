import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_warning_codes.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_warning_event.dart';
import 'package:telnyx_webrtc/peer/peer.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';

import 'helpers/call_report_fakes.dart';

/// VSDK-1617: `enableCallReports: false` must disable call reports on the
/// native peer. `newInvite` and `acceptCall` both configure their peer via
/// the client helper exercised by `applyCallReportConfigForTest`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SilentTxSocket socket;
  late TelnyxClient client;
  late Peer peer;
  late StaticStatsPeerConnection peerConnection;

  Future<void> setUpCall({required bool enableCallReports}) async {
    socket = SilentTxSocket();
    client = await loggedInClient(
      callReportTestConfig(enableCallReports: enableCallReports),
      socket,
    );
    addTearDown(client.dispose);
    peerConnection = StaticStatsPeerConnection();
    peer = Peer(socket, false, client, false, false)
      ..peerConnection = peerConnection;
    client.applyCallReportConfigForTest(peer);
  }

  /// Runs a short call on [peer] and returns every HTTP request it made.
  Future<List<Object>> runCall() => recordHttpRequests(() async {
        await peer.startStats('call-1', 'peer-1', direction: 'outbound');
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await peer.stopStats('call-1');
        await peer.postCallReport(callId: 'call-1', direction: 'outbound');
      });

  test('default config keeps call reports enabled with SDK defaults', () {
    SharedPreferences.setMockInitialValues({});
    final defaultClient =
        TelnyxClient(connectivityChanges: () => const Stream.empty());
    addTearDown(defaultClient.dispose);
    final defaultPeer =
        Peer(SilentTxSocket(), false, defaultClient, false, false);
    expect(defaultPeer.callReportOptionsForTest.enabled, isTrue);

    defaultClient.applyCallReportConfigForTest(defaultPeer);

    final options = defaultPeer.callReportOptionsForTest;
    expect(options.enabled, isTrue);
    expect(options.intervalMs, 5000);
    expect(options.flushIntervalMs, 180000);
    expect(options.outputMode, DebugOutput.socket);
  });

  group('enableCallReports: false', () {
    setUp(() => setUpCall(enableCallReports: false));

    test('config reaches the peer options', () {
      final options = peer.callReportOptionsForTest;
      expect(options.enabled, isFalse);
      expect(options.intervalMs, 10);
      expect(options.flushIntervalMs, 25);
      expect(options.outputMode, DebugOutput.file);
    });

    test('starts no collector or report event log', () async {
      expect(
        await peer.startStats('call-1', 'peer-1', direction: 'inbound'),
        isTrue,
      );

      expect(peer.callReportCollectorForTest, isNull);
      expect(peer.callReportLogCollector, isNull);
      expect(peer.qualityStatsSamplerForTest, isNotNull);

      // Null-safe paths that would otherwise touch the collector.
      peer
        ..setCallReportIdentifiers(sessionId: 'session', legId: 'leg')
        ..setResolvedCallReportConnection(dc: 'dc-1');
      expect(peer.shouldForceRelayForRecovery, isFalse);

      await peer.stopStats('call-1');
      expect(peer.qualityStatsSamplerForTest, isNull);
    });

    test('sends no intermediate segment and no final report', () async {
      final requests = await runCall();

      expect(requests, isEmpty);
      expect(peerConnection.getStatsCalls, greaterThan(0));
    });

    test('quality warnings still fire without a collector', () async {
      final warnings = <TelnyxWarningEvent>[];
      client.onTelnyxWarning = warnings.add;
      // Long interval: drive the sampler by hand, deterministically.
      peer.setCallReportConfig(
        enableCallReports: false,
        callReportInterval: 60000,
      );
      await peer.startStats('call-1', 'peer-1', direction: 'outbound');

      final sampler = peer.qualityStatsSamplerForTest!;
      expect(sampler.intervalMs, 60000);
      // Baseline + three intervals with zero received bytes.
      for (var i = 0; i < 4; i++) {
        await sampler.sample();
      }
      await pumpEventQueue();

      expect(
        warnings.map((event) => event.warning.code),
        contains(TelnyxWarningCodes.lowBytesReceived),
      );
      await peer.stopStats('call-1');
    });
  });

  group('enableCallReports: true', () {
    setUp(() => setUpCall(enableCallReports: true));

    test('collector uses configured interval, flush and output', () async {
      await peer.startStats('call-1', 'peer-1', direction: 'outbound');

      final options = peer.callReportCollectorForTest!.options;
      expect(options.enabled, isTrue);
      expect(options.intervalMs, 10);
      expect(options.flushIntervalMs, 25);
      expect(options.outputMode, DebugOutput.file);
      expect(peer.callReportLogCollector, isNotNull);
      expect(peer.qualityStatsSamplerForTest, isNull);

      await peer.stopStats('call-1');
    });

    test('still uploads the call report', () async {
      final requests = await runCall();

      expect(requests, isNotEmpty);
    });
  });
}
