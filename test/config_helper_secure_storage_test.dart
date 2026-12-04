import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_flutter_webrtc/utils/config_helper.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';

void main() {
  late Map<String, String> secureData;

  setUp(() {
    secureData = <String, String>{};
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(
      secureData,
    );
  });

  group('ConfigHelper', () {
    test('reads credential secrets from secure storage', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'sipUser': 'user_1',
        'sipName': 'John Doe',
        'sipNumber': '+15550001',
      });
      secureData['sipPassword'] = 's3cret';
      secureData['notificationToken'] = 'push-token';

      final config = await ConfigHelper.getCredentialConfigFromPrefs();

      expect(config, isA<CredentialConfig>());
      final credential = config!;
      expect(credential.sipUser, 'user_1');
      expect(credential.sipPassword, 's3cret');
      expect(credential.notificationToken, 'push-token');
      expect(credential.forceRelayCandidate, isFalse);
    });

    test('reads token and push token from secure storage', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'sipName': 'John Doe',
        'sipNumber': '+15550001',
      });
      secureData['token'] = 'sip-token';
      secureData['notificationToken'] = 'push-token';

      final config = await ConfigHelper.getTokenConfigFromPrefs();

      expect(config, isA<TokenConfig>());
      final tokenConfig = config!;
      expect(tokenConfig.sipToken, 'sip-token');
      expect(tokenConfig.notificationToken, 'push-token');
      expect(tokenConfig.forceRelayCandidate, isFalse);
    });

    test('returns null when the stored secrets are missing', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'sipUser': 'user_1',
        'sipName': 'John Doe',
        'sipNumber': '+15550001',
      });

      expect(await ConfigHelper.getCredentialConfigFromPrefs(), isNull);

      SharedPreferences.setMockInitialValues(<String, Object>{
        'sipName': 'John Doe',
        'sipNumber': '+15550001',
      });

      expect(await ConfigHelper.getTokenConfigFromPrefs(), isNull);
    });

    test(
      'prefers CredentialConfig when both configurations are stored',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{
          'sipUser': 'user_1',
          'sipName': 'John Doe',
          'sipNumber': '+15550001',
        });
        secureData['sipPassword'] = 's3cret';
        secureData['token'] = 'sip-token';

        final config = await ConfigHelper.getTelnyxConfigFromPrefs();

        expect(config, isA<CredentialConfig>());
      },
    );
  });
}
