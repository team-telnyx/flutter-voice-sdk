import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/push_notification.dart';
import 'package:telnyx_webrtc/services/incoming_push_id_store.dart';
import 'package:telnyx_webrtc/services/pending_push_receipt.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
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

CredentialConfig credentialConfig() => CredentialConfig(
      sipUser: 'synthetic',
      sipPassword: 'synthetic-secret',
      sipCallerIDName: 'n',
      sipCallerIDNumber: 'n',
      debug: false,
      logLevel: LogLevel.none,
    );

DateTime _at(String iso) => DateTime.parse(iso);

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

  Future<List<Map>> submittedPushFamilies() async {
    const families = {
      'pushNotification',
      'callNotification',
      'pushAttachment',
      'callAction',
      'pushDiagnostic',
    };
    return (await facts())
        .where((fact) => families.contains(fact['type']))
        .toList();
  }

  test('the store keeps one mapping per call, bounded and oldest-evicted',
      () async {
    for (var i = 0; i < 34; i++) {
      await IncomingPushIdStore.recordIncomingPushId(
        callId: 'call-$i',
        pushId: 'incoming-$i',
      );
    }
    expect(
      await IncomingPushIdStore.incomingPushIdForCall('call-0'),
      isNull,
      reason: 'the cap evicts the oldest mappings first',
    );
    expect(await IncomingPushIdStore.incomingPushIdForCall('call-1'), isNull);
    expect(
      await IncomingPushIdStore.incomingPushIdForCall('call-2'),
      'incoming-2',
    );
    expect(
      await IncomingPushIdStore.incomingPushIdForCall('call-33'),
      'incoming-33',
    );
  });

  test('a mapping survives a fresh read and expires after the ttl', () async {
    await IncomingPushIdStore.recordIncomingPushId(
      callId: 'call-live',
      pushId: 'incoming-live',
    );
    expect(
      await IncomingPushIdStore.incomingPushIdForCall('call-live'),
      'incoming-live',
      reason: 'the mapping is reloaded from storage before every read',
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'telnyx-incoming-push-ids',
      jsonEncode([
        {
          'call_id': 'call-expired',
          'push_id': 'incoming-expired',
          'recorded_at_ms': DateTime.now().millisecondsSinceEpoch -
              (IncomingPushIdStore.ttl.inMilliseconds + 1000),
        },
        {
          'call_id': 'call-fresh',
          'push_id': 'incoming-fresh',
          'recorded_at_ms': DateTime.now().millisecondsSinceEpoch,
        },
      ]),
    );
    expect(
      await IncomingPushIdStore.incomingPushIdForCall('call-expired'),
      isNull,
      reason: 'a mapping older than the ttl is dropped',
    );
    expect(
      await IncomingPushIdStore.incomingPushIdForCall('call-fresh'),
      'incoming-fresh',
    );
  });

  test('an already mapped call keeps its recorded incoming push id', () async {
    await IncomingPushIdStore.recordIncomingPushId(
      callId: 'call-a',
      pushId: 'incoming-first',
    );
    await IncomingPushIdStore.recordIncomingPushId(
      callId: 'call-a',
      pushId: 'incoming-second',
    );
    expect(
      await IncomingPushIdStore.incomingPushIdForCall('call-a'),
      'incoming-first',
      reason: 'the first incoming_call delivery is the correlation target',
    );
  });

  test(
      'a missed push_notification.received with a known mapping carries extra.incoming_push_id',
      () async {
    await IncomingPushIdStore.recordIncomingPushId(
      callId: 'push-call',
      pushId: 'incoming-known',
    );
    final socket = _Socket();
    final client = _ConnectedClient(
      const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;

    await client.reportPushNotificationReceived(
      source: PushObservationSource.fcmCallback,
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: TelnyxV2PushVocabulary.messageKindMissedCall,
      appState: 'background',
      extra: const {'observed_via': 'test'},
    );
    final submitted = await submittedPushFamilies();
    final received = submitted.firstWhere(
      (fact) =>
          fact['type'] == 'pushNotification' && fact['stage'] == 'received',
      orElse: () => throw TestFailure('missing received'),
    );
    expect(received['push']['messageKind'], 'missed_call');
    expect(
      received['extra'],
      <String, Object?>{
        'observed_via': 'test',
        extraIncomingPushIdKey: 'incoming-known',
      },
      reason: 'the cleanup observation correlates to the incoming delivery '
          'without dropping existing extra keys',
    );
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test('an answered_elsewhere observation carries the correlated id too',
      () async {
    await IncomingPushIdStore.recordIncomingPushId(
      callId: 'push-call',
      pushId: 'incoming-known',
    );
    final socket = _Socket();
    final client = _ConnectedClient(
      const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;

    await client.reportPushNotificationReceived(
      source: PushObservationSource.fcmCallback,
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: TelnyxV2PushVocabulary.messageKindAnsweredElsewhere,
    );
    final submitted = await submittedPushFamilies();
    final received = submitted.firstWhere(
      (fact) =>
          fact['type'] == 'pushNotification' && fact['stage'] == 'received',
      orElse: () => throw TestFailure('missing received'),
    );
    expect(
      received['extra'],
      <String, Object?>{extraIncomingPushIdKey: 'incoming-known'},
    );
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test(
      'a missed push_notification.received without a mapping carries no extra.incoming_push_id',
      () async {
    final socket = _Socket();
    final client = _ConnectedClient(
      const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;

    await client.reportPushNotificationReceived(
      source: PushObservationSource.fcmCallback,
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: TelnyxV2PushVocabulary.messageKindMissedCall,
    );
    final submitted = await submittedPushFamilies();
    final received = submitted.firstWhere(
      (fact) =>
          fact['type'] == 'pushNotification' && fact['stage'] == 'received',
      orElse: () => throw TestFailure('missing received'),
    );
    expect(
      received['extra'],
      isNull,
      reason: 'an unknown mapping must never be synthesized',
    );
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test('observations of the incoming delivery itself stay unmarked', () async {
    await TelnyxClient.recordBackgroundPushReceipt(
      pushId: 'incoming-unmarked',
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: TelnyxV2PushVocabulary.messageKindIncomingCall,
      provider: TelnyxV2PushVocabulary.providerFcm,
      channel: TelnyxV2PushVocabulary.channelFcmData,
      receivedAt: _at('2026-12-03T10:00:00.000Z'),
    );
    expect(
      await IncomingPushIdStore.incomingPushIdForCall('push-call'),
      'incoming-unmarked',
      reason: 'the incoming delivery id is recorded at receipt time',
    );
    final socket = _Socket();
    final client = _ConnectedClient(
      const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;

    await client.reportPushNotificationReceived(
      source: PushObservationSource.fcmCallback,
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: TelnyxV2PushVocabulary.messageKindIncomingCall,
      appState: 'background',
    );
    final submitted = await submittedPushFamilies();
    final received = submitted.firstWhere(
      (fact) =>
          fact['type'] == 'pushNotification' && fact['stage'] == 'received',
      orElse: () => throw TestFailure('missing received'),
    );
    expect(received['push']['pushId'], 'incoming-unmarked');
    expect(
      received['extra'],
      isNull,
      reason: 'the incoming delivery is not a cleanup delivery',
    );
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test(
      'a removal recorded under the incoming delivery id replays without extra.incoming_push_id',
      () async {
    // The demo's background isolate records the missed-call receipt under the
    // call's incoming delivery id when it is still pending.
    await TelnyxClient.recordBackgroundPushReceipt(
      pushId: 'incoming-same',
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: TelnyxV2PushVocabulary.messageKindIncomingCall,
      provider: TelnyxV2PushVocabulary.providerFcm,
      channel: TelnyxV2PushVocabulary.channelFcmData,
      receivedAt: _at('2026-12-03T10:20:00.000Z'),
    );
    await TelnyxClient.recordBackgroundPushReceipt(
      pushId: 'incoming-same',
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: TelnyxV2PushVocabulary.messageKindMissedCall,
      provider: TelnyxV2PushVocabulary.providerFcm,
      channel: TelnyxV2PushVocabulary.channelFcmData,
      receivedAt: _at('2026-12-03T10:21:00.000Z'),
      removalRequestedAt: _at('2026-12-03T10:21:00.010Z'),
      removalReason: 'call_missed',
    );
    final socket = _Socket();
    final client = _ConnectedClient(
      const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;

    await client.handlePushNotification(
      PushMetaData.fromJson({
        'call_id': 'push-call',
        'voice_sdk_id': 'voice-push',
      }),
      credentialConfig(),
      null,
    );
    final submitted = await submittedPushFamilies();
    final removal = submitted.firstWhere(
      (fact) =>
          fact['type'] == 'callNotification' &&
          fact['stage'] == 'removal_requested',
      orElse: () => throw TestFailure('missing removal_requested'),
    );
    expect(removal['push']['pushId'], 'incoming-same');
    expect(removal['push']['messageKind'], 'missed_call');
    expect(
      removal['extra'],
      isNull,
      reason: 'the removal is the incoming delivery itself; nothing to add',
    );
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test(
      'a missed receipt replayed with its own push id carries extra.incoming_push_id',
      () async {
    // The incoming delivery was recorded (and its pending receipt consumed)
    // before the missed push arrived in a new isolate: the mapping survives,
    // the missed receipt keeps its own push id.
    await TelnyxClient.recordBackgroundPushReceipt(
      pushId: 'incoming-orig',
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: TelnyxV2PushVocabulary.messageKindIncomingCall,
      provider: TelnyxV2PushVocabulary.providerFcm,
      channel: TelnyxV2PushVocabulary.channelFcmData,
      receivedAt: _at('2026-12-03T10:30:00.000Z'),
    );
    await PendingPushReceiptStore.takeForCall('push-call');
    await TelnyxClient.recordBackgroundPushReceipt(
      pushId: 'missed-own',
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: TelnyxV2PushVocabulary.messageKindMissedCall,
      provider: TelnyxV2PushVocabulary.providerFcm,
      channel: TelnyxV2PushVocabulary.channelFcmData,
      receivedAt: _at('2026-12-03T10:31:00.000Z'),
      removalRequestedAt: _at('2026-12-03T10:31:00.010Z'),
      removalResultAt: _at('2026-12-03T10:31:00.030Z'),
      removalReason: 'call_missed',
      removalSucceeded: true,
    );
    final socket = _Socket();
    final client = _ConnectedClient(
      const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;

    await client.replayPendingPushReceipts();
    final submitted = await submittedPushFamilies();
    final withMissedKind = submitted
        .where(
          (fact) => (fact['push'] as Map?)?['messageKind'] == 'missed_call',
        )
        .toList();
    expect(
      withMissedKind,
      hasLength(3),
      reason: 'received, removal_requested and removal_result replay',
    );
    for (final fact in withMissedKind) {
      expect(
        (fact['push'] as Map)['pushId'],
        'missed-own',
        reason: 'the cleanup push keeps its own push id',
      );
      expect(
        fact['extra'],
        <String, Object?>{extraIncomingPushIdKey: 'incoming-orig'},
        reason: '${fact['stage']} correlates to the incoming delivery',
      );
    }
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test('the recorded mapping is written when a delivery is minted in-process',
      () async {
    final socket = _Socket();
    final client = _ConnectedClient(
      const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;
    // The PushKit/foreground path mints the incoming delivery when the SDK
    // first processes the payload; no background receipt exists.
    await client.reportCallNotificationPresentationRequested(
      surface: 'ios_callkit',
      uiOwner: 'system_callkit',
      observationSource: 'notification_api',
      voiceSdkId: 'voice-mint',
      callId: 'push-mint',
    );
    await Future<void>.delayed(Duration.zero);
    expect(
      await IncomingPushIdStore.incomingPushIdForCall('push-mint'),
      isNotNull,
      reason: 'the minted incoming delivery id is persisted for the call',
    );
    final storedId = await IncomingPushIdStore.incomingPushIdForCall(
      'push-mint',
    );
    final submitted = await submittedPushFamilies();
    final requested = submitted.firstWhere(
      (fact) =>
          fact['type'] == 'callNotification' &&
          fact['stage'] == 'presentation_requested',
      orElse: () => throw TestFailure('missing presentation_requested'),
    );
    expect(requested['push']['pushId'], storedId);
    expect(
      requested['extra'],
      isNull,
      reason: 'the incoming delivery is not a cleanup delivery',
    );
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });
}
