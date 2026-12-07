import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telnyx_kmp/telnyx_kmp.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('call-report-v2-push-test');
  final calls = <MethodCall>[];
  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return switch (call.method) {
            'configure' => 'native-session',
            'beginCall' => 'opaque-call-lease',
            'capturedFrames' => <String>[],
            _ => null,
          };
        });
  });
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  Future<List<Map>> submittedFacts() async {
    await Future<void>.delayed(Duration.zero);
    return calls
        .where((call) => call.method == 'submit')
        .expand((call) => (call.arguments as Map)['facts'] as List)
        .cast<Map>()
        .toList(growable: false);
  }

  Future<TelnyxV2Client> owner() => TelnyxV2Client.configure(
    nativeClientKey: 'push-owned-client',
    sdkInstanceId: 'instance',
    sdkVersion: 'test',
    osVersion: 'synthetic',
    captureOnly: true,
    channel: channel,
  );

  test(
    'push_notification payload mapping follows the pinned bridge layout',
    () async {
      final client = await owner();
      await client.submit([
        TelnyxV2Fact.pushNotification(
          stage: TelnyxV2PushVocabulary.stageReceived,
          observationSource: TelnyxV2PushVocabulary.sourceFcmCallback,
          push: TelnyxV2PushContext(
            pushId: 'push-0001',
            provider: 'fcm',
            channel: 'fcm_data',
            messageKind: 'incoming_call',
          ),
          appState: 'background',
          observationId: 'obs-0001',
          extra: {'platform': 'fcm'},
        ),
        TelnyxV2Fact.pushNotification(
          stage: TelnyxV2PushVocabulary.stageProcessingStarted,
          observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
        ),
        TelnyxV2Fact.pushNotification(
          stage: TelnyxV2PushVocabulary.stageProcessingResult,
          observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
          outcome: 'accepted',
          durationMs: 12.5,
        ),
      ]);
      final facts = await submittedFacts();
      expect(facts.length, 3);
      final received = facts[0];
      expect(received['type'], 'pushNotification');
      expect(received['stage'], 'received');
      expect(received['observationSource'], 'fcm_callback');
      expect(received['push'], {
        'pushId': 'push-0001',
        'provider': 'fcm',
        'channel': 'fcm_data',
        'messageKind': 'incoming_call',
      });
      expect(received['appState'], 'background');
      expect(received['observationId'], 'obs-0001');
      expect(received['extra'], {'platform': 'fcm'});
      // The wire record stays pure JSON: JSON is the default transport and the
      // bridge never carries Dart-only encodings.
      expect(jsonEncode(received), contains('"pushId"'));
      final forwarded = facts[1];
      expect(forwarded['stage'], 'processing_started');
      expect(
        forwarded.containsKey('push'),
        isFalse,
        reason: 'unknown values are omitted, never fabricated',
      );
      expect(
        forwarded.containsKey('observationId'),
        isFalse,
        reason: 'the native boundary stamps the observation identity',
      );
      final result = facts[2];
      expect(result['outcome'], 'accepted');
      expect(result['durationMs'], 12.5);
      expect(DateTime.parse(forwarded['timestamp'] as String).isUtc, isTrue);
    },
  );

  test(
    'push_notification.received rejects non-OS delivery callback sources',
    () async {
      final client = await owner();
      expect(
        () => client.submit([
          TelnyxV2Fact.pushNotification(
            stage: TelnyxV2PushVocabulary.stageReceived,
            observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
          ),
        ]),
        throwsArgumentError,
      );
      expect(
        () => client.submit([
          TelnyxV2Fact.pushNotification(
            stage: TelnyxV2PushVocabulary.stageProcessingStarted,
            observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
          ),
        ]),
        returnsNormally,
      );
    },
  );

  test(
    'call_notification payload mapping keeps declared surface coverage',
    () async {
      final client = await owner();
      await client.submit([
        TelnyxV2Fact.callNotification(
          stage: TelnyxV2PushVocabulary.stageConfigured,
          observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
          surface: 'android_notification',
          uiOwner: TelnyxV2PushVocabulary.uiOwnerHostApp,
          customUi: false,
          instrumentation: TelnyxV2NotificationInstrumentation(
            receipt: 'instrumented',
            presentation: 'instrumented',
            actions: 'host_reported',
            dismissal: 'unavailable',
          ),
          observationId: 'obs-configured',
        ),
        TelnyxV2Fact.callNotification(
          stage: TelnyxV2PushVocabulary.stagePresentationResult,
          observationSource: TelnyxV2PushVocabulary.sourceNotificationApi,
          surface: 'ios_callkit',
          uiOwner: 'system_callkit',
          outcome: 'succeeded',
          durationMs: 5,
          push: TelnyxV2PushContext(pushId: 'push-0007'),
        ),
      ]);
      final facts = await submittedFacts();
      final configured = facts[0];
      expect(configured['type'], 'callNotification');
      expect(configured['surface'], 'android_notification');
      expect(configured['uiOwner'], TelnyxV2PushVocabulary.uiOwnerHostApp);
      expect(configured['customUi'], false);
      expect(configured['instrumentation'], {
        'receipt': 'instrumented',
        'presentation': 'instrumented',
        'actions': 'host_reported',
        'dismissal': 'unavailable',
      });
      final result = facts[1];
      expect(result['outcome'], 'succeeded');
      expect(result['durationMs'], 5);
      expect(result['push'], {'pushId': 'push-0007'});
    },
  );

  test(
    'push_attachment, call_action, push_registration and push_diagnostic map',
    () async {
      final client = await owner();
      await client.submit([
        TelnyxV2Fact.pushAttachment(
          stage: TelnyxV2PushVocabulary.attachmentStarted,
          observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
          push: TelnyxV2PushContext(pushId: 'push-0002', provider: 'apns'),
          attemptId: 'attempt-0001',
          observationId: 'obs-attach',
        ),
        TelnyxV2Fact.pushAttachment(
          stage: TelnyxV2PushVocabulary.attachmentResult,
          observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
          push: TelnyxV2PushContext(pushId: 'push-0002', provider: 'apns'),
          outcome: 'superseded',
          reason: 'superseded_by_newer_push',
          durationMs: 0,
          attemptId: 'attempt-0001',
        ),
        TelnyxV2Fact.callAction(
          action: 'answer',
          observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
          push: TelnyxV2PushContext(pushId: 'push-0002'),
          interactionSource: 'sdk_api',
          observationId: 'obs-answer',
        ),
        TelnyxV2Fact.pushRegistration(
          state: 'token_available',
          observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
          provider: 'fcm',
          observationId: 'obs-reg',
        ),
        TelnyxV2Fact.pushRegistration(
          state: 'failed',
          observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
          provider: 'fcm',
          reason: 'registration_error',
          errorCode: 'SERVICE_NOT_AVAILABLE',
        ),
        TelnyxV2Fact.pushDiagnostic(
          kind: 'fcm_messages_deleted',
          observationSource: TelnyxV2PushVocabulary.sourceFcmCallback,
        ),
        TelnyxV2Fact.pushDiagnostic(
          kind: 'callkit_action_completed',
          observationSource: TelnyxV2PushVocabulary.sourceCallkitApi,
          outcome: 'fulfilled',
          action: 'answer',
          push: TelnyxV2PushContext(pushId: 'push-0002'),
        ),
      ]);
      final facts = await submittedFacts();
      expect(facts.length, 7);
      final started = facts[0];
      final result = facts[1];
      expect(started['type'], 'pushAttachment');
      expect(started['stage'], 'started');
      expect(started['attemptId'], 'attempt-0001');
      expect(started['push'], {'pushId': 'push-0002', 'provider': 'apns'});
      expect(result['outcome'], 'superseded');
      expect(result['reason'], 'superseded_by_newer_push');
      expect(
        result['durationMs'],
        0,
        reason: 'a measured zero stays present, never zero-guessed',
      );
      final action = facts[2];
      expect(action['type'], 'callAction');
      expect(action['action'], 'answer');
      expect(action['interactionSource'], 'sdk_api');
      final available = facts[3];
      expect(available['type'], 'pushRegistration');
      expect(available['state'], 'token_available');
      expect(available['provider'], 'fcm');
      expect(available.containsKey('reason'), isFalse);
      final failed = facts[4];
      expect(failed['reason'], 'registration_error');
      expect(failed['errorCode'], 'SERVICE_NOT_AVAILABLE');
      final deleted = facts[5];
      expect(deleted['type'], 'pushDiagnostic');
      expect(deleted['kind'], 'fcm_messages_deleted');
      expect(
        deleted.containsKey('push'),
        isFalse,
        reason: 'fcm_messages_deleted carries no push correlation',
      );
      final completed = facts[6];
      expect(completed['outcome'], 'fulfilled');
      expect(completed['push'], {'pushId': 'push-0002'});
    },
  );

  test(
    'oversized or nonfinite push payloads are rejected before the channel',
    () async {
      final client = await owner();
      final count = calls.length;
      expect(
        () => client.submit([
          TelnyxV2Fact.pushNotification(
            stage: 'processing_started',
            observationSource: 'sdk_entry',
            reason: 'r' * 300,
          ),
        ]),
        throwsArgumentError,
      );
      expect(
        () => client.submit([
          TelnyxV2Fact.pushAttachment(
            stage: 'result',
            observationSource: 'sdk_entry',
            durationMs: -1,
          ),
        ]),
        throwsArgumentError,
      );
      expect(
        () => client.submit([
          TelnyxV2Fact.pushRegistration(
            state: 'configured',
            observationSource: 'sdk_entry',
            extra: {'oversize': 'x' * (16 * 1024)},
          ),
        ]),
        throwsArgumentError,
      );
      expect(
        calls.length,
        count,
        reason: 'nothing reaches the native channel when a payload is invalid',
      );
    },
  );

  test(
    'every family observation carries one bridge map, JSON encodable',
    () async {
      final client = await owner();
      await client.submit([
        TelnyxV2Fact.pushNotification(
          stage: 'processing_started',
          observationSource: 'sdk_entry',
        ),
        TelnyxV2Fact.callNotification(
          stage: 'presentation_requested',
          observationSource: 'notification_api',
        ),
        TelnyxV2Fact.pushAttachment(
          stage: 'started',
          observationSource: 'sdk_entry',
        ),
        TelnyxV2Fact.callAction(
          action: 'answer',
          observationSource: 'sdk_entry',
        ),
        TelnyxV2Fact.pushRegistration(
          state: 'configured',
          observationSource: 'sdk_entry',
        ),
        TelnyxV2Fact.pushDiagnostic(
          kind: 'pushkit_handler_completed',
          observationSource: 'os_callback',
          outcome: 'completed',
        ),
      ]);
      final facts = await submittedFacts();
      final types = facts.map((f) => f['type']);
      expect(
        types,
        containsAll([
          'pushNotification',
          'callNotification',
          'pushAttachment',
          'callAction',
          'pushRegistration',
          'pushDiagnostic',
        ]),
      );
      for (final fact in facts) {
        expect(jsonEncode(fact), isA<String>());
      }
      await client.shutdown();
      expect(calls.last.method, 'shutdown');
    },
  );
}
