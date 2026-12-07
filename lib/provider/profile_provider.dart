import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_flutter_webrtc/model/profile_model.dart';
import 'package:telnyx_flutter_webrtc/utils/secure_credential_store.dart';

class ProfileProvider with ChangeNotifier {
  static const String _profilesKey = 'profiles';
  static const String _selectedProfileKey = 'selected_profile';
  static const String _isDevEnvironmentKey = 'is_dev_environment';
  final SecureCredentialStore _credentials;
  Future<void>? _loadFuture;
  List<Profile> _profiles = [];
  Profile? _selectedProfile;

  ProfileProvider({SecureCredentialStore? credentials})
    : _credentials = credentials ?? SecureCredentialStore() {
    _loadFuture = _loadProfiles();
  }

  List<Profile> get profiles => _profiles;
  Profile? get selectedProfile => _selectedProfile;

  /// SharedPreferences key holding the persisted development-environment
  /// flag. Public so other isolates (background push handlers) read the
  /// same source of truth as the UI footer.
  static const String isDevEnvironmentPrefsKey = _isDevEnvironmentKey;

  /// Completes once [_loadProfiles] has finished reading persisted state.
  /// Connect paths must await this before opening a socket so the persisted
  /// environment flag is authoritative when the host is chosen.
  Future<void> get ready => _readyCompleter.future;

  /// Whether persisted state has been loaded.
  bool get isLoaded => _readyCompleter.isCompleted;

  final Completer<void> _readyCompleter = Completer<void>();

  /// Completes when the initial profile load (and the one-time legacy
  /// plaintext migration) finishes. Production code relies on
  /// [notifyListeners]; tests await this hook instead.
  @visibleForTesting
  Future<void> waitForLoad() => _loadFuture ?? Future.value();

  Future<void> _loadProfiles() async {
    final prefs = await SharedPreferences.getInstance();

    // One-time startup migration: pre-migration app versions stored profile
    // secrets (and the single-credential config keys) as plaintext JSON under
    // SharedPreferences. Ingest them into secure storage and strip the
    // plaintext copies so upgraded installs that auto-login without re-saving
    // do not keep credentials in unencrypted storage (or in Android cloud
    // backups).
    await _credentials.migrateLegacyPlainTextCredentials(prefs);
    await _migrateLegacyProfileStorage(prefs);

    final profilesJson = prefs.getStringList(_profilesKey) ?? [];
    final loadedProfiles = <Profile>[];
    for (final json in profilesJson) {
      final profile = await _loadProfile(json);
      if (profile != null) loadedProfiles.add(profile);
    }
    _profiles = loadedProfiles;

    final selectedProfileJson = prefs.getString(_selectedProfileKey);
    if (selectedProfileJson != null) {
      _selectedProfile = await _loadProfile(selectedProfileJson);
    }

    // Restore environment setting
    _isDevEnvironment = prefs.getBool(_isDevEnvironmentKey) ?? false;

    // Unblock gated connect paths before updating listeners.
    if (!_readyCompleter.isCompleted) {
      _readyCompleter.complete();
    }
    notifyListeners();
  }

  Future<void> _saveProfiles() async {
    // Write the secrets to secure storage before overwriting the plaintext
    // JSON: if the secure write fails, the previous persisted state (and its
    // secrets) is still on disk for the next startup migration to pick up.
    for (final profile in _profiles) {
      await _storeProfileSecrets(profile);
    }
    if (_selectedProfile != null) {
      await _storeProfileSecrets(_selectedProfile!);
    }

    final prefs = await SharedPreferences.getInstance();
    final profilesJson = _profiles
        .map((profile) => jsonEncode(profile.toJson()))
        .toList();
    await prefs.setStringList(_profilesKey, profilesJson);

    if (_selectedProfile != null) {
      await prefs.setString(
        _selectedProfileKey,
        jsonEncode(_selectedProfile!.toJson()),
      );
    } else {
      await prefs.remove(_selectedProfileKey);
    }

    // Save environment setting
    await prefs.setBool(_isDevEnvironmentKey, _isDevEnvironment);
  }

  Future<void> addProfile(Profile profile) async {
    if (_profiles.any((p) => p.sipCallerIDName == profile.sipCallerIDName)) {
      throw Exception('A profile with this name already exists');
    }
    _profiles.add(profile);
    await _saveProfiles();
    notifyListeners();
  }

  Future<void> updateProfile(
    String originalName,
    Profile updatedProfile,
  ) async {
    final index = _profiles.indexWhere(
      (p) => p.sipCallerIDName == originalName,
    );

    if (index == -1) {
      throw Exception('Profile not found');
    }

    // If the name is changing, check if the new name already exists
    if (originalName != updatedProfile.sipCallerIDName) {
      if (_profiles.any(
        (p) => p.sipCallerIDName == updatedProfile.sipCallerIDName,
      )) {
        throw Exception('A profile with this name already exists');
      }
    }

    _profiles[index] = updatedProfile;

    // Update selected profile if it's the one being updated
    if (_selectedProfile?.sipCallerIDName == originalName) {
      _selectedProfile = updatedProfile;
    }

    await _saveProfiles();

    // A rename leaves the old profile-scoped secret keys behind; drop them so
    // the secure store holds secrets only under the current identity.
    if (originalName != updatedProfile.sipCallerIDName) {
      await _credentials.deleteProfileSecrets(originalName);
    }
    notifyListeners();
  }

  Future<void> removeProfile(String name) async {
    _profiles.removeWhere((profile) => profile.sipCallerIDName == name);
    if (_selectedProfile?.sipCallerIDName == name) {
      _selectedProfile = null;
    }
    await _saveProfiles();
    await _credentials.deleteProfileSecrets(name);
    notifyListeners();
  }

  Future<void> selectProfile(String name) async {
    _selectedProfile = _profiles.firstWhere(
      (profile) => profile.sipCallerIDName == name,
    );
    await _saveProfiles();
    notifyListeners();
  }

  Future<void> toggleDebugMode() async {
    if (_selectedProfile != null) {
      final updatedProfile = _selectedProfile!.copyWith(
        isDebug: !_selectedProfile!.isDebug,
      );

      // Update the profile in the list
      final index = _profiles.indexWhere(
        (p) => p.sipCallerIDName == _selectedProfile!.sipCallerIDName,
      );
      if (index != -1) {
        _profiles[index] = updatedProfile;
      }

      // Update the selected profile
      _selectedProfile = updatedProfile;

      await _saveProfiles();
      notifyListeners();
    }
  }

  /// Whether the app is currently using development environment
  bool _isDevEnvironment = false;

  /// Gets whether the app is using development environment
  bool get isDevEnvironment => _isDevEnvironment;

  /// Sets the development environment flag
  ///
  /// When [isDev] is true, the SDK will use development TURN/STUN servers.
  /// When [isDev] is false, the SDK will use production TURN/STUN servers.
  Future<void> setDevEnvironment(bool isDev) async {
    _isDevEnvironment = isDev;
    await _saveProfiles();
    notifyListeners();
  }

  /// Persists [profile]'s secrets under its profile-scoped secure-storage
  /// keys. The profile's identity ([Profile.sipCallerIDName], unique by
  /// construction) is the storage namespace.
  Future<void> _storeProfileSecrets(Profile profile) async {
    final name = profile.sipCallerIDName;
    if (name.isEmpty) return;
    await _credentials.write(
      SecureCredentialStore.profileTokenKey(name),
      profile.token,
    );
    await _credentials.write(
      SecureCredentialStore.profileSipPasswordKey(name),
      profile.sipPassword,
    );
    await _credentials.write(
      SecureCredentialStore.profileNotificationTokenKey(name),
      profile.notificationToken ?? '',
    );
  }

  /// Rebuilds [profile] with the secrets read back from secure storage. A
  /// failing secure-storage read degrades to the non-secret profile instead of
  /// breaking startup.
  Future<Profile> _withSecretsRestored(Profile profile) async {
    final name = profile.sipCallerIDName;
    if (name.isEmpty) return profile;
    try {
      final token = await _credentials.read(
        SecureCredentialStore.profileTokenKey(name),
      );
      final sipPassword = await _credentials.read(
        SecureCredentialStore.profileSipPasswordKey(name),
      );
      final notificationToken = await _credentials.read(
        SecureCredentialStore.profileNotificationTokenKey(name),
      );
      return profile.copyWith(
        token: token ?? profile.token,
        sipPassword: sipPassword ?? profile.sipPassword,
        notificationToken: notificationToken ?? profile.notificationToken,
      );
    } on Exception {
      return profile;
    }
  }

  /// Parses one persisted profile entry, skipping it when malformed.
  Future<Profile?> _loadProfile(String raw) async {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic>) return null;
    final base = Profile.fromJson(decoded);
    return _withSecretsRestored(base);
  }

  /// Rewrites the persisted profile JSON without plaintext secrets, moving
  /// any plaintext secret values found in the legacy format into secure
  /// storage first (without overwriting newer secure-storage values).
  Future<void> _migrateLegacyProfileStorage(SharedPreferences prefs) async {
    final profilesJson = prefs.getStringList(_profilesKey);
    if (profilesJson != null) {
      await prefs.setStringList(_profilesKey, [
        for (final json in profilesJson) await _redactLegacyProfileJson(json),
      ]);
    }

    final selectedProfileJson = prefs.getString(_selectedProfileKey);
    if (selectedProfileJson != null) {
      await prefs.setString(
        _selectedProfileKey,
        await _redactLegacyProfileJson(selectedProfileJson),
      );
    }
  }

  Future<String> _redactLegacyProfileJson(String raw) async {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return raw;
    }
    if (decoded is! Map<String, dynamic>) return raw;
    final name = decoded['sipCallerIDName'];
    if (name is String && name.isNotEmpty) {
      await _ingestLegacySecret(
        SecureCredentialStore.profileTokenKey(name),
        decoded['token'],
      );
      await _ingestLegacySecret(
        SecureCredentialStore.profileSipPasswordKey(name),
        decoded['sipPassword'],
      );
      await _ingestLegacySecret(
        SecureCredentialStore.profileNotificationTokenKey(name),
        decoded['notificationToken'],
      );
    }
    // Persist the non-secret copy only (matches [Profile.toJson]).
    return jsonEncode(Profile.fromJson(decoded).toJson());
  }

  /// Moves one legacy plaintext secret into secure storage unless secure
  /// storage already holds a newer value. Empty values are not migrated.
  Future<void> _ingestLegacySecret(String storeKey, Object? plaintext) async {
    if (plaintext is! String || plaintext.isEmpty) return;
    if (await _credentials.read(storeKey) != null) return;
    await _credentials.write(storeKey, plaintext);
  }
}
