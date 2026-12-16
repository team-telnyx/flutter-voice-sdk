import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/push_notification.dart';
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

PushMetaData pushMetaData({
  String callId = 'push-call',
  String? voiceSdkId = 'voice-push',
}) =>
    PushMetaData.fromJson({
      'call_id': callId,
      if (voiceSdkId != null) 'voice_sdk_id': voiceSdkId,
    });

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

  test(
    'background receipt is replayed once with its own push id and timestamps',
    () async {
      await TelnyxClient.recordBackgroundPushReceipt(
        pushId: 'bg-push-1',
        voiceSdkId: 'voice-push',
        callId: 'push-call',
        messageKind: 'incoming_call',
        provider: 'fcm',
        channel: 'fcm_data',
        receivedAt: _at('2026-12-03T10:00:00.000Z'),
        presentationRequestedAt: _at('2026-12-03T10:00:00.020Z'),
        presentationResultAt: _at('2026-12-03T10:00:00.045Z'),
        presentationSucceeded: true,
        presentationDurationMs: 25.0,
      );
      final socket = _Socket();
      final client = _ConnectedClient(
        const CallReportV2Options(captureOnly: true),
      )..txSocket = socket;

      await client.handlePushNotification(
        pushMetaData(),
        credentialConfig(),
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
      expect(received['timestamp'], '2026-12-03T10:00:00.000Z');
      expect(received['observationSource'], 'fcm_callback');
      expect(received['appState'], 'background');
      expect(received['push']['pushId'], 'bg-push-1');
      expect(received['push']['provider'], 'fcm');
      expect(received['push']['channel'], 'fcm_data');
      expect(received['push']['messageKind'], 'incoming_call');

      final requested = submitted.firstWhere(
        (fact) =>
            fact['type'] == 'callNotification' &&
            fact['stage'] == 'presentation_requested',
        orElse: () => throw TestFailure('missing presentation_requested'),
      );
      expect(requested['timestamp'], '2026-12-03T10:00:00.020Z');
      expect(requested['surface'], 'android_notification');
      expect(requested['uiOwner'], 'host_app');
      expect(requested['push']['pushId'], 'bg-push-1');

      final result = submitted.firstWhere(
        (fact) =>
            fact['type'] == 'callNotification' &&
            fact['stage'] == 'presentation_result',
        orElse: () => throw TestFailure('missing presentation_result'),
      );
      expect(result['timestamp'], '2026-12-03T10:00:00.045Z');
      expect(result['outcome'], 'succeeded');
      expect(result['durationMs'], 25.0);
      expect(result['push']['pushId'], 'bg-push-1');

      final processing = pushNotifications.firstWhere(
        (fact) => fact['stage'] == 'processing_started',
        orElse: () => throw TestFailure('missing processing_started'),
      );
      expect(
        processing['push']['pushId'],
        'bg-push-1',
        reason: 'the replayed receipt push id is reused for the delivery',
      );
      expect(
        submitted.indexWhere(
          (fact) =>
              fact['type'] == 'pushNotification' && fact['stage'] == 'received',
        ),
        lessThan(
          submitted.indexWhere(
            (fact) =>
                fact['type'] == 'pushNotification' &&
                fact['stage'] == 'processing_started',
          ),
        ),
        reason: 'the receipt observation precedes the SDK handoff',
      );

      // A receipt is consumed exactly once: re-processing the same call's
      // push must not replay the same delivery again.
      await client.handlePushNotification(
        pushMetaData(),
        credentialConfig(),
        null,
      );
      final resubmitted = await facts();
      expect(
        resubmitted
            .where((fact) => fact['type'] == 'pushNotification')
            .where((fact) => fact['stage'] == 'received')
            .length,
        1,
      );
      client.dispose();
      await client.callReportV2Owner.capturedFrames();
    },
  );

  test('the replayed receipt push id is adopted by every later report', () async {
    await TelnyxClient.recordBackgroundPushReceipt(
      pushId: 'bg-push-adopt',
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: 'incoming_call',
      provider: 'fcm',
      channel: 'fcm_data',
      receivedAt: _at('2026-12-03T10:07:00.000Z'),
      presentationRequestedAt: _at('2026-12-03T10:07:00.020Z'),
      presentationResultAt: _at('2026-12-03T10:07:00.045Z'),
      presentationSucceeded: true,
    );
    final socket = _Socket();
    final client = _ConnectedClient(
      const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;

    // The host_ui call_notification action reported from the CallKit accept
    // event fires before handlePushNotification processes the push payload;
    // it must adopt the background receipt's push id.
    await client.reportCallNotificationAction(
      action: 'answer',
      surface: 'android_notification',
      uiOwner: 'host_app',
      observationSource: 'host_ui',
      voiceSdkId: 'voice-push',
      callId: 'push-call',
    );
    await client.handlePushNotification(
      pushMetaData(),
      credentialConfig(),
      null,
    );
    // Reports that follow the push handoff stay on the same delivery id.
    await client.reportCallAction(
      action: 'end',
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
    expect(
      withContext.map((fact) => fact['push']['pushId']).toSet(),
      {'bg-push-adopt'},
      reason: 'one push id per delivery, from the replay through later reports',
    );
    final action = submitted.firstWhere(
      (fact) => fact['type'] == 'callNotification' && fact['stage'] == 'action',
      orElse: () => throw TestFailure('missing surface action'),
    );
    expect(action['push']['pushId'], 'bg-push-adopt');
    final received = submitted.firstWhere(
      (fact) =>
          fact['type'] == 'pushNotification' && fact['stage'] == 'received',
      orElse: () => throw TestFailure('missing received'),
    );
    expect(received['timestamp'], '2026-12-03T10:07:00.000Z');
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test('an expired receipt is dropped, not replayed', () async {
    await PendingPushReceiptStore.record(
      PendingPushReceipt(
        pushId: 'bg-expired',
        voiceSdkId: 'voice-push',
        callId: 'push-call',
        messageKind: 'incoming_call',
        provider: 'fcm',
        channel: 'fcm_data',
        receivedAtIso: '2026-12-03T10:00:00.000Z',
        recordedAtMs: DateTime.now().millisecondsSinceEpoch -
            (PendingPushReceiptStore.ttl.inMilliseconds + 1000),
      ),
    );
    final socket = _Socket();
    final client = _ConnectedClient(
      const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;

    await client.handlePushNotification(
        pushMetaData(), credentialConfig(), null);
    final submitted = await facts();
    expect(
      submitted.any(
        (fact) => fact['push'] is Map && fact['push']['pushId'] == 'bg-expired',
      ),
      isFalse,
      reason: 'a stale receipt must not be replayed',
    );
    final processing = submitted.firstWhere(
      (fact) =>
          fact['type'] == 'pushNotification' &&
          fact['stage'] == 'processing_started',
      orElse: () => throw TestFailure('missing processing_started'),
    );
    expect(processing['push']['pushId'], isNot('bg-expired'));
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test('a missed-call receipt replays the removal request', () async {
    await TelnyxClient.recordBackgroundPushReceipt(
      pushId: 'bg-missed-1',
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: 'missed_call',
      provider: 'fcm',
      channel: 'fcm_data',
      receivedAt: _at('2026-12-03T10:05:00.000Z'),
      removalRequestedAt: _at('2026-12-03T10:05:00.010Z'),
      removalReason: 'call_missed',
    );
    final socket = _Socket();
    final client = _ConnectedClient(
      const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;

    await client.handlePushNotification(
        pushMetaData(), credentialConfig(), null);
    final submitted = await facts();
    final removal = submitted.firstWhere(
      (fact) =>
          fact['type'] == 'callNotification' &&
          fact['stage'] == 'removal_requested',
      orElse: () => throw TestFailure('missing removal_requested'),
    );
    expect(removal['timestamp'], '2026-12-03T10:05:00.010Z');
    expect(removal['reason'], 'call_missed');
    expect(removal['surface'], 'android_notification');
    expect(removal['uiOwner'], 'host_app');
    expect(removal['push']['pushId'], 'bg-missed-1');

    final received = submitted.firstWhere(
      (fact) =>
          fact['type'] == 'pushNotification' && fact['stage'] == 'received',
      orElse: () => throw TestFailure('missing received'),
    );
    expect(received['push']['pushId'], 'bg-missed-1');
    expect(received['push']['messageKind'], 'missed_call');
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test('the store keeps one entry per call, bounded and TTL-pruned', () async {
    for (var i = 0; i < 10; i++) {
      await PendingPushReceiptStore.record(
        PendingPushReceipt(
          pushId: 'bg-$i',
          callId: 'call-$i',
          messageKind: 'incoming_call',
          recordedAtMs: DateTime.now().millisecondsSinceEpoch + i,
        ),
      );
    }
    // The cap drops the oldest entries first; call-0 and call-1 are gone.
    expect(await PendingPushReceiptStore.takeForCall('call-0'), isEmpty);
    expect(await PendingPushReceiptStore.takeForCall('call-1'), isEmpty);
    final take = await PendingPushReceiptStore.takeForCall('call-2');
    expect(take.single.pushId, 'bg-2');
    // A second take of the same call finds nothing.
    expect(await PendingPushReceiptStore.takeForCall('call-2'), isEmpty);
    // Only the 7 newest entries beyond the cap and the taken one remain.
    final remaining = <PendingPushReceipt>[];
    for (var i = 3; i < 10; i++) {
      remaining.addAll(await PendingPushReceiptStore.takeForCall('call-$i'));
    }
    expect(remaining.length, 7);
    expect(
      remaining.map((entry) => entry.pushId),
      containsAll(<String>['bg-3', 'bg-9']),
    );
  });

  test('two concurrent replay triggers submit the delivery exactly once',
      () async {
    await TelnyxClient.recordBackgroundPushReceipt(
      pushId: 'bg-race-1',
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: 'incoming_call',
      provider: 'fcm',
      channel: 'fcm_data',
      receivedAt: _at('2026-12-03T10:09:00.000Z'),
      presentationRequestedAt: _at('2026-12-03T10:09:00.020Z'),
      presentationResultAt: _at('2026-12-03T10:09:00.045Z'),
      presentationSucceeded: true,
      presentationDurationMs: 25.0,
    );
    final socket = _Socket();
    final client = _ConnectedClient(
      const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;

    await Future.wait(<Future<void>>[
      // The host report path and the SDK push-processing path can run while a
      // consume is still in flight; the delivery must still be replayed once.
      client.reportPushNotificationReceived(
        source: PushObservationSource.fcmCallback,
        voiceSdkId: 'voice-push',
        callId: 'push-call',
        appState: 'background',
      ),
      client.reportCallNotificationPresentationRequested(
        surface: 'android_notification',
        uiOwner: 'host_app',
        voiceSdkId: 'voice-push',
        callId: 'push-call',
      ),
    ]);

    final submitted = await facts();
    final replayedReceived = submitted
        .where((fact) => fact['type'] == 'pushNotification')
        .where((fact) => fact['stage'] == 'received')
        .where(
          (fact) => fact['timestamp'] == '2026-12-03T10:09:00.000Z',
        )
        .toList();
    expect(
      replayedReceived.single['push']['pushId'],
      'bg-race-1',
      reason: 'one replay of the background delivery, not two',
    );
    final replayedRequested = submitted
        .where(
          (fact) =>
              fact['type'] == 'callNotification' &&
              fact['stage'] == 'presentation_requested' &&
              fact['timestamp'] == '2026-12-03T10:09:00.020Z',
        )
        .toList();
    expect(replayedRequested, hasLength(1));
    final replayedResult = submitted
        .where(
          (fact) =>
              fact['type'] == 'callNotification' &&
              fact['stage'] == 'presentation_result' &&
              fact['timestamp'] == '2026-12-03T10:09:00.045Z',
        )
        .toList();
    expect(replayedResult, hasLength(1));
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test('a push id handed back by the store is still replayed only once',
      () async {
    Future<void> recordTwice(String callId) async {
      await TelnyxClient.recordBackgroundPushReceipt(
        pushId: 'bg-twice-1',
        voiceSdkId: 'voice-push',
        callId: callId,
        messageKind: 'incoming_call',
        provider: 'fcm',
        channel: 'fcm_data',
        receivedAt: _at('2026-12-03T10:11:00.000Z'),
        presentationRequestedAt: _at('2026-12-03T10:11:00.020Z'),
        presentationResultAt: _at('2026-12-03T10:11:00.045Z'),
        presentationSucceeded: true,
      );
    }

    // The same delivery recorded under a second call id — as if a
    // background-isolate write landed again after the main isolate consumed
    // the first entry.
    await recordTwice('call-a');
    final socket = _Socket();
    final client = _ConnectedClient(
      const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;
    await client.handlePushNotification(
      pushMetaData(callId: 'call-a'),
      credentialConfig(),
      null,
    );
    await recordTwice('call-b');
    await client.handlePushNotification(
      pushMetaData(callId: 'call-b'),
      credentialConfig(),
      null,
    );

    final submitted = await facts();
    final replayedReceived = submitted
        .where((fact) => fact['type'] == 'pushNotification')
        .where((fact) => fact['stage'] == 'received')
        .where((fact) => fact['timestamp'] == '2026-12-03T10:11:00.000Z')
        .toList();
    expect(
      replayedReceived.map((fact) => fact['push']['pushId']).toSet(),
      {'bg-twice-1'},
      reason: 'the same push id must not be replayed twice',
    );
    expect(replayedReceived, hasLength(1));
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test('an incoming receipt and its missed-call removal coexist', () async {
    await TelnyxClient.recordBackgroundPushReceipt(
      pushId: 'bg-co-1',
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: 'incoming_call',
      provider: 'fcm',
      channel: 'fcm_data',
      receivedAt: _at('2026-12-03T10:22:00.000Z'),
      presentationRequestedAt: _at('2026-12-03T10:22:00.020Z'),
      presentationResultAt: _at('2026-12-03T10:22:00.045Z'),
      presentationSucceeded: true,
    );
    expect(
      await TelnyxClient.pendingIncomingPushIdForCall('push-call'),
      'bg-co-1',
      reason: 'the missed-call record adopts the incoming delivery id',
    );
    expect(
      await TelnyxClient.pendingIncomingPushIdForCall('other-call'),
      isNull,
    );
    await TelnyxClient.recordBackgroundPushReceipt(
      pushId: 'bg-co-1',
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: 'missed_call',
      provider: 'fcm',
      channel: 'fcm_data',
      receivedAt: _at('2026-12-03T10:23:00.000Z'),
      removalRequestedAt: _at('2026-12-03T10:23:00.010Z'),
      removalResultAt: _at('2026-12-03T10:23:00.030Z'),
      removalReason: 'call_missed',
      removalSucceeded: true,
      removalDurationMs: 20.0,
    );
    final taken = await PendingPushReceiptStore.takeForCall('push-call');
    expect(
      taken.map((entry) => entry.messageKind).toList(),
      <String>['incoming_call', 'missed_call'],
      reason: 'the incoming delivery and its removal are both pending',
    );
    expect(taken.map((entry) => entry.pushId).toSet(), {'bg-co-1'});
    expect(await PendingPushReceiptStore.takeForCall('push-call'), isEmpty);
  });

  test('pending receipts no call consumed are replayed once on flush',
      () async {
    await TelnyxClient.recordBackgroundPushReceipt(
      pushId: 'bg-flush-1',
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: 'incoming_call',
      provider: 'fcm',
      channel: 'fcm_data',
      receivedAt: _at('2026-12-03T10:24:00.000Z'),
      presentationRequestedAt: _at('2026-12-03T10:24:00.020Z'),
      presentationResultAt: _at('2026-12-03T10:24:00.045Z'),
      presentationSucceeded: true,
    );
    // The missed-call removal is recorded under the delivery's incoming id.
    await TelnyxClient.recordBackgroundPushReceipt(
      pushId: 'bg-flush-1',
      voiceSdkId: 'voice-push',
      callId: 'push-call',
      messageKind: 'missed_call',
      provider: 'fcm',
      channel: 'fcm_data',
      receivedAt: _at('2026-12-03T10:25:00.000Z'),
      removalRequestedAt: _at('2026-12-03T10:25:00.010Z'),
      removalResultAt: _at('2026-12-03T10:25:00.030Z'),
      removalReason: 'call_missed',
      removalSucceeded: true,
      removalDurationMs: 20.0,
    );
    final socket = _Socket();
    final client = _ConnectedClient(
      const CallReportV2Options(captureOnly: true),
    )..txSocket = socket;

    await client.replayPendingPushReceipts();

    final submitted = await facts();
    final withContext = submitted.where((fact) => fact['push'] != null);
    expect(
      withContext.map((fact) => fact['push']['pushId']).toSet(),
      {'bg-flush-1'},
      reason: 'one delivery, one correlation id',
    );
    final received = submitted
        .where(
          (fact) =>
              fact['type'] == 'pushNotification' &&
              fact['stage'] == 'received' &&
              fact['timestamp'] == '2026-12-03T10:24:00.000Z',
        )
        .toList();
    expect(received.single['push']['messageKind'], 'incoming_call');
    final requested = submitted.firstWhere(
      (fact) =>
          fact['type'] == 'callNotification' &&
          fact['stage'] == 'presentation_requested',
      orElse: () => throw TestFailure('missing presentation_requested'),
    );
    expect(requested['timestamp'], '2026-12-03T10:24:00.020Z');
    final presented = submitted.firstWhere(
      (fact) =>
          fact['type'] == 'callNotification' &&
          fact['stage'] == 'presentation_result',
      orElse: () => throw TestFailure('missing presentation_result'),
    );
    expect(presented['timestamp'], '2026-12-03T10:24:00.045Z');
    final removalRequested = submitted.firstWhere(
      (fact) =>
          fact['type'] == 'callNotification' &&
          fact['stage'] == 'removal_requested',
      orElse: () => throw TestFailure('missing removal_requested'),
    );
    expect(removalRequested['timestamp'], '2026-12-03T10:25:00.010Z');
    expect(removalRequested['reason'], 'call_missed');
    final removalResult = submitted.firstWhere(
      (fact) =>
          fact['type'] == 'callNotification' &&
          fact['stage'] == 'removal_result',
      orElse: () => throw TestFailure('missing removal_result'),
    );
    expect(removalResult['timestamp'], '2026-12-03T10:25:00.030Z');
    expect(removalResult['outcome'], 'succeeded');
    expect(removalResult['durationMs'], 20.0);

    // The flush consumed the entries: replaying again submits nothing.
    await client.replayPendingPushReceipts();
    final resubmitted = await facts();
    expect(
      resubmitted
          .where(
            (fact) =>
                fact['type'] == 'callNotification' &&
                fact['stage'] == 'removal_requested',
          )
          .length,
      1,
    );
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test('a missed-call receipt outlives the incoming ttl', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await PendingPushReceiptStore.record(
      PendingPushReceipt(
        pushId: 'bg-old-incoming',
        callId: 'push-call',
        messageKind: 'incoming_call',
        recordedAtMs: now - (PendingPushReceiptStore.ttl.inMilliseconds + 1000),
      ),
    );
    await PendingPushReceiptStore.record(
      PendingPushReceipt(
        pushId: 'bg-old-missed',
        callId: 'push-call',
        messageKind: 'missed_call',
        recordedAtMs: now - Duration(hours: 1).inMilliseconds,
      ),
    );
    final taken = await PendingPushReceiptStore.takeAll();
    expect(taken.keys, <String>['push-call']);
    expect(
      taken['push-call']!.map((entry) => entry.pushId).toSet(),
      {'bg-old-missed'},
      reason: 'only the missed-kind receipt stays replayable',
    );
    // A later flush finds nothing left: the store is empty.
    expect(await PendingPushReceiptStore.takeAll(), isEmpty);
  });
}
