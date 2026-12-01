import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/push_notification.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

class RecordingSocket extends TxSocket {
  RecordingSocket() : super('wss://example.test');
  final messages = <Map<String, dynamic>>[];
  @override
  void connect() {}
  @override
  void close() {}
  @override
  void send(dynamic data) => messages.add(jsonDecode(data as String));
}

CredentialConfig credentialConfig({String? pushNotificationEnvironment}) =>
    CredentialConfig(
      sipUser: 'test-user',
      sipPassword: 'test-password',
      sipCallerIDName: 'test',
      sipCallerIDNumber: 'test',
      logLevel: LogLevel.none,
      debug: false,
      notificationToken: 'device-token',
      pushNotificationEnvironment: pushNotificationEnvironment,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late RecordingSocket socket;
  late TelnyxClient client;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    socket = RecordingSocket();
    client = TelnyxClient(connectivityChanges: () => const Stream.empty())
      ..txSocket = socket;
  });
  tearDown(() {
    client.dispose();
    debugDefaultTargetPlatformOverride = null;
  });

  Map<String, dynamic> disableVariables() {
    final disable = socket.messages.singleWhere(
      (m) => m['method'] == 'telnyx_rtc.disable_push_notification',
    );
    return disable['params']['User-Agent'] as Map<String, dynamic>;
  }

  Map<String, dynamic> loginVariables() {
    final login = socket.messages.singleWhere((m) => m['method'] == 'login');
    return login['params']['userVariables'] as Map<String, dynamic>;
  }

  test('disable push sends the token as push_device_token', () {
    client
      ..credentialLogin(credentialConfig())
      ..disablePushNotifications();

    final variables = disableVariables();
    expect(variables['push_device_token'], 'device-token');
    expect(variables, isNot(contains('push_notification_token')));
    expect(variables['push_notification_provider'], 'ios');
  });

  test('disable push sends the same environment as login', () async {
    client.handlePushNotification(
      PushMetaData(callId: 'incoming', voiceSdkId: 'test-sdk-id'),
      credentialConfig(),
      null,
    );
    socket.onOpen();
    await pumpEventQueue();
    client.disablePushNotifications();

    expect(
      disableVariables()['push_notification_environment'],
      loginVariables()['push_notification_environment'],
    );
  });

  test('disable push uses the configured environment override', () {
    client
      ..credentialLogin(
        credentialConfig(pushNotificationEnvironment: 'development'),
      )
      ..disablePushNotifications();

    expect(disableVariables()['push_notification_environment'], 'development');
  });

  test('disable push can name another environment', () {
    client
      ..credentialLogin(
        credentialConfig(pushNotificationEnvironment: 'development'),
      )
      ..disablePushNotifications(pushNotificationEnvironment: 'production');

    expect(disableVariables()['push_notification_environment'], 'production');
  });
}
