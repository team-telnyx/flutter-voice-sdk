import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Stores credential secrets in [FlutterSecureStorage] (iOS Keychain, Android
/// EncryptedSharedPreferences) instead of plain SharedPreferences, whose
/// contents Android includes in cloud backups by default. Key names mirror the
/// legacy SharedPreferences keys so existing entries migrate cleanly.
class SecureCredentialStore {
  SecureCredentialStore({FlutterSecureStorage? storage})
    : _storage = storage ?? defaultStorage;

  /// Production storage. On Android it MUST use the same mode as the Telnyx
  /// SDK's reconnect-identity store (EncryptedSharedPreferences):
  /// flutter_secure_storage keeps one native store per process, and an SDK
  /// call with encryptedSharedPreferences=true migrates entries written
  /// without it out of reach of non-encrypted reads, so the saved password
  /// read back as missing after the first SDK login. Existing entries written
  /// in the old mode are migrated by the plugin on first access.
  static const FlutterSecureStorage defaultStorage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  /// SIP token used for token-based logins.
  static const String tokenKey = 'token';

  /// SIP password used for credential-based logins.
  static const String sipPasswordKey = 'sipPassword';

  /// Push notification token handed to the platform push services.
  static const String notificationTokenKey = 'notificationToken';

  /// SharedPreferences keys that held these secrets in plain text before the
  /// flutter_secure_storage migration. They are purged on save and on clear so
  /// credentials stored by earlier app versions do not linger in unencrypted
  /// storage or in Android cloud backups. Keeping the list here pins the
  /// migration surface in one place.
  static const List<String> legacyPlainTextKeys = <String>[
    tokenKey,
    sipPasswordKey,
    notificationTokenKey,
  ];

  final FlutterSecureStorage _storage;

  Future<String?> read(String key) => _storage.read(key: key);

  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  Future<void> delete(String key) => _storage.delete(key: key);

  /// Removes every secret key from secure storage.
  Future<void> clear() async {
    for (final key in legacyPlainTextKeys) {
      await _storage.delete(key: key);
    }
  }

  /// Secure-storage key for the SIP token of the profile named [name].
  static String profileTokenKey(String name) => 'profile:$name:token';

  /// Secure-storage key for the SIP password of the profile named [name].
  static String profileSipPasswordKey(String name) =>
      'profile:$name:sipPassword';

  /// Secure-storage key for the push notification token of the profile named
  /// [name].
  static String profileNotificationTokenKey(String name) =>
      'profile:$name:notificationToken';

  /// Every profile-scoped secret key stored for the profile named [name].
  static List<String> profileSecretKeys(String name) => <String>[
    profileTokenKey(name),
    profileSipPasswordKey(name),
    profileNotificationTokenKey(name),
  ];

  /// Deletes every profile-scoped secret key stored for [name].
  Future<void> deleteProfileSecrets(String name) async {
    for (final key in profileSecretKeys(name)) {
      await _storage.delete(key: key);
    }
  }

  /// One-time startup migration for credentials stored by app versions that
  /// predate the flutter_secure_storage migration: each legacy plaintext
  /// SharedPreferences key is moved into secure storage (when secure storage
  /// does not already hold a newer value) and then removed, so plaintext
  /// copies do not linger in unencrypted storage or in Android cloud backups.
  ///
  /// Runs at startup (see [ProfileProvider]) because pre-migration installs
  /// that auto-login without re-saving never trigger the save-or-clear
  /// purges.
  Future<void> migrateLegacyPlainTextCredentials(
    SharedPreferences prefs,
  ) async {
    for (final key in legacyPlainTextKeys) {
      final value = prefs.getString(key);
      if (value == null) continue;
      if (value.isNotEmpty) {
        if (await read(key) == null) {
          await write(key, value);
        }
      }
      await prefs.remove(key);
    }
  }
}
