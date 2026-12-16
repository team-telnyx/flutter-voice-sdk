import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/model/push_notification.dart';
import 'package:telnyx_webrtc/model/tx_server_configuration.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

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
        callReportV2: options,
      );
}

PushMetaData pushMetaData({
  String callId = 'push-call',
  String? voiceSdkId = 'voice-push',
}) => PushMetaData.fromJson({
  'call_id': callId,
  if (voiceSdkId != null) 'voice_sdk_id': voiceSdkId,
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final nativeCalls = <MethodCall>[];
  setUp(() {
    // VSDK-1197 push/reconnect identity checks read SharedPreferences.
    SharedPreferences.setMockInitialValues({});
    // The merged reconnect-identity store resolves through the
    // secure-storage channel; an unmocked channel reply lands on the event
    // loop and can race the connect wiring. Make the storage deterministic,
    // as the VSDK-1317 suites do.
    ReconnectTokenStore.setSecureBackendForTesting(
      InMemorySecureReconnectStorage(),
    );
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
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  Future<List<Map>> facts() async {
    await Future<void>.delayed(Duration.zero);
    return nativeCalls
        .where((call) => call.method == 'submit')
        .expand((call) => (call.arguments as Map)['facts'] as List)
        .cast<Map>()
        .toList();
  }

  test(
    'push processing and attach observations share one telnyx_telemetry_push_id',
    () async {
      final socket = _Socket();
      final client = _ConnectedClient(
        const CallReportV2Options(captureOnly: true),
      )..txSocket = socket;
      await client.reportPushNotificationReceived(
        source: PushObservationSource.fcmCallback,
        voiceSdkId: 'voice-push',
        callId: 'push-call',
        appState: 'background',
      );
      client.handlePushNotification(
        pushMetaData(),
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
      final submitted = await facts();
      final pushNotifications = submitted
          .where((fact) => fact['type'] == 'pushNotification')
          .toList();
      final received = pushNotifications.firstWhere(
        (fact) => fact['stage'] == 'received',
        orElse: () => throw TestFailure('missing received'),
      );
      final processing = pushNotifications.firstWhere(
        (fact) => fact['stage'] == 'processing_started',
        orElse: () => throw TestFailure('missing processing_started'),
      );
      final attachment = submitted.firstWhere(
        (fact) => fact['type'] == 'pushAttachment',
      );
      expect(
        received['push']['pushId'],
        processing['push']['pushId'],
        reason: 'one push id per delivery carried through every observation',
      );
      expect(processing['push']['pushId'], attachment['push']['pushId']);
      expect(attachment['attemptId'], isNotEmpty);
      expect(attachment['stage'], 'started');
      expect(
        pushNotifications.any((fact) => fact['stage'] == 'processing_result'),
        isTrue,
      );
      client.dispose();
      await client.callReportV2Owner.capturedFrames();
    },
  );

  test(
    'decline push reports one declined call_action with the delivery push id',
    () async {
      final socket = _Socket();
      final client = _ConnectedClient(
        const CallReportV2Options(captureOnly: true),
      )..txSocket = socket;
      final declined = pushMetaData()..isDecline = true;
      client.handlePushNotification(
        declined,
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
      final submitted = await facts();
      final actions = submitted
          .where((fact) => fact['type'] == 'callAction')
          .where((fact) => fact['action'] == 'decline')
          .toList();
      expect(actions, hasLength(1));
      expect(actions.single['interactionSource'], 'sdk_api');
      expect(
        actions.single['push']['pushId'],
        submitted
            .where((f) => f['type'] == 'pushNotification')
            .last['push']['pushId'],
      );
      client.dispose();
      await client.callReportV2Owner.capturedFrames();
    },
  );

  test(
    'a failing push observation is retried and never parks the reporting owner',
    () async {
      final socket = _Socket();
      final client = _ConnectedClient(
        const CallReportV2Options(captureOnly: true),
      )..txSocket = socket;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'configure') return 'owner';
            if (call.method == 'submit')
              throw PlatformException(code: 'unsupported');
            if (call.method == 'capturedFrames') return <String>[];
            return null;
          });
      client.reportPushRegistration(state: 'token_available', provider: 'fcm');
      await Future<void>.delayed(Duration.zero);
      expect(
        client.callReportV2Owner.enabled,
        isTrue,
        reason: 'a non-critical rejection must not shut the owner down',
      );
      expect(
        client.callReportV2Owner.rejectedOperations,
        0,
        reason: 'a failed submission stays queued for retry instead of being dropped at once',
      );
      client.dispose();
      await client.callReportV2Owner.capturedFrames();
    },
  );

  test(
    'an explicit DEV server configuration retargets the telemetry owner',
    () async {
      final socket = _Socket();
      final client = _ConnectedClient(
        const CallReportV2Options(captureOnly: true),
      )..txSocket = socket;
      client.setServerConfiguration(TxServerConfiguration.development());
      await Future<void>.delayed(Duration.zero);
      final configureCalls = nativeCalls.where((c) => c.method == 'configure');
      expect(configureCalls.last.arguments['environment'], 'development');
      client.dispose();
      await client.callReportV2Owner.capturedFrames();
    },
  );

  test(
    'answer from push reports the call_action with the delivery push id',
    () async {
      final socket = _Socket();
      final client = _ConnectedClient(
        const CallReportV2Options(captureOnly: true),
      )..txSocket = socket;
      client.onSocketMessageReceived = (_) {};
      final handler = CallHandler((_) {}, null);
      final call = Call(
        socket,
        client,
        'session',
        '',
        '',
        handler,
        () {},
        false,
      )..callId = 'push-call';
      handler.call = call;
      client.calls['push-call'] = call;
      client.reportPushRegistration(state: 'token_available', provider: 'fcm');
      await client.reportCallNotificationAction(
        action: 'answer',
        surface: 'ios_callkit',
        uiOwner: 'system_callkit',
        observationSource: 'host_ui',
        callId: 'push-call',
        voiceSdkId: 'voice-push',
      );
      final submitted = await facts();
      final action = submitted.firstWhere(
        (fact) => fact['type'] == 'callNotification',
        orElse: () => throw TestFailure('missing call_notification'),
      );
      expect(action['stage'], 'action');
      expect(action['action'], 'answer');
      expect(action['observationSource'], 'host_ui');
      expect(action['push']['pushId'], isNotEmpty);
      expect(
        action['callHandle'],
        'native-call-lease',
        reason: 'surface observations attribute to the correlated call',
      );
      client.dispose();
      await client.callReportV2Owner.capturedFrames();
    },
  );

  test('push registration announcement dedupes per observed state', () async {
    final socket = _Socket();
    final client = _ConnectedClient(
      const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;
    final config = CredentialConfig(
      sipUser: 'synthetic',
      sipPassword: 'synthetic-secret',
      notificationToken: 'fcm-token',
      sipCallerIDName: 'n',
      sipCallerIDNumber: 'n',
      debug: false,
      logLevel: LogLevel.none,
    );
    client.credentialLogin(config);
    client.credentialLogin(config);
    final submitted = await facts();
    expect(
      submitted
          .where(
            (fact) =>
                fact['type'] == 'pushRegistration' &&
                fact['state'] == 'configured',
          )
          .length,
      1,
      reason: 'the same observed registration state is reported once',
    );
    expect(
      jsonEncode(
        submitted.where((fact) => fact['type'] == 'pushRegistration').first,
      ),
      isNot(contains('token')),
    );
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test(
    'every push-family observation carrying a push context is complete',
    () async {
      final socket = _Socket();
      final client = _ConnectedClient(
        const CallReportV2Options(captureOnly: true),
      )..txSocket = socket;
      client.onSocketMessageReceived = (_) {};
      final handler = CallHandler((_) {}, null);
      final call = Call(
        socket,
        client,
        'session',
        '',
        '',
        handler,
        () {},
        false,
      )..callId = 'push-call';
      handler.call = call;
      client.calls['push-call'] = call;
      await client.reportPushNotificationReceived(
        source: PushObservationSource.fcmCallback,
        voiceSdkId: 'voice-push',
        callId: 'push-call',
        messageKind: 'incoming_call',
        appState: 'background',
      );
      client.handlePushNotification(
        pushMetaData(),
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
      await client.reportCallNotificationRemovalRequested(
        surface: 'android_notification',
        uiOwner: 'flutter_callkit_incoming',
        reason: 'call_missed',
        voiceSdkId: 'voice-push',
        callId: 'push-call',
      );
      final submitted = await facts();
      const families = {
        'pushNotification',
        'callNotification',
        'pushAttachment',
        'callAction',
      };
      final withContext = submitted
          .where((fact) => families.contains(fact['type']))
          .where((fact) => fact['push'] != null)
          .toList();
      expect(withContext, isNotEmpty);
      for (final fact in withContext) {
        final push = fact['push'] as Map;
        expect(
          push['pushId'],
          isNotEmpty,
          reason: '${fact['type']} must carry a complete push_id',
        );
        expect(
          push['provider'],
          anyOf('fcm', 'apns'),
          reason: '${fact['type']} must carry the delivery provider',
        );
        expect(
          push['channel'],
          anyOf('fcm_data', 'fcm_notification', 'apns_voip', 'apns_alert'),
          reason: '${fact['type']} must carry the delivery channel',
        );
        expect(
          push['messageKind'],
          isNotEmpty,
          reason: '${fact['type']} must carry the delivery message_kind',
        );
      }
      // The received and processing_started stages are both reported for the
      // same delivery, and one delivery keeps one push id end to end.
      final pushNotifications = withContext
          .where((fact) => fact['type'] == 'pushNotification')
          .toList();
      expect(
        pushNotifications
            .where((fact) => fact['stage'] == 'received')
            .length,
        1,
      );
      expect(
        pushNotifications
            .where((fact) => fact['stage'] == 'processing_started')
            .length,
        1,
      );
      final pushIds = pushNotifications
          .map((fact) => (fact['push'] as Map)['pushId'])
          .toSet();
      expect(pushIds, hasLength(1));
      client.dispose();
      await client.callReportV2Owner.capturedFrames();
    },
  );
}
