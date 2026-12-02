import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telnyx_flutter_webrtc/utils/secure_credential_store.dart';

void main() {
  late Map<String, String> secureData;

  setUp(() {
    secureData = <String, String>{};
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(
      secureData,
    );
  });

  group('SecureCredentialStore', () {
    test('key names mirror the legacy SharedPreferences keys', () {
      // Guards the migration surface: the secure-storage keys must stay
      // identical to the SharedPreferences keys they replace so existing
      // credentials migrate without collisions.
      expect(SecureCredentialStore.tokenKey, 'token');
      expect(SecureCredentialStore.sipPasswordKey, 'sipPassword');
      expect(SecureCredentialStore.notificationTokenKey, 'notificationToken');
      expect(SecureCredentialStore.legacyPlainTextKeys, <String>[
        'token',
        'sipPassword',
        'notificationToken',
      ]);
    });

    test('round-trips a secret through secure storage', () async {
      final store = SecureCredentialStore();

      await store.write(SecureCredentialStore.sipPasswordKey, 's3cret');

      expect(await store.read(SecureCredentialStore.sipPasswordKey), 's3cret');
    });

    test('delete removes a single secret', () async {
      final store = SecureCredentialStore();
      await store.write(SecureCredentialStore.tokenKey, 'sip-token');

      await store.delete(SecureCredentialStore.tokenKey);

      expect(await store.read(SecureCredentialStore.tokenKey), isNull);
      expect(secureData, isEmpty);
    });

    test('clear removes every secret key', () async {
      final store = SecureCredentialStore();
      await store.write(SecureCredentialStore.tokenKey, 'sip-token');
      await store.write(SecureCredentialStore.sipPasswordKey, 's3cret');
      await store.write(SecureCredentialStore.notificationTokenKey, 'push');

      await store.clear();

      expect(await store.read(SecureCredentialStore.tokenKey), isNull);
      expect(await store.read(SecureCredentialStore.sipPasswordKey), isNull);
      expect(
        await store.read(SecureCredentialStore.notificationTokenKey),
        isNull,
      );
      expect(secureData, isEmpty);
    });
  });
}
