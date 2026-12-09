import 'package:flutter_test/flutter_test.dart';
import 'package:telnyx_flutter_webrtc/utils/secure_credential_store.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';

void main() {
  // flutter_secure_storage 9.x on Android keeps ONE native storage object per
  // process and re-initialises it with the options of each call. A call with
  // encryptedSharedPreferences=true migrates every entry written without it
  // into EncryptedSharedPreferences (same "FlutterSecureStorage" file) and
  // removes the original, after which reads with
  // encryptedSharedPreferences=false return null. The SDK's reconnect-identity
  // store uses encryptedSharedPreferences=true, so the demo's profile password
  // and auto-login secrets vanished after the first SDK login: empty password
  // after a restart ("Missing passwd") and a null config for push answer.
  test('demo secure storage uses the SDK reconnect store Android mode', () {
    final demo = SecureCredentialStore.defaultStorage.aOptions.params;
    final sdk = const FlutterSecureReconnectStorage().aOptions.params;

    expect(sdk['encryptedSharedPreferences'], 'true');
    for (final key in <String>[
      'encryptedSharedPreferences',
      'sharedPreferencesName',
      'preferencesKeyPrefix',
    ]) {
      expect(demo[key], sdk[key], reason: 'Android option $key');
    }
  });
}
