import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/utils/constants.dart';

import 'package:telnyx_webrtc/utils/logging/global_logger.dart';

/// Class to handle the storage of preferences
/// such as metadata and notification settings
class PreferencesStorage {
  /// Key for the notification settings
  static final String notificationKey = Constants.notificationKey;

  /// Returns the stored push handoff (or null when none is stored), after
  /// refreshing the local cache from the platform so a handoff written by
  /// another isolate is observed as soon as it lands. The returned handoff is
  /// cleared; a subsequent read sees an empty store.
  static Future<Map<String, dynamic>?> getMetaData() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    // The push handoff is written by another isolate (the FCM background
    // isolate stores an accept intent, for example) that may still be
    // running its async write while this isolate boots. Each isolate
    // caches the values it read at getInstance() time, so without a
    // reload the pending handoff is never seen. Reload before reading so
    // the handoff is observed as soon as it lands.
    await prefs.reload();
    final String metaData = prefs.getString(notificationKey) ?? '';
    if (metaData.isEmpty) {
      GlobalLogger().d(
        'No PushMetaData found with notification key $notificationKey',
      );
      return null;
    }
    await prefs.setString(notificationKey, '');
    return jsonDecode(metaData);
  }

  /// Save the push metadata to the shared preferences
  static void saveMetadata(String metaData) {
    GlobalLogger().i('Save PushMetaData $metaData');
    saveString(notificationKey, metaData);
  }

  /// Save a string instance to the shared preferences
  static Future<void> saveString(String key, String data) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString(key, data);
  }

  /// Get a string instance from the shared preferences
  static Future<String> getString(String key) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? preferences = prefs.getString(key);
    if (preferences != null) {
      return preferences;
    } else {
      return '';
    }
  }

  /// Save a boolean instance to the shared preferences
  static Future<void> saveBool(bool data, String key) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setBool(key, data);
  }

  /// Get a boolean instance from the shared preferences
  static Future<bool> getBool(String key) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final bool? value = prefs.getBool(key);
    if (value != null) {
      return value;
    } else {
      return false;
    }
  }
}
