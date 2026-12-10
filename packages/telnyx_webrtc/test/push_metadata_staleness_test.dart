import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/utils/constants.dart';
import 'package:telnyx_webrtc/utils/preference_storage.dart';

/// The static push-handoff writes are fire-and-forget; let their
/// SharedPreferences instance + store writes settle before reading.
Future<void> _flushWrites() async {
  for (var i = 0; i < 3; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('a fresh stored push handoff is returned with its received time',
      () async {
    TelnyxClient.setPushMetaData(
      {'metadata': jsonEncode({'call_id': 'call-new'})},
      isAnswer: true,
    );
    await _flushWrites();
    final data = await TelnyxClient.getPushData();
    expect(data?['call_id'], 'call-new');
    expect(data?['isAnswer'], true);
    expect(data?['push_received_at_ms'], isA<int>());
  });

  test('a stored push handoff older than the staleness window is ignored',
      () async {
    PreferencesStorage.saveMetadata(
      jsonEncode(<String, dynamic>{
        'call_id': 'call-old',
        'isAnswer': true,
        'push_received_at_ms': DateTime.now().millisecondsSinceEpoch -
            (TelnyxClient.pushMetadataStaleAfter.inMilliseconds + 1000),
      }),
    );
    await _flushWrites();
    expect(await TelnyxClient.getPushData(), isNull);
    expect(
      (await SharedPreferences.getInstance()).getString(
        Constants.notificationKey,
      ),
      '',
      reason: 'the stale handoff is cleared, not left for the next launch',
    );
  });

  test('a decline consumes the stored handoff for that call only', () async {
    TelnyxClient.setPushMetaData(
      {'metadata': jsonEncode({'call_id': 'call-keep'})},
    );
    await _flushWrites();
    // A decline for another call keeps the stored handoff untouched.
    expect(
      await TelnyxClient.clearPushMetaDataForCall('call-declined'),
      isFalse,
    );
    final kept = await TelnyxClient.getPushData();
    expect(kept?['call_id'], 'call-keep');

    // A decline for the stored call consumes it.
    TelnyxClient.setPushMetaData(
      {'metadata': jsonEncode({'call_id': 'call-declined'})},
    );
    await _flushWrites();
    expect(await TelnyxClient.clearPushMetaDataForCall('call-declined'), isTrue);
    expect(await TelnyxClient.getPushData(), isNull);
  });

  test('a handoff written after the first read is still observed', () async {
    // Cold start of the killed-app push flow: the main isolate reads the
    // handoff while the FCM background isolate is still writing it, so the
    // first read sees nothing. The next read must observe the handoff once
    // it landed (getMetaData reloads SharedPreferences before reading, so
    // an isolate-local cache cannot hide another isolate's write).
    expect(await TelnyxClient.getPushData(), isNull);
    TelnyxClient.setPushMetaData(
      {'metadata': jsonEncode({'call_id': 'call-late'})},
      isAnswer: true,
    );
    await _flushWrites();
    final data = await TelnyxClient.getPushData();
    expect(data?['call_id'], 'call-late');
    expect(data?['isAnswer'], true);
  });
}
