import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error_event.dart';
import 'package:telnyx_webrtc/peer/peer.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

class _FakeMediaStream extends Fake implements MediaStream {}

/// B3: every getUserMedia answer is reported as a V2 `media_permission`
/// for the call it was asked for, like JS `Peer._retrieveLocalStream` ->
/// `onMediaAccess` -> `SessionTelemetry.mediaAccess` (kind microphone,
/// granted, after_recovery, the platform error and the SDK code on denial).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final nativeCalls = <MethodCall>[];
  late TelnyxClient client;
  late Peer peer;
  late List<Object> errors;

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
    errors = <Object>[];
    client = TelnyxClient(connectivityChanges: () => const Stream.empty())
      ..onTelnyxError = errors.add;
    final socket = TxSocket('wss://example.test');
    final handler = CallHandler((_) {}, null);
    final call = Call(socket, client, 'session', '', '', handler, () {}, false)
      ..callId = 'gum-call';
    handler.call = call;
    client.calls['gum-call'] = call;
    handler.changeState(CallState.newCall);
    peer = Peer(socket, false, client, false, false);
  });

  tearDown(() {
    client.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Iterable<Map> facts() => nativeCalls
      .where((c) => c.method == 'submit')
      .expand((c) => (c.arguments as Map)['facts'] as List)
      .cast<Map>();

  List<Map> permissions() =>
      facts().where((f) => f['type'] == 'mediaPermission').toList();

  Future<void> settle() async {
    await client.callReportV2Owner.capturedFrames();
    await pumpEventQueue();
    await client.callReportV2Owner.capturedFrames();
  }

  PlatformException denied() =>
      PlatformException(code: 'NotAllowedError', message: 'permission denied');

  test('a granted getUserMedia reports media_permission granted for the call',
      () async {
    peer.getUserMediaOverride = (_) async => _FakeMediaStream();
    await peer.createStream('audio', callId: 'gum-call');
    await settle();

    final fact = permissions().single;
    expect(fact['call_handle'], 'native-call-lease');
    expect(fact['kind'], 'microphone');
    expect(fact['granted'], isTrue);
    expect(fact['after_recovery'], isFalse);
    expect(fact.containsKey('error'), isFalse);
    expect((fact['extra'] as Map)['constraints'], isA<Map>());
    expect(fact['timestamp'], isA<String>());
  });

  test(
      'a denied microphone reports media_permission granted:false with the '
      'platform error and 42001, before the coded error and call_ended',
      () async {
    peer.getUserMediaOverride = (_) async => throw denied();
    await expectLater(
      peer.createStream('audio', callId: 'gum-call'),
      throwsA(isA<PlatformException>()),
    );
    await settle();

    final fact = permissions().single;
    expect(fact['granted'], isFalse);
    expect(fact['after_recovery'], isFalse);
    expect(fact['error'], {
      'name': 'NotAllowedError',
      'message': 'permission denied',
      'code': '42001',
    });
    final types = facts().map((f) => f['type']).toList();
    final at = types.indexOf('mediaPermission');
    expect(types.indexOf('error', at), greaterThan(at), reason: '$types');
    expect(types.indexOf('callEndedWithCause', at), greaterThan(at));
  });

  test(
      'a flutter_webrtc String rejection reports the DOMException name, '
      'never the Dart type', () async {
    const raw = 'Unable to getUserMedia: getUserMedia(): DOMException, '
        'NotAllowedError';
    peer.getUserMediaOverride = (_) async => throw raw;
    await expectLater(
      peer.createStream('audio', callId: 'gum-call'),
      throwsA(anything),
    );
    await settle();

    final fact = permissions().single;
    expect(fact['granted'], isFalse);
    expect((fact['error'] as Map)['name'], 'NotAllowedError');
    expect((fact['error'] as Map)['message'], raw);
    expect((fact['error'] as Map)['code'], '42001');
  });

  test('the recovery retry reports a second answer with after_recovery',
      () async {
    client.applyStructuredConfigForTest(
      CredentialConfig(
        sipUser: 'user',
        sipPassword: 'pass',
        sipCallerIDName: 'name',
        sipCallerIDNumber: 'number',
        logLevel: LogLevel.none,
        debug: false,
        enableStructuredErrors: true,
        enableSignalingHealthMonitor: false,
        mediaPermissionsRecovery: MediaPermissionsRecoveryConfig(
          enabled: true,
          timeout: 25000,
        ),
      ),
    );
    var attempts = 0;
    peer.getUserMediaOverride = (_) async {
      if (++attempts == 1) throw denied();
      return _FakeMediaStream();
    };
    final future =
        peer.createStream('audio', isAnswer: true, callId: 'gum-call');
    await pumpEventQueue();
    await errors.whereType<TelnyxMediaRecoveryErrorEvent>().single.resume();
    await future;
    await settle();

    final answers = permissions();
    expect(answers, hasLength(2));
    expect(answers.first['granted'], isFalse);
    expect(answers.first['after_recovery'], isFalse);
    expect(answers.last['granted'], isTrue);
    expect(answers.last['after_recovery'], isTrue);
  });

  test('no media_permission fact where the bridge has no host events (iOS)',
      () async {
    client.callReportV2Owner.hostEventFacts = false;
    peer.getUserMediaOverride = (_) async => _FakeMediaStream();
    await peer.createStream('audio', callId: 'gum-call');
    await settle();
    expect(permissions(), isEmpty);
  });
}
