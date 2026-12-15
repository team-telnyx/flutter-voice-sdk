import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

/// Shared fakes for the VSDK-1617 `enableCallReports` tests.

/// Socket that never touches the network.
class SilentTxSocket extends TxSocket {
  SilentTxSocket() : super('wss://example.test');

  @override
  void connect() {}

  @override
  void close() {}

  @override
  void send(dynamic data) {}

  void emitOpen() => onOpen();
}

/// Peer connection whose counters never move, so every interval after the
/// first reports zero received/sent bytes (LOW_BYTES_* evidence).
class StaticStatsPeerConnection extends Fake implements RTCPeerConnection {
  int getStatsCalls = 0;

  @override
  Future<List<StatsReport>> getStats([MediaStreamTrack? track]) async {
    getStatsCalls++;
    return [
      StatsReport('pair-1', 'candidate-pair', 0, {
        'state': 'succeeded',
        'nominated': true,
        'bytesSent': 1000,
        'bytesReceived': 1000,
        'currentRoundTripTime': 0.05,
      }),
      StatsReport('in-1', 'inbound-rtp', 0, {
        'kind': 'audio',
        'packetsReceived': 50,
        'packetsLost': 0,
        'bytesReceived': 1000,
        'jitter': 0.002,
      }),
    ];
  }

  @override
  Future<List<RTCRtpSender>> getSenders() async => [];
}

/// Call report settings used across the tests: a short interval and flush
/// interval so a ~100 ms call would produce intermediate segments if a
/// collector were running, and a non-default output mode.
CredentialConfig callReportTestConfig({bool enableCallReports = true}) =>
    CredentialConfig(
      sipUser: 'user',
      sipPassword: 'pass',
      sipCallerIDName: 'name',
      sipCallerIDNumber: 'number',
      logLevel: LogLevel.none,
      debug: false,
      enableSignalingHealthMonitor: false,
      enableCallReports: enableCallReports,
      callReportInterval: 10,
      callReportFlushInterval: 25,
      debugOutput: DebugOutput.file,
    );

/// A client that logged in with [config] over [socket] (so the config is
/// stored and the socket host known) and has a call report id.
Future<TelnyxClient> loggedInClient(
  CredentialConfig config,
  SilentTxSocket socket,
) async {
  SharedPreferences.setMockInitialValues({});
  ReconnectTokenStore.setSecureBackendForTesting(
    InMemorySecureReconnectStorage(),
  );
  final client = TelnyxClient(connectivityChanges: () => const Stream.empty())
    ..txSocket = socket
    ..connectWithCredential(config);
  await pumpEventQueue();
  socket.emitOpen();
  client.callReportId = 'report-1';
  return client;
}

/// Runs [body] with every `package:http` request recorded and answered 200.
Future<List<http.Request>> recordHttpRequests(
  Future<void> Function() body,
) async {
  final requests = <http.Request>[];
  await http.runWithClient(
    body,
    () => MockClient((request) async {
      requests.add(request);
      return http.Response('', 200);
    }),
  );
  return requests;
}
