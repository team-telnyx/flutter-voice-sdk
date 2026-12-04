import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:telnyx_webrtc/utils/logging/global_logger.dart';

/// Backing contract for the persistent reconnect identity storage
/// (voice_sdk_id, session id, pinned region).
///
/// Production uses `flutter_secure_storage`:
/// - iOS: Keychain item with a `KeychainAccessibility.unlocked_this_device`
///   accessibility class — the item never migrates to a new device and is
///   excluded from iCloud device backups.
/// - Android: `EncryptedSharedPreferences` backed by an Android Keystore
///   master key (host apps that enable cloud backup must also exclude the
///   secure-storage prefs file via their backup rules).
///
/// Tests inject a plain in-memory implementation via
/// [ReconnectTokenStore.setSecureBackendForTesting].
abstract class SecureReconnectStorage {
  /// Creates the contract.
  const SecureReconnectStorage();

  /// Reads the value stored under [key], or null when absent.
  Future<String?> read(String key);

  /// Stores [value] under [key].
  Future<void> write(String key, String value);

  /// Deletes the entry stored under [key], if any.
  Future<void> delete(String key);
}

/// The production backend backed by `flutter_secure_storage`.
///
/// - iOS: Keychain item with a this-device-only accessibility class, so the
///   item never migrates to a new device and is excluded from iCloud device
///   backups.
/// - Android: `EncryptedSharedPreferences` protected by an Android Keystore
///   master key (the master key itself is never backed up).
class FlutterSecureReconnectStorage implements SecureReconnectStorage {
  /// Creates the production backend with the backup-exclusion options.
  const FlutterSecureReconnectStorage();

  /// The iOS Keychain options used for every reconnect identity entry.
  final IOSOptions iOptions = const IOSOptions(
    accessibility: KeychainAccessibility.unlocked_this_device,
    synchronizable: false,
  );

  /// The Android options used for every reconnect identity entry.
  final AndroidOptions aOptions = const AndroidOptions(
    encryptedSharedPreferences: true,
  );

  FlutterSecureStorage get _storage => FlutterSecureStorage(
        aOptions: aOptions,
        iOptions: iOptions,
      );

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// In-memory secure-storage stand-in for the reconnect identity backend.
///
/// Test-only convenience so any suite can make the reconnect identity
/// storage deterministic (no platform channel involved) without each one
/// re-implementing the contract. The store's security semantics (payload
/// expiry, legacy plaintext migration) live inside the store, so the fake
/// stays a plain key-value map.
@visibleForTesting
class InMemorySecureReconnectStorage implements SecureReconnectStorage {
  /// Creates the fake with an optionally pre-seeded map.
  InMemorySecureReconnectStorage({Map<String, String>? seed})
      : values = seed ?? <String, String>{};

  /// Backing map, exposed so tests can inspect/seed state.
  final Map<String, String> values;

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

/// Internal serialization of a secret with its persistence metadata.
class _ReconnectIdentityPayload {
  final String value;
  final int storedAt;
  final int? expiresAt;

  const _ReconnectIdentityPayload({
    required this.value,
    required this.storedAt,
    this.expiresAt,
  });

  String encode() => jsonEncode(<String, dynamic>{
        'value': value,
        'storedAt': storedAt,
        'expiresAt': expiresAt,
      });

  static _ReconnectIdentityPayload? tryDecode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final value = decoded['value'];
      if (value is! String) return null;
      return _ReconnectIdentityPayload(
        value: value,
        storedAt: decoded['storedAt'] is int ? decoded['storedAt'] as int : 0,
        expiresAt:
            decoded['expiresAt'] is int ? decoded['expiresAt'] as int : null,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Stores and retrieves the reconnect token (voice_sdk_id) and session ID
/// for session reattachment after app restart.
///
/// Since 4.5.0 the identity was persisted in plain `SharedPreferences`
/// indefinitely. It now lives in `flutter_secure_storage` with an expiry
/// and is excluded from device backups:
///
/// - iOS: Keychain with a this-device-only accessibility class (excluded
///   from iCloud backups, never migrates to a new device).
/// - Android: EncryptedSharedPreferences protected by an Android Keystore
///   master key. The Keystore key is not part of cloud backups, so restored
///   data cannot be decrypted on another device. Host apps that enable
///   cloud backup should additionally exclude the secure-storage prefs file
///   in their `dataExtractionRules` / `fullBackupContent`.
/// - Web: values live in the browser's own `flutter_secure_storage` storage
///   (window-backed, not part of any device backup).
///
/// Identities persisted by older SDK versions (plain `SharedPreferences`
/// entries under the same keys) are migrated on first access and removed
/// from plain storage.
class ReconnectTokenStore {
  ReconnectTokenStore._();

  static const String _reconnectTokenKey = 'telnyx-voice-sdk-id';
  static const String _sessionIdKey = 'telnyx-voice-sdk-session-id';
  static const String _sessionIdStoredAtKey =
      'telnyx-voice-sdk-session-id-stored-at';
  static const String _activeCallsKey = 'telnyx-voice-sdk-active-calls';
  static const String _regionKey = 'telnyx-voice-sdk-region';

  /// Max age (ms) for the reconnect session ID to be considered fresh.
  static const int reconnectSessionIdMaxAgeMs = 90 * 1000; // 90s

  /// Max age (ms) for the active-calls recovery marker.
  static const int recoveryMarkerMaxAgeMs = 15 * 60 * 1000; // 15 min

  /// Max age (ms) for the reconnect token (voice_sdk_id) itself.
  ///
  /// The JS SDK keeps the equivalent value only for the browser session; the
  /// mobile SDK has to survive an app restart for reattachment, so a bounded
  /// 24h TTL replaces the previous indefinite retention.
  static const int reconnectTokenMaxAgeMs = 24 * 60 * 60 * 1000; // 24h

  static SecureReconnectStorage _secureBackend =
      const FlutterSecureReconnectStorage();

  /// The backend currently used by the store. For testing only.
  @visibleForTesting
  static SecureReconnectStorage get secureBackendForTesting => _secureBackend;

  /// Replaces the secure-storage backend. For testing only.
  @visibleForTesting
  static void setSecureBackendForTesting(SecureReconnectStorage backend) {
    _secureBackend = backend;
  }

  /// Restores the production secure-storage backend. For testing only.
  @visibleForTesting
  static void resetSecureBackendForTesting() {
    _secureBackend = const FlutterSecureReconnectStorage();
  }

  // ── Resilient backend accessors (VSDK-1317 review) ─────────────
  //
  // The reconnect identity is convenience data: every caller already treats
  // a null/absent identity as "no reattachment available". Storage
  // failures (e.g. MissingPluginException in a host/test environment
  // without the plugin) must therefore degrade to "absent" instead of
  // propagating and changing the connect path's event ordering.

  static Future<String?> _readSecure(String key) async {
    try {
      return await _secureBackend.read(key);
    } catch (e) {
      GlobalLogger()
          .w('ReconnectTokenStore: secure read failed for "$key": $e');
      return null;
    }
  }

  static Future<void> _writeSecure(String key, String value) async {
    try {
      await _secureBackend.write(key, value);
    } catch (e) {
      GlobalLogger()
          .w('ReconnectTokenStore: secure write failed for "$key": $e');
    }
  }

  static Future<void> _deleteSecure(String key) async {
    try {
      await _secureBackend.delete(key);
    } catch (e) {
      GlobalLogger()
          .w('ReconnectTokenStore: secure delete failed for "$key": $e');
    }
  }

  // ── Reconnect token (voice_sdk_id) ────────────────────────────

  /// Get the stored reconnect token (voice_sdk_id) when still valid.
  ///
  /// Returns null when nothing is stored, when the stored token is expired
  /// (expired entries are cleaned up), or when the payload is malformed.
  static Future<String?> getReconnectToken({int? now}) async {
    await _migrateLegacyPlaintextIfNeeded();
    final payload = _ReconnectIdentityPayload.tryDecode(
      await _readSecure(_reconnectTokenKey),
    );
    if (payload == null) {
      await _deleteSecure(_reconnectTokenKey);
      return null;
    }

    final currentTime = now ?? DateTime.now().millisecondsSinceEpoch;
    if (_isExpired(payload, now: currentTime)) {
      await _deleteSecure(_reconnectTokenKey);
      return null;
    }

    return payload.value;
  }

  /// Store the reconnect token.
  ///
  /// The token is stored with an expiry of [reconnectTokenMaxAgeMs] and any
  /// legacy plain-SharedPreferences copy of the identity is removed.
  static Future<void> setReconnectToken(String token, {int? storedAt}) async {
    final effectiveStoredAt = storedAt ?? DateTime.now().millisecondsSinceEpoch;
    await _writeSecure(
      _reconnectTokenKey,
      _ReconnectIdentityPayload(
        value: token,
        storedAt: effectiveStoredAt,
        expiresAt: effectiveStoredAt + reconnectTokenMaxAgeMs,
      ).encode(),
    );
    await _removeLegacyPlaintextEntries();
  }

  // ── Reconnect session ID ──────────────────────────────────────

  /// Get the stored session ID if it's still fresh, null otherwise.
  ///
  /// If the session ID is stale (> 90s), the stored entries are cleaned up.
  static Future<String?> getReconnectSessionId({int? now}) async {
    await _migrateLegacyPlaintextIfNeeded();
    final payload = _ReconnectIdentityPayload.tryDecode(
      await _readSecure(_sessionIdKey),
    );
    if (payload == null) {
      await _deleteSecure(_sessionIdKey);
      return null;
    }

    final currentTime = now ?? DateTime.now().millisecondsSinceEpoch;
    if (currentTime - payload.storedAt > reconnectSessionIdMaxAgeMs) {
      // Stale — clean up
      await _deleteSecure(_sessionIdKey);
      return null;
    }

    return payload.value;
  }

  /// Store the session ID with a timestamp.
  static Future<void> setReconnectSessionId(
    String sessionId, {
    int? storedAt,
  }) async {
    final effectiveStoredAt = storedAt ?? DateTime.now().millisecondsSinceEpoch;
    await _writeSecure(
      _sessionIdKey,
      _ReconnectIdentityPayload(
        value: sessionId,
        storedAt: effectiveStoredAt,
        expiresAt: effectiveStoredAt + reconnectSessionIdMaxAgeMs,
      ).encode(),
    );
    await _removeLegacyPlaintextEntries();
  }

  /// Check if the reconnect session ID is fresh (within max age).
  ///
  /// Expired entries are cleaned up here too, mirroring
  /// [getReconnectSessionId], so a freshness check never leaves a stale
  /// payload behind (VSDK-1317 review).
  static Future<bool> isReconnectSessionIdFresh({int? now}) async {
    await _migrateLegacyPlaintextIfNeeded();
    final payload = _ReconnectIdentityPayload.tryDecode(
      await _readSecure(_sessionIdKey),
    );
    if (payload == null) return false;

    final currentTime = now ?? DateTime.now().millisecondsSinceEpoch;
    final isFresh =
        currentTime - payload.storedAt <= reconnectSessionIdMaxAgeMs;
    if (!isFresh) {
      // Stale — clean up (parity with getReconnectSessionId).
      await _deleteSecure(_sessionIdKey);
      return false;
    }
    return true;
  }

  // ── Pinned region (VSDK-1197 / VSDK-1128 parity) ─────────────

  /// Get the region the stored reconnect identity was persisted under.
  static Future<String?> getReconnectRegion() async {
    await _migrateLegacyPlaintextIfNeeded();
    return _readSecure(_regionKey);
  }

  /// Store the region the reconnect identity belongs to so a later connect
  /// can detect a region change and drop the stale identity (VSDK-1128
  /// parity: a stale identity would re-anchor the new session on the
  /// previous region's gateway).
  static Future<void> setReconnectRegion(String region) async {
    await _writeSecure(_regionKey, region);
    await _removeLegacyPlaintextEntries();
  }

  /// Remove the persisted reconnect token and session id (leaving the
  /// active-calls recovery marker untouched — it is cleared separately).
  ///
  /// Used when the pinned region changes so a stale identity cannot anchor
  /// the new session on the previous region's gateway (VSDK-1128 parity).
  static Future<void> clearReconnectIdentity() async {
    await _deleteSecure(_reconnectTokenKey);
    await _deleteSecure(_sessionIdKey);
    await _deleteSecure(_regionKey);
    await _removeLegacyPlaintextEntries();
  }

  // ── Active calls recovery marker ──────────────────────────────

  /// Get the stored active-calls recovery marker if still fresh.
  ///
  /// Returns null when:
  /// - Nothing is stored
  /// - The calls list is empty
  /// - The marker is stale (> 15 min)
  /// - The stored JSON is malformed
  ///
  /// Stale or malformed entries are cleaned up automatically.
  static Future<StoredActiveCalls?> getActiveCallsRecoveryMarker({
    int? now,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_activeCallsKey);
    if (raw == null || raw.isEmpty) return null;

    try {
      final parsed = jsonDecode(raw) as Map<String, dynamic>;
      final callsList = parsed['calls'] as List?;
      if (callsList == null || callsList.isEmpty) {
        await prefs.remove(_activeCallsKey);
        return null;
      }

      final storedAt = parsed['storedAt'] as int?;
      if (storedAt == null) {
        await prefs.remove(_activeCallsKey);
        return null;
      }

      final currentTime = now ?? DateTime.now().millisecondsSinceEpoch;
      if (currentTime - storedAt > recoveryMarkerMaxAgeMs) {
        await prefs.remove(_activeCallsKey);
        return null;
      }

      return StoredActiveCalls.fromJson(parsed);
    } catch (_) {
      await prefs.remove(_activeCallsKey);
      return null;
    }
  }

  /// Persist the active-calls recovery marker.
  ///
  /// If [calls] is empty, the existing marker is cleared (no point
  /// storing an empty recovery marker).
  static Future<void> setActiveCallsRecoveryMarker(
    List<StoredActiveCall> calls,
    String sessionId, {
    int? storedAt,
  }) async {
    if (calls.isEmpty) {
      await clearActiveCallsRecoveryMarker();
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    final payload = StoredActiveCalls(
      sessionId: sessionId,
      calls: calls,
      storedAt: storedAt ?? DateTime.now().millisecondsSinceEpoch,
    );
    await prefs.setString(_activeCallsKey, jsonEncode(payload.toJson()));
  }

  /// Remove the active-calls recovery marker.
  static Future<void> clearActiveCallsRecoveryMarker() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_activeCallsKey);
  }

  // ── Clear all ─────────────────────────────────────────────────

  /// Clear all reconnect-related storage.
  static Future<void> clearAll() async {
    await clearReconnectIdentity();
    await clearActiveCallsRecoveryMarker();
  }

  // ── Legacy plaintext migration (VSDK-1317) ────────────────────

  /// Moves any reconnect identity persisted by SDK versions before the
  /// secure-storage switch (plain `SharedPreferences` entries under the
  /// same keys) into the secure backend and deletes the plain entries.
  ///
  /// Idempotent: once the plain entries are gone this is a no-op beyond the
  /// SharedPreferences lookup. Failures are logged and never block the
  /// read; the plain entry is only deleted after the secure write succeeds.
  static Future<void> _migrateLegacyPlaintextIfNeeded() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final legacyToken = prefs.getString(_reconnectTokenKey);
      if (legacyToken != null) {
        final migrated = _ReconnectIdentityPayload(
          value: legacyToken,
          storedAt: DateTime.now().millisecondsSinceEpoch,
          expiresAt:
              DateTime.now().millisecondsSinceEpoch + reconnectTokenMaxAgeMs,
        );
        await _secureBackend.write(_reconnectTokenKey, migrated.encode());
        await prefs.remove(_reconnectTokenKey);
      }

      final legacySessionId = prefs.getString(_sessionIdKey);
      if (legacySessionId != null) {
        final legacyStoredAt = prefs.getInt(_sessionIdStoredAtKey) ??
            DateTime.now().millisecondsSinceEpoch;
        final migrated = _ReconnectIdentityPayload(
          value: legacySessionId,
          storedAt: legacyStoredAt,
          expiresAt: legacyStoredAt + reconnectSessionIdMaxAgeMs,
        );
        await _secureBackend.write(_sessionIdKey, migrated.encode());
        await prefs.remove(_sessionIdKey);
      }
      if (prefs.containsKey(_sessionIdStoredAtKey)) {
        await prefs.remove(_sessionIdStoredAtKey);
      }

      final legacyRegion = prefs.getString(_regionKey);
      if (legacyRegion != null) {
        await _secureBackend.write(_regionKey, legacyRegion);
        await prefs.remove(_regionKey);
      }
    } catch (e) {
      GlobalLogger()
          .w('ReconnectTokenStore: legacy migration failed, will retry: $e');
    }
  }

  /// Removes every legacy plain-SharedPreferences copy of the reconnect
  /// identity, regardless of the secure backend state. Used by the write
  /// paths so plain copies never outlive a successful secure write.
  static Future<void> _removeLegacyPlaintextEntries() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_reconnectTokenKey);
      await prefs.remove(_sessionIdKey);
      await prefs.remove(_sessionIdStoredAtKey);
      await prefs.remove(_regionKey);
    } catch (e) {
      GlobalLogger().w(
        'ReconnectTokenStore: failed to remove legacy plaintext entries: $e',
      );
    }
  }

  /// Whether [payload]'s expiry is in the past relative to [now].
  static bool _isExpired(_ReconnectIdentityPayload payload, {int? now}) {
    final expiresAt = payload.expiresAt;
    if (expiresAt == null) return false;
    final currentTime = now ?? DateTime.now().millisecondsSinceEpoch;
    return currentTime > expiresAt;
  }
}

/// Narrow projection of an active call for persistence.
///
/// Only [id] and [customHeaders] are stored — no SDP, credentials,
/// streams, or peer connection references.
class StoredActiveCall {
  /// The unique identifier of the stored call.
  final String id;

  /// Custom SIP headers associated with the call.
  final List<Map<String, String>> customHeaders;

  /// Creates a stored active-call projection.
  StoredActiveCall({required this.id, required this.customHeaders});

  /// Serializes this stored call to a JSON-encodable map.
  Map<String, dynamic> toJson() => {
        'id': id,
        'customHeaders': customHeaders,
      };

  /// Creates a stored active call from a decoded JSON map.
  factory StoredActiveCall.fromJson(Map<String, dynamic> json) {
    return StoredActiveCall(
      id: json['id'] as String,
      customHeaders: (json['customHeaders'] as List? ?? [])
          .map((e) => Map<String, String>.from(e as Map))
          .toList(),
    );
  }
}

/// Stored active-calls recovery marker persisted across app restarts.
class StoredActiveCalls {
  /// The SDK session identifier these calls belong to.
  final String sessionId;

  /// The active calls captured for recovery.
  final List<StoredActiveCall> calls;

  /// Epoch timestamp in ms when this marker was persisted.
  final int storedAt;

  /// Creates a stored active-calls recovery marker.
  StoredActiveCalls({
    required this.sessionId,
    required this.calls,
    required this.storedAt,
  });

  /// Serializes this recovery marker to a JSON-encodable map.
  Map<String, dynamic> toJson() => {
        'sessionId': sessionId,
        'calls': calls.map((c) => c.toJson()).toList(),
        'storedAt': storedAt,
      };

  /// Creates a stored active-calls marker from a decoded JSON map.
  factory StoredActiveCalls.fromJson(Map<String, dynamic> json) {
    return StoredActiveCalls(
      sessionId: json['sessionId'] as String,
      calls: (json['calls'] as List)
          .map((c) => StoredActiveCall.fromJson(c as Map<String, dynamic>))
          .toList(),
      storedAt: json['storedAt'] as int,
    );
  }
}
