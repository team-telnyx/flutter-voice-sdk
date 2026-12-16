import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/model/errors/media_error_classifier.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error_codes.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error_event.dart';
import 'package:telnyx_webrtc/model/push_notification.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

/// Opens synchronously (no network) and records outbound frames.
class _OpeningSocket extends TxSocket {
  _OpeningSocket() : super('wss://example.test');
  final sent = <String>[];
  @override
  void connect() => onOpen();
  @override
  void send(dynamic value) => sent.add(value as String);
  @override
  void close() {}
}

/// W22 device findings on Flutter Android (validation/w17-flutter-android-*):
/// E4 (net-loss): a signaling socket killed by a connectivity loss was reported
/// as `closed_by server` and the native telemetry transport was never re-armed
/// after the reconnect, so the queued V2 records never reached the backend.
/// E5 (media-permission): a failed `getUserMedia` left the call dangling in the
/// `new` state with no V2 `call_ended`.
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
        'configure' =>
          (call.arguments as Map)['nativeClientKey'] ?? 'native-owner',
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

  Iterable<Map> facts() => nativeCalls
      .where((c) => c.method == 'submit')
      .expand((c) => (c.arguments as Map)['facts'] as List)
      .cast<Map>();

  Iterable<Map> endedFacts() =>
      facts().where((f) => f['type'] == 'callEndedWithCause').cast<Map>();

  Future<Map> serverClosedSocketFact({required bool networkLost}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final ws = await WebSocketTransformer.upgrade(request);
      // The remote end drops the socket (what the OS network stack does when
      // connectivity disappears mid-call).
      await ws.close(1002, 'gone');
    });
    final owner = CallReportV2Owner(
      'fixture',
      const CallReportV2Options(captureOnly: true),
    );
    final socket = TxSocket('ws://127.0.0.1:${server.port}')
      ..callReportV2Owner = owner
      ..networkLostProbe = (() async => networkLost);
    final closed = Completer<void>();
    socket
      ..onOpen = () {}
      ..onMessage = (_) {}
      ..onClose = (_, __) {
        if (!closed.isCompleted) closed.complete();
      };
    try {
      socket.connect();
      await closed.future.timeout(const Duration(seconds: 5));
      await owner.capturedFrames();
      return facts().lastWhere((f) => f['type'] == 'socketClosed');
    } finally {
      owner.shutdown();
      await owner.capturedFrames();
      await server.close(force: true);
    }
  }

  test(
      'E4: a socket dropped while the device has no connectivity is reported '
      'as a failed (network) close, keeping the close code', () async {
    final fact = await serverClosedSocketFact(networkLost: true);
    expect(fact['failed'], isTrue,
        reason: 'the KMP bridge maps failed:true to closed_by network');
    expect(fact['byClient'], isFalse);
    expect(fact['code'], 1002);
  });

  test('E4: a socket dropped with connectivity is still a server close',
      () async {
    final fact = await serverClosedSocketFact(networkLost: false);
    expect(fact['failed'], isFalse);
    expect(fact['byClient'], isFalse);
  });

  test(
      'E4: refreshTelemetryTransport re-arms the native transport '
      '(suspend then resume) so queued records drain after a reconnect',
      () async {
    final owner = CallReportV2Owner(
      'fixture',
      const CallReportV2Options(nativeClientKey: 'refresh'),
    );
    await owner.capturedFrames();
    nativeCalls.clear();
    owner.refreshTelemetryTransport();
    await owner.capturedFrames();
    final methods = nativeCalls.map((c) => c.method).toList();
    final suspend = methods.indexOf('suspend');
    expect(suspend, isNonNegative, reason: methods.toString());
    expect(methods.indexOf('resume', suspend), greaterThan(suspend),
        reason: methods.toString());
    owner.shutdown();
    await owner.capturedFrames();
  });

  test(
      'push decline resumes the V2 telemetry transport for its login so the '
      'decline frames are not queued against a suspended sender', () async {
    final socket = _OpeningSocket();
    final client = TelnyxClient(connectivityChanges: () => const Stream.empty())
      ..txSocket = socket;
    // The app's pause-disconnect left the transport suspended.
    client.callReportV2Owner.suspendTelemetry();
    await client.callReportV2Owner.capturedFrames();
    nativeCalls.clear();
    client.handlePushNotification(
      PushMetaData.fromJson({'call_id': 'declined-call'})..isDecline = true,
      CredentialConfig(
        sipUser: 'synthetic',
        sipPassword: 'synthetic-secret',
        sipCallerIDName: 'n',
        sipCallerIDNumber: 'n',
        debug: false,
        logLevel: LogLevel.none,
      ),
      null,
    );
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();
    expect(socket.sent.any((m) => m.contains('decline_push')), isTrue,
        reason: 'the decline login was sent');
    final methods = nativeCalls.map((c) => c.method).toList();
    final configured = methods.indexOf('configureSip');
    expect(configured, isNonNegative, reason: methods.toString());
    expect(methods.indexOf('resume', configured), greaterThan(configured),
        reason: methods.toString());
    // The declined pushed call is reported as an inbound call that ended
    // rejected (CALL_REJECTED), after the transport configure.
    expect(methods.indexOf('beginCall', configured), greaterThan(configured),
        reason: methods.toString());
    final ended =
        facts().where((f) => f['type'] == 'callEndedWithCause').toList();
    expect(ended, hasLength(1), reason: facts().toList().toString());
    expect(ended.single['reason'], 'rejected');
    expect(ended.single['cause'], 'CALL_REJECTED');
    expect(ended.single['answered'], isFalse);
    final action = facts()
        .where((f) => f['type'] == 'callAction' && f['action'] == 'decline');
    expect(action, hasLength(1));
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  group('E5: failed media setup ends the call', () {
    late TelnyxClient client;
    late List<Object> errors;
    late Call call;

    setUp(() {
      errors = <Object>[];
      client = TelnyxClient(connectivityChanges: () => const Stream.empty())
        ..onTelnyxError = errors.add;
      final socket = TxSocket('wss://example.test');
      final handler = CallHandler((_) {}, null);
      call = Call(socket, client, 'session', '', '', handler, () {}, false)
        ..callId = 'gum-failed';
      handler.call = call;
      client.calls['gum-failed'] = call;
      handler.changeState(CallState.newCall);
    });

    tearDown(() => client.dispose());

    test(
        'failCallForMediaSetupError emits the coded error, moves the call to '
        'the terminal error state with a single call_ended(failed) and '
        'removes it', () async {
      client.failCallForMediaSetupError(
        'gum-failed',
        PlatformException(code: 'NotAllowedError'),
      );
      await client.callReportV2Owner.capturedFrames();
      await pumpEventQueue();
      await client.callReportV2Owner.capturedFrames();

      expect(call.callState, CallState.error);
      expect(client.calls.containsKey('gum-failed'), isFalse);
      final ended =
          facts().where((f) => f['type'] == 'callEndedWithCause').toList();
      expect(ended, hasLength(1), reason: facts().toList().toString());
      expect(ended.single['reason'], 'failed');

      // The coded error (a denied permission classifies as 42001
      // MEDIA_MICROPHONE_PERMISSION_DENIED; the direct call here uses the
      // 42003 default) is stamped with the call's own handle and lands in
      // the call report.
      final errors = facts().where((f) => f['type'] == 'error').toList();
      expect(errors, hasLength(1), reason: facts().toList().toString());
      expect(errors.single['code'], '42003');
      expect(errors.single['call_handle'], 'native-call-lease');

      // A second teardown request (the async invite/accept catch) is a no-op.
      client.endCallForMediaSetupError('gum-failed');
      call.failLocallyForMediaSetupError();
      await client.callReportV2Owner.capturedFrames();
      expect(facts().where((f) => f['type'] == 'callEndedWithCause'),
          hasLength(1));
    });

    test('the default code is 42003 MEDIA_GET_USER_MEDIA_FAILED', () async {
      client.failCallForMediaSetupError('gum-failed', StateError('no device'));
      await pumpEventQueue();
      final coded = errors.whereType<TelnyxErrorEvent>().toList();
      // Structured errors are opt-in; when they are delivered the code is 42003.
      for (final e in coded) {
        expect(e.error.code, TelnyxErrorCodes.mediaGetUserMediaFailed);
      }
      expect(call.callState, CallState.error);
    });

    test(
        'a denied microphone permission classifies to 42001 '
        'MEDIA_MICROPHONE_PERMISSION_DENIED, the error lands in the call '
        'report and the call ends failed (E5)', () async {
      expect(
        classifyMediaErrorCode(PlatformException(code: 'NotAllowedError')),
        TelnyxErrorCodes.mediaMicrophonePermissionDenied,
      );
      client.failCallForMediaSetupError(
        'gum-failed',
        PlatformException(code: 'NotAllowedError'),
        errorCode: TelnyxErrorCodes.mediaMicrophonePermissionDenied,
      );
      await client.callReportV2Owner.capturedFrames();
      await pumpEventQueue();
      await client.callReportV2Owner.capturedFrames();
      final errors = facts().where((f) => f['type'] == 'error').toList();
      expect(errors, hasLength(1));
      expect(errors.single['code'], '42001');
      expect(errors.single['call_handle'], 'native-call-lease');
      final ended = endedFacts().single;
      expect(ended['reason'], 'failed');
      // JS hangup({initiator: 'sdk:media-error'}) before answer: the
      // pre-answer default cause USER_BUSY/17.
      expect(ended['initiator'], 'sdk:media-error');
      expect(ended['cause'], 'USER_BUSY');
      expect(ended['cause_code'], 17);
      expect(ended['answered'], isFalse);
    });
  });
}
