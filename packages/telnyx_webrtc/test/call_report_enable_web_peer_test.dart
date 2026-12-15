import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/peer/web/peer.dart' as web;
import 'package:telnyx_webrtc/telnyx_client.dart';

import 'helpers/call_report_fakes.dart';

/// VSDK-1617: web-peer parity for `enableCallReports` and the call report
/// flush interval / output mode. The client passes the stored config through
/// the same `setCallReportConfig` named arguments on both peers.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late TelnyxClient client;
  late web.Peer peer;
  late StaticStatsPeerConnection peerConnection;

  Future<void> setUpCall({required bool enableCallReports}) async {
    final config = callReportTestConfig(enableCallReports: enableCallReports);
    final socket = SilentTxSocket();
    client = await loggedInClient(config, socket);
    addTearDown(client.dispose);
    peerConnection = StaticStatsPeerConnection();
    peer = web.Peer(socket, false, client, false, false)
      ..setCallReportConfig(
        callReportInterval: config.callReportInterval,
        enableCallReports: config.enableCallReports,
        callReportFlushInterval: config.callReportFlushInterval,
        debugOutput: config.debugOutput,
      );
  }

  /// Runs a short call on [peer] and returns every HTTP request it made.
  Future<List<Object>> runCall() => recordHttpRequests(() async {
        await peer.startStats(
          'call-1',
          'peer-1',
          peerConnection,
          direction: 'outbound',
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await peer.stopStats('call-1');
        await peer.postCallReport(callId: 'call-1', direction: 'outbound');
      });

  test('defaults keep call reports enabled', () {
    SharedPreferences.setMockInitialValues({});
    final defaultClient =
        TelnyxClient(connectivityChanges: () => const Stream.empty());
    addTearDown(defaultClient.dispose);

    final options =
        web.Peer(SilentTxSocket(), false, defaultClient, false, false)
            .callReportOptionsForTest;

    expect(options.enabled, isTrue);
    expect(options.intervalMs, 5000);
    expect(options.flushIntervalMs, 180000);
    expect(options.outputMode, DebugOutput.socket);
  });

  group('enableCallReports: false', () {
    setUp(() => setUpCall(enableCallReports: false));

    test('starts no collector or report event log', () async {
      expect(
        await peer.startStats('call-1', 'peer-1', peerConnection),
        isTrue,
      );

      expect(peer.callReportOptionsForTest.enabled, isFalse);
      expect(peer.callReportCollectorForTest, isNull);
      expect(peer.callReportLogCollector, isNull);
      peer
        ..setCallReportIdentifiers(sessionId: 'session', legId: 'leg')
        ..setResolvedCallReportConnection(dc: 'dc-1');
      expect(peer.shouldForceRelayForRecovery, isFalse);

      await peer.stopStats('call-1');
    });

    test('sends no intermediate segment and no final report', () async {
      expect(await runCall(), isEmpty);
    });
  });

  group('enableCallReports: true', () {
    setUp(() => setUpCall(enableCallReports: true));

    test('collector uses configured interval, flush and output', () async {
      await peer.startStats('call-1', 'peer-1', peerConnection);

      final options = peer.callReportCollectorForTest!.options;
      expect(options.enabled, isTrue);
      expect(options.intervalMs, 10);
      expect(options.flushIntervalMs, 25);
      expect(options.outputMode, DebugOutput.file);
      expect(peer.callReportLogCollector, isNotNull);

      await peer.stopStats('call-1');
    });

    test('still uploads the call report', () async {
      expect(await runCall(), isNotEmpty);
    });
  });
}
