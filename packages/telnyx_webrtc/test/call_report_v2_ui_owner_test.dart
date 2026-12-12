import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

class _ConnectedClient extends TelnyxClient {
  _ConnectedClient(CallReportV2Options options)
      : super(
          connectivityChanges: () => const Stream.empty(),
          callReportV2: options,
        );
}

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
        .where((fact) => fact['type'] == 'callNotification')
        .toList();
  }

  test(
    'an unknown ui owner collapses to host_app and keeps the original in extra',
    () async {
      final client = _ConnectedClient(const CallReportV2Options());
      await client.reportCallNotificationAction(
        action: 'decline',
        surface: 'android_notification',
        uiOwner: 'flutter_callkit_incoming',
        observationSource: 'host_ui',
        callId: 'call-1',
      );
      final submitted = await facts();
      final fact = submitted.single;
      expect(fact['type'], 'callNotification');
      expect(fact['uiOwner'], TelnyxV2PushVocabulary.uiOwnerHostApp);
      expect(fact['extra']['ui_owner_detail'], 'flutter_callkit_incoming');
      client.dispose();
      await client.callReportV2Owner.capturedFrames();
    },
  );

  test('known ui owners pass through without an extra detail', () async {
    final client = _ConnectedClient(const CallReportV2Options());
    for (final owner in TelnyxV2PushVocabulary.knownUiOwners) {
      await client.reportCallNotificationAction(
        action: 'decline',
        surface: 'android_notification',
        uiOwner: owner,
        observationSource: 'host_ui',
        callId: 'call-known',
      );
    }
    final submitted = await facts();
    expect(submitted.length, TelnyxV2PushVocabulary.knownUiOwners.length);
    for (final fact in submitted) {
      expect(
        TelnyxV2PushVocabulary.knownUiOwners.contains(fact['uiOwner']),
        isTrue,
      );
      expect(fact.containsKey('extra'), isFalse);
    }
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test('every call_notification hook resolves unknown ui owners', () async {
    final client = _ConnectedClient(const CallReportV2Options());
    client.reportCallNotificationConfigured(
      surface: 'android_notification',
      uiOwner: 'flutter_callkit_incoming',
      receipt: 'instrumented',
      presentation: 'instrumented',
      actions: 'host_reported',
      dismissal: 'unavailable',
    );
    await client.reportCallNotificationPresentationRequested(
      surface: 'android_notification',
      uiOwner: 'flutter_callkit_incoming',
      callId: 'call-2',
    );
    await client.reportCallNotificationPresentationResult(
      surface: 'android_notification',
      uiOwner: 'flutter_callkit_incoming',
      succeeded: true,
      callId: 'call-2',
    );
    await client.reportCallNotificationRemovalRequested(
      surface: 'android_notification',
      uiOwner: 'flutter_callkit_incoming',
      reason: 'call_missed',
      callId: 'call-2',
    );
    final submitted = await facts();
    expect(submitted.length, 4);
    for (final fact in submitted) {
      expect(fact['uiOwner'], TelnyxV2PushVocabulary.uiOwnerHostApp);
      expect(fact['extra']['ui_owner_detail'], 'flutter_callkit_incoming');
    }
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test('a null or empty ui owner stays unset', () {
    expect(TelnyxV2PushVocabulary.resolveUiOwner(null), isNull);
    expect(TelnyxV2PushVocabulary.resolveUiOwner(''), '');
    expect(
      TelnyxV2PushVocabulary.resolveUiOwner('flutter_callkit_incoming'),
      TelnyxV2PushVocabulary.uiOwnerHostApp,
    );
    for (final owner in TelnyxV2PushVocabulary.knownUiOwners) {
      expect(TelnyxV2PushVocabulary.resolveUiOwner(owner), owner);
    }
  });
}
