import 'dart:convert';

import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_flutter_webrtc/model/profile_model.dart';
import 'package:telnyx_flutter_webrtc/provider/profile_provider.dart';
import 'package:telnyx_flutter_webrtc/utils/secure_credential_store.dart';

void main() {
  late Map<String, String> secureData;

  setUp(() {
    secureData = <String, String>{};
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(
      secureData,
    );
  });

  Profile profile({
    String name = 'Work',
    bool isTokenLogin = false,
    String token = '',
    String sipUser = 'user_1',
    String sipPassword = '',
    String notificationToken = '',
  }) {
    return Profile(
      isTokenLogin: isTokenLogin,
      token: token,
      sipUser: sipUser,
      sipPassword: sipPassword,
      sipCallerIDName: name,
      sipCallerIDNumber: '+155****0001',
      notificationToken: notificationToken,
    );
  }

  Future<ProfileProvider> loadedProvider() async {
    final provider = ProfileProvider();
    await provider.waitForLoad();
    return provider;
  }

  Future<Map<String, dynamic>> storedProfileJson(
    SharedPreferences prefs, {
    bool selected = false,
  }) async {
    final raw = selected
        ? prefs.getString('selected_profile')
        : (prefs.getStringList('profiles') ?? []).single;
    return jsonDecode(raw!) as Map<String, dynamic>;
  }

  group('ProfileProvider secure-storage migration', () {
    test('persists profiles without plaintext secrets', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final provider = await loadedProvider();

      await provider.addProfile(
        profile(
          token: 'tok-1',
          sipPassword: 'pw-1',
          notificationToken: 'push-1',
        ),
      );
      await provider.selectProfile('Work');

      final prefs = await SharedPreferences.getInstance();
      final stored = await storedProfileJson(prefs);
      final selected = await storedProfileJson(prefs, selected: true);

      for (final json in [stored, selected]) {
        expect(
          json.containsKey('token'),
          isFalse,
          reason: 'plaintext profiles JSON must not carry a token key',
        );
        expect(
          json.containsKey('sipPassword'),
          isFalse,
          reason: 'plaintext profiles JSON must not carry a sipPassword key',
        );
        expect(
          json.containsKey('notificationToken'),
          isFalse,
          reason:
              'plaintext profiles JSON must not carry a notificationToken key',
        );
        expect(jsonEncode(json), isNot(contains('tok-1')));
        expect(jsonEncode(json), isNot(contains('pw-1')));
        expect(jsonEncode(json), isNot(contains('push-1')));
      }

      final store = SecureCredentialStore();
      expect(
        await store.read(SecureCredentialStore.profileTokenKey('Work')),
        'tok-1',
      );
      expect(
        await store.read(SecureCredentialStore.profileSipPasswordKey('Work')),
        'pw-1',
      );
      expect(
        await store.read(
          SecureCredentialStore.profileNotificationTokenKey('Work'),
        ),
        'push-1',
      );
    });

    test('restores secrets from secure storage on reload', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final provider = await loadedProvider();
      await provider.addProfile(
        profile(
          token: 'tok-1',
          sipPassword: 'pw-1',
          notificationToken: 'push-1',
        ),
      );
      await provider.selectProfile('Work');

      final reloaded = await loadedProvider();

      expect(reloaded.profiles.single.token, 'tok-1');
      expect(reloaded.profiles.single.sipPassword, 'pw-1');
      expect(reloaded.profiles.single.notificationToken, 'push-1');
      expect(reloaded.selectedProfile?.token, 'tok-1');
      expect(reloaded.selectedProfile?.sipPassword, 'pw-1');
    });

    test('migrates legacy plaintext profile JSON at startup', () async {
      final legacyProfile = profile(
        name: 'Work',
        sipUser: 'legacy-user',
        sipPassword: 'legacy-pass',
        notificationToken: 'legacy-push',
      );
      final legacyJson = jsonEncode(
        legacyProfile.toJson()
          ..['token'] = ''
          ..['sipPassword'] = 'legacy-pass'
          ..['notificationToken'] = 'legacy-push',
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        'profiles': <String>[legacyJson],
        'selected_profile': legacyJson,
      });

      final prefs = await SharedPreferences.getInstance();
      final provider = await loadedProvider();

      final stored = await storedProfileJson(prefs);
      final selected = await storedProfileJson(prefs, selected: true);
      for (final json in [stored, selected]) {
        expect(json.containsKey('sipPassword'), isFalse);
        expect(jsonEncode(json), isNot(contains('legacy-pass')));
        expect(jsonEncode(json), isNot(contains('legacy-push')));
      }

      final store = SecureCredentialStore();
      expect(
        await store.read(SecureCredentialStore.profileSipPasswordKey('Work')),
        'legacy-pass',
      );
      expect(
        await store.read(
          SecureCredentialStore.profileNotificationTokenKey('Work'),
        ),
        'legacy-push',
      );
      expect(provider.profiles.single.sipPassword, 'legacy-pass');
      expect(provider.profiles.single.notificationToken, 'legacy-push');
      expect(provider.selectedProfile?.sipPassword, 'legacy-pass');
    });

    test('startup migration never clobbers newer secure values', () async {
      final legacyProfile = profile(
        name: 'Work',
        sipUser: 'legacy-user',
        sipPassword: 'stale-plaintext',
      );
      final legacyJson = jsonEncode(
        legacyProfile.toJson()..['sipPassword'] = 'stale-plaintext',
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        'profiles': <String>[legacyJson],
      });
      secureData[SecureCredentialStore.profileSipPasswordKey('Work')] =
          'current-secret';

      final prefs = await SharedPreferences.getInstance();
      final provider = await loadedProvider();

      expect(
        await SecureCredentialStore().read(
          SecureCredentialStore.profileSipPasswordKey('Work'),
        ),
        'current-secret',
      );
      expect(provider.profiles.single.sipPassword, 'current-secret');
      // The stale plaintext copy is still stripped from prefs.
      final stored = await storedProfileJson(prefs);
      expect(stored.containsKey('sipPassword'), isFalse);
    });

    test('migrates legacy single-credential keys at startup', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'token': 'legacy-token',
        'sipPassword': 'legacy-pass',
        'notificationToken': 'legacy-push',
      });

      await loadedProvider();

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('token'), isNull);
      expect(prefs.getString('sipPassword'), isNull);
      expect(prefs.getString('notificationToken'), isNull);
      expect(secureData['token'], 'legacy-token');
      expect(secureData['sipPassword'], 'legacy-pass');
      expect(secureData['notificationToken'], 'legacy-push');
    });

    test('renaming a profile migrates its stored secrets', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final provider = await loadedProvider();
      await provider.addProfile(profile(sipPassword: 'pw-1'));

      await provider.updateProfile(
        'Work',
        profile(name: 'Work renamed', sipPassword: 'pw-1'),
      );

      final store = SecureCredentialStore();
      expect(
        await store.read(
          SecureCredentialStore.profileSipPasswordKey('Work renamed'),
        ),
        'pw-1',
      );
      expect(
        secureData.keys.where((k) => k.startsWith('profile:Work:')),
        isEmpty,
      );
    });

    test('removing a profile deletes its stored secrets', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final provider = await loadedProvider();
      await provider.addProfile(profile(sipPassword: 'pw-1'));

      await provider.removeProfile('Work');

      final store = SecureCredentialStore();
      expect(
        await store.read(SecureCredentialStore.profileSipPasswordKey('Work')),
        isNull,
      );
      expect(secureData, isEmpty);
    });

    test('leaves malformed legacy profile entries untouched', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'profiles': <String>['not-json'],
      });

      final prefs = await SharedPreferences.getInstance();
      final provider = await loadedProvider();

      expect(provider.profiles, isEmpty);
      expect((prefs.getStringList('profiles') ?? []).single, 'not-json');
      expect(secureData, isEmpty);
    });
  });
}
