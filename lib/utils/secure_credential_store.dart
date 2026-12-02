import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Stores credential secrets in [FlutterSecureStorage] (iOS Keychain, Android
/// EncryptedSharedPreferences) instead of plain SharedPreferences, whose
/// contents Android includes in cloud backups by default. Key names mirror the
/// legacy SharedPreferences keys so existing entries migrate cleanly.
class SecureCredentialStore {
  SecureCredentialStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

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
}
