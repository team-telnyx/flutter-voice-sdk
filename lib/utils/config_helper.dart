import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_flutter_webrtc/utils/secure_credential_store.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/tx_server_configuration.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';
import 'package:telnyx_flutter_webrtc/provider/profile_provider.dart';
import 'package:telnyx_flutter_webrtc/utils/custom_sdk_logger.dart';

/// A utility class to help with retrieving stored configuration.
class ConfigHelper {
  /// Secrets (SIP password, SIP token, push token) live in secure storage,
  /// not SharedPreferences — see [SecureCredentialStore].
  static final SecureCredentialStore _secureCredentials =
      SecureCredentialStore();

  /// SharedPreferences key holding the main-isolate CallKit heartbeat: the
  /// epoch milliseconds of the last liveness signal from the main isolate.
  static const String _callKitOwnerHeartbeatKey =
      'callkit_main_isolate_heartbeat_ms';

  /// Records a liveness signal for the main isolate. The main isolate touches
  /// this on startup, on lifecycle changes, on CallKit events and through a
  /// periodic timer; the FCM background isolate reads it so exactly one
  /// listener handles and reports a CallKit decline.
  static Future<void> touchCallKitOwnerHeartbeat() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      _callKitOwnerHeartbeatKey,
      DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// Whether the main isolate is likely still alive. An absent or stale
  /// heartbeat (app terminated, only the background isolate running) hands
  /// CallKit declines back to the background isolate.
  static Future<bool> callKitMainIsolateAlive({
    Duration maxAge = const Duration(seconds: 90),
  }) async {
    final prefs = await SharedPreferences.getInstance();
    // Background isolates cache their own SharedPreferences snapshot; reload
    // so a heartbeat written by the main isolate after this isolate started
    // is still seen.
    await prefs.reload();
    final heartbeat = prefs.getInt(_callKitOwnerHeartbeatKey);
    if (heartbeat == null) {
      return false;
    }
    final age = DateTime.now().millisecondsSinceEpoch - heartbeat;
    return age >= 0 && age < maxAge.inMilliseconds;
  }

  /// Resolves the server configuration from the same persisted
  /// `is_dev_environment` flag the ProfileProvider footer shows. Safe to call
  /// from background isolates that have no ProfileProvider instance; falls
  /// back to production when no value is stored (brand-new installs).
  static Future<TxServerConfiguration> getServerConfigurationFromPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final isDev =
        prefs.getBool(ProfileProvider.isDevEnvironmentPrefsKey) ?? false;
    return isDev
        ? TxServerConfiguration.development()
        : TxServerConfiguration.production();
  }

  /// SharedPreferences key prefix holding the per-call push-decline claim:
  /// the epoch milliseconds at which one isolate claimed the decline for a
  /// call id, so only the first handler logs in with `decline_push` and
  /// reports it.
  static const String _pushDeclineClaimKeyPrefix = 'push_decline_claim_';

  /// Claims exclusive handling of a CallKit decline for [callId]. Returns true
  /// when this caller was the first to claim it; false when another isolate
  /// already holds a fresh claim. Claims expire after [maxAge] so a handler
  /// that dies before acting cannot starve later declines of the same call.
  static Future<bool> claimPushDeclineHandling(
    String? callId, {
    Duration maxAge = const Duration(minutes: 2),
  }) async {
    if (callId == null || callId.isEmpty) {
      // Nothing to dedupe on; let the caller proceed.
      return true;
    }
    final prefs = await SharedPreferences.getInstance();
    // Background isolates cache their own SharedPreferences snapshot; reload
    // so a claim written by the other isolate after this isolate started is
    // still seen.
    await prefs.reload();
    final key = '$_pushDeclineClaimKeyPrefix$callId';
    final now = DateTime.now().millisecondsSinceEpoch;
    final existing = prefs.getInt(key);
    if (existing != null) {
      final age = now - existing;
      if (age >= 0 && age < maxAge.inMilliseconds) {
        return false;
      }
    }
    await prefs.setInt(key, now);
    return true;
  }

  /// SharedPreferences key prefix holding the per-call programmatic CallKit
  /// end mark: the epoch milliseconds at which the app itself asked CallKit
  /// to end a ringing call, so the `actionCallDecline` the plugin re-emits
  /// for that end is not mistaken for a user decline.
  static const String _programmaticCallKitEndKeyPrefix =
      'push_programmatic_end_';

  static Future<MapEntry<SharedPreferences, int?>>
  _programmaticCallKitEndSnapshot(String? callId) async {
    final prefs = await SharedPreferences.getInstance();
    // Background isolates cache their own SharedPreferences snapshot; reload
    // so a mark written by the other isolate after this isolate started is
    // still seen.
    await prefs.reload();
    final markedAt = callId == null || callId.isEmpty
        ? null
        : prefs.getInt('$_programmaticCallKitEndKeyPrefix$callId');
    return MapEntry(prefs, markedAt);
  }

  /// Marks that the app itself is ending the CallKit call [callId].
  static Future<void> markProgrammaticCallKitEnd(String? callId) async {
    if (callId == null || callId.isEmpty) {
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    await prefs.setInt(
      '$_programmaticCallKitEndKeyPrefix$callId',
      DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// Whether a fresh programmatic-end mark exists for [callId], without
  /// removing it so the main isolate can still consume the same mark.
  static Future<bool> hasProgrammaticCallKitEnd(
    String? callId, {
    Duration maxAge = const Duration(minutes: 2),
  }) async {
    final markedAt = (await _programmaticCallKitEndSnapshot(callId)).value;
    if (markedAt == null) {
      return false;
    }
    final age = DateTime.now().millisecondsSinceEpoch - markedAt;
    return age >= 0 && age < maxAge.inMilliseconds;
  }

  /// Consumes a fresh programmatic-end mark for [callId]. Returns true (and
  /// removes the mark) when the mark exists and is younger than [maxAge], so
  /// a programmatic end is treated at most once as not-a-user-action.
  static Future<bool> consumeProgrammaticCallKitEnd(
    String? callId, {
    Duration maxAge = const Duration(minutes: 2),
  }) async {
    final snapshot = await _programmaticCallKitEndSnapshot(callId);
    final prefs = snapshot.key;
    final markedAt = snapshot.value;
    if (markedAt == null) {
      return false;
    }
    final age = DateTime.now().millisecondsSinceEpoch - markedAt;
    final fresh = age >= 0 && age < maxAge.inMilliseconds;
    if (fresh) {
      await prefs.remove('$_programmaticCallKitEndKeyPrefix$callId');
    }
    return fresh;
  }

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
