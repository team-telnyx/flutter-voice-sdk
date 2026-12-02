import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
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

    test('profile secret keys are namespaced by profile name', () {
      // Guards the profile migration surface: secrets persist per profile so
      // the plaintext profile JSON can stay secret-free.
      expect(SecureCredentialStore.profileSecretKeys('Work'), <String>[
        'profile:Work:token',
        'profile:Work:sipPassword',
        'profile:Work:notificationToken',
      ]);
    });

    test('deleteProfileSecrets removes every profile-scoped key', () async {
      final store = SecureCredentialStore();
      await store.write(SecureCredentialStore.profileTokenKey('Work'), 't');
      await store.write(
        SecureCredentialStore.profileSipPasswordKey('Work'),
        's3cret',
      );
      await store.write(
        SecureCredentialStore.profileNotificationTokenKey('Work'),
        'push',
      );
      await store.write(SecureCredentialStore.profileTokenKey('Home'), 't2');

      await store.deleteProfileSecrets('Work');

      expect(
        secureData.keys.where((k) => k.startsWith('profile:Work:')),
        isEmpty,
      );
      expect(
        await store.read(SecureCredentialStore.profileTokenKey('Home')),
        't2',
      );
    });

    test('migrateLegacyPlainTextCredentials ingests and purges', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'token': 'legacy-token',
        'sipPassword': 'legacy-pass',
        'notificationToken': 'legacy-push',
      });
      final prefs = await SharedPreferences.getInstance();
      final store = SecureCredentialStore();

      await store.migrateLegacyPlainTextCredentials(prefs);

      expect(await store.read(SecureCredentialStore.tokenKey), 'legacy-token');
      expect(
        await store.read(SecureCredentialStore.sipPasswordKey),
        'legacy-pass',
      );
      expect(
        await store.read(SecureCredentialStore.notificationTokenKey),
        'legacy-push',
      );
      expect(prefs.getString('token'), isNull);
      expect(prefs.getString('sipPassword'), isNull);
      expect(prefs.getString('notificationToken'), isNull);
    });

    test(
      'migrateLegacyPlainTextCredentials never clobbers newer values',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{
          'token': 'stale-plaintext',
          'sipPassword': 'stale-plaintext',
        });
        final prefs = await SharedPreferences.getInstance();
        final store = SecureCredentialStore();
        secureData['sipPassword'] = 'current-secret';

        await store.migrateLegacyPlainTextCredentials(prefs);

        expect(
          await store.read(SecureCredentialStore.sipPasswordKey),
          'current-secret',
        );
        // The token key had no secure-storage value yet, so the plaintext copy
        // is still ingested rather than lost.
        expect(
          await store.read(SecureCredentialStore.tokenKey),
          'stale-plaintext',
        );
        expect(prefs.getString('token'), isNull);
        expect(prefs.getString('sipPassword'), isNull);
      },
    );

    test('migrateLegacyPlainTextCredentials skips empty plaintext', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{'token': ''});
      final prefs = await SharedPreferences.getInstance();
      final store = SecureCredentialStore();

      await store.migrateLegacyPlainTextCredentials(prefs);

      expect(await store.read(SecureCredentialStore.tokenKey), isNull);
      expect(prefs.getString('token'), isNull);
    });
  });
}
