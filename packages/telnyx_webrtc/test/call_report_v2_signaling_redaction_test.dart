import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

/// Gap #7: the telemetry copy of a signaling frame redacts the push device
/// token (`params.userVariables.push_device_token`, and that key at any
/// depth) like JS `sanitize.ts` redacts credentials; the frame itself is
/// never modified.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final nativeCalls = <MethodCall>[];
  late CallReportV2Owner owner;

  setUp(() {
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
    owner = CallReportV2Owner(
      'fixture',
      const CallReportV2Options(captureOnly: true),
    );
  });

  tearDown(() async {
    owner.shutdown();
    await owner.capturedFrames();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  List<String> frames() => nativeCalls
      .where((c) => c.method == 'submit')
      .expand((c) => (c.arguments as Map)['facts'] as List)
      .cast<Map>()
      .where((f) => f['type'] == 'signalingFrame')
      .map((f) => f['text'] as String)
      .toList();

  const token = 'fcm-token-0123456789abcdef';

  test('the login push_device_token is redacted in the telemetry copy only',
      () async {
    final login = jsonEncode({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'login',
      'params': {
        'login': 'user',
        'passwd': 'secret',
        'userVariables': {
          'push_device_token': token,
          'push_notification_provider': 'android',
        },
      },
    });
    final original = login;
    owner.signalingFrame(login, outbound: true);
    await owner.capturedFrames();

    expect(login, original);
    final sent = jsonDecode(frames().single) as Map;
    final variables = (sent['params'] as Map)['userVariables'] as Map;
    expect(variables['push_device_token'], '[REDACTED]');
    expect(variables['push_notification_provider'], 'android');
    expect(frames().single, isNot(contains(token)));
  });

  test('any push device token key at any depth is redacted', () async {
    owner.signalingFrame(
      jsonEncode({
        'result': {
          'items': [
            {'pushDeviceToken': token},
            {'push-device-token': token, 'push_device_token': ''},
          ],
        },
      }),
      outbound: false,
    );
    await owner.capturedFrames();
    final text = frames().single;
    expect(text, isNot(contains(token)));
    final items = ((jsonDecode(text) as Map)['result'] as Map)['items'] as List;
    expect((items[0] as Map)['pushDeviceToken'], '[REDACTED]');
    expect((items[1] as Map)['push-device-token'], '[REDACTED]');
    expect((items[1] as Map)['push_device_token'], '',
        reason: 'an empty token stays empty');
  });

  test('frames without a push token are forwarded verbatim', () async {
    const frame = '{"jsonrpc":"2.0","id":7,"method":"telnyx_rtc.ping"}';
    owner.signalingFrame(frame, outbound: true);
    await owner.capturedFrames();
    expect(frames().single, frame);
  });
}
