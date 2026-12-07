import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// The extra key a missed/answered-elsewhere observation carries so its
/// reports can be correlated to the earlier `incoming_call` delivery.
///
/// Only the push id of the correlated incoming delivery travels in it — never
/// payloads, tokens, caller numbers or names.
const String extraIncomingPushIdKey = 'incoming_push_id';

/// One persisted call id → incoming push id mapping.
class _IncomingPushIdEntry {
  _IncomingPushIdEntry({
    required this.callId,
    required this.pushId,
    required this.recordedAtMs,
  });

  /// The Telnyx call id the incoming_call delivery belongs to.
  final String callId;

  /// The delivery push id minted/recorded/adopted for the incoming_call push.
  final String pushId;

  /// Epoch ms when the mapping was persisted; drives the TTL.
  final int recordedAtMs;

  Map<String, dynamic> toJson() => {
        'call_id': callId,
        'push_id': pushId,
        'recorded_at_ms': recordedAtMs,
      };

  static _IncomingPushIdEntry? fromJson(Map<String, dynamic> json) {
    final callId = json['call_id'];
    final pushId = json['push_id'];
    final recordedAtMs = json['recorded_at_ms'];
    if (callId is! String || callId.isEmpty) return null;
    if (pushId is! String || pushId.isEmpty) return null;
    if (recordedAtMs is! int) return null;
    return _IncomingPushIdEntry(
      callId: callId,
      pushId: pushId,
      recordedAtMs: recordedAtMs,
    );
  }
}

/// Durable `call_id -> incoming_call push id` map shared between the push
/// delivery isolates and the reporting client.
///
/// A missed-call (or answered-elsewhere) cleanup push is a separate delivery
/// that can arrive in a new or cached process after the incoming_call push is
/// consumed, so the pending push receipt — a take-and-delete store — cannot
/// serve as the correlation source. This store keeps the mapping: the push id
/// is written when the incoming_call delivery's id is minted, recorded or
/// adopted, and every push-family observation produced for a cleanup delivery
/// merges `extra.incoming_push_id` from it. Only call ids and push ids are
/// stored.
///
/// Entries expire after [ttl] and the store is capped at [maxEntries] (oldest
/// dropped first). Every read and write re-loads the SharedPreferences
/// snapshot first so a mapping written by a background isolate is visible to
/// the main isolate, which caches its own snapshot. A call id already mapped
/// keeps its recorded id: the first incoming_call delivery for the call is
/// the correlation target.
class IncomingPushIdStore {
  IncomingPushIdStore._();

  static const String _storageKey = 'telnyx-incoming-push-ids';

  /// How long a mapping stays correlatable. The missed-call cleanup push can
  /// surface long after the incoming delivery, so the mapping survives a day.
  static const Duration ttl = Duration(hours: 24);

  /// How many mappings are retained at most.
  static const int maxEntries = 32;

  /// In-isolate mutation queue, mirroring the pending-receipt store: every
  /// read-modify-write sequence runs through it so no write in this isolate
  /// is lost to a concurrent one.
  static Future<void> _mutationQueue = Future<void>.value();

  static Future<T> _synchronized<T>(Future<T> Function() action) {
    final run = _mutationQueue.then((_) => action());
    _mutationQueue = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  /// Records the push id minted, recorded or adopted for [callId]'s
  /// `incoming_call` delivery. Malformed input, store failures and an already
  /// mapped call id are silently ignored: correlation must never break push
  /// handling.
  static Future<void> recordIncomingPushId({
    required String? callId,
    required String? pushId,
  }) {
    if (callId == null || callId.isEmpty) return Future<void>.value();
    if (pushId == null || pushId.isEmpty) return Future<void>.value();
    return _synchronized<void>(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        final entries = _decode(prefs.getString(_storageKey))
          ..removeWhere((entry) => _isStale(entry));
        if (entries.any((entry) => entry.callId == callId)) return;
        entries.add(
          _IncomingPushIdEntry(
            callId: callId,
            pushId: pushId,
            recordedAtMs: DateTime.now().millisecondsSinceEpoch,
          ),
        );
        while (entries.length > maxEntries) {
          entries.removeAt(_oldestIndex(entries));
        }
        await prefs.setString(
          _storageKey,
          jsonEncode(entries.map((entry) => entry.toJson()).toList()),
        );
      } catch (_) {
        // A store failure (no platform binding in a test, for instance) must
        // never break push handling.
      }
    });
  }

  /// The recorded incoming push id for [callId], or null when none is known.
  /// Unknown mappings are never synthesized from the call id.
  static Future<String?> incomingPushIdForCall(String? callId) async {
    if (callId == null || callId.isEmpty) return null;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final entries = _decode(prefs.getString(_storageKey))
        ..removeWhere((entry) => _isStale(entry));
      return entries
          .where((entry) => entry.callId == callId)
          .map((entry) => entry.pushId)
          .firstOrNull;
    } catch (_) {
      return null;
    }
  }

  static List<_IncomingPushIdEntry> _decode(String? raw) {
    if (raw == null || raw.isEmpty) return <_IncomingPushIdEntry>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <_IncomingPushIdEntry>[];
      return decoded
          .whereType<Map>()
          .map(
            (entry) =>
                _IncomingPushIdEntry.fromJson(Map<String, dynamic>.from(entry)),
          )
          .whereType<_IncomingPushIdEntry>()
          .toList();
    } catch (_) {
      return <_IncomingPushIdEntry>[];
    }
  }

  static bool _isStale(_IncomingPushIdEntry entry) =>
      DateTime.now().millisecondsSinceEpoch - entry.recordedAtMs >
      ttl.inMilliseconds;

  static int _oldestIndex(List<_IncomingPushIdEntry> entries) {
    var oldest = 0;
    for (var i = 1; i < entries.length; i++) {
      if (entries[i].recordedAtMs < entries[oldest].recordedAtMs) {
        oldest = i;
      }
    }
    return oldest;
  }
}
