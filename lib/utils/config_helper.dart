import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_flutter_webrtc/utils/secure_credential_store.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';
import 'package:telnyx_flutter_webrtc/utils/custom_sdk_logger.dart';

/// A utility class to help with retrieving stored configuration.
class ConfigHelper {
  /// Secrets (SIP password, SIP token, push token) live in secure storage,
  /// not SharedPreferences — see [SecureCredentialStore].
  static final SecureCredentialStore _secureCredentials =
      SecureCredentialStore();

  /// Retrieves stored Credential configuration from secure storage plus
  /// SharedPreferences.
  /// Returns null if required fields are missing.
  static Future<CredentialConfig?> getCredentialConfigFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final sipUser = prefs.getString('sipUser');
      final sipName = prefs.getString('sipName');
      final sipNumber = prefs.getString('sipNumber');
      final forceRelayCandidate = prefs.getBool('forceRelayCandidate') ?? false;
      final sipPassword = await _secureCredentials.read(
        SecureCredentialStore.sipPasswordKey,
      );
      final notificationToken = await _secureCredentials.read(
        SecureCredentialStore.notificationTokenKey,
      );

      if (sipUser != null &&
          sipPassword != null &&
          sipName != null &&
          sipNumber != null) {
        return CredentialConfig(
          sipCallerIDName: sipName,
          sipCallerIDNumber: sipNumber,
          sipUser: sipUser,
          sipPassword: sipPassword,
          notificationToken: notificationToken,
          logLevel: LogLevel.all,
          customLogger: CustomSDKLogger(),
          debug: false,
          reconnectionTimeout: 30000,
          forceRelayCandidate: forceRelayCandidate,
          // Structured errors/warnings + signaling-health monitor are on by
          // default; shown here explicitly for demonstration (VSDK-415/416).
          enableStructuredErrors: true,
          enableSignalingHealthMonitor: true,
          // Opt into inbound media-permission recovery: if the mic permission
          // is missing while answering, the SDK emits a recoverable event so
          // the app can prompt the user and resume() the call (VSDK-417).
          mediaPermissionsRecovery: const MediaPermissionsRecoveryConfig(
            enabled: true,
            timeout: 25000,
          ),
        );
      }
    } catch (e) {
      Logger().e(
        '[ConfigHelper] Error reading CredentialConfig from Prefs: $e',
      );
    }
    return null;
  }

  /// Retrieves stored Token configuration from secure storage plus
  /// SharedPreferences.
  /// Returns null if required fields are missing.
  static Future<TokenConfig?> getTokenConfigFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final sipName = prefs.getString('sipName');
      final sipNumber = prefs.getString('sipNumber');
      final forceRelayCandidate = prefs.getBool('forceRelayCandidate') ?? false;
      final token = await _secureCredentials.read(
        SecureCredentialStore.tokenKey,
      );
      final notificationToken = await _secureCredentials.read(
        SecureCredentialStore.notificationTokenKey,
      );

      if (token != null && sipName != null && sipNumber != null) {
        return TokenConfig(
          sipCallerIDName: sipName,
          sipCallerIDNumber: sipNumber,
          sipToken: token,
          notificationToken: notificationToken,
          logLevel: LogLevel.all,
          customLogger: CustomSDKLogger(),
          debug: false,
          forceRelayCandidate: forceRelayCandidate,
        );
      }
    } catch (e) {
      Logger().e('[ConfigHelper] Error reading TokenConfig from Prefs: $e');
    }
    return null;
  }

  /// Retrieves either Credential or Token configuration from SharedPreferences.
  /// Prefers CredentialConfig if available.
  /// Returns null if neither configuration can be fully retrieved.
  static Future<Object?> getTelnyxConfigFromPrefs() async {
    try {
      Object? config = await getCredentialConfigFromPrefs();
      config ??= await getTokenConfigFromPrefs();
      return config;
    } catch (e) {
      Logger().e('[ConfigHelper] Error reading TelnyxConfig from Prefs: $e');
      return null;
    }
  }
}
