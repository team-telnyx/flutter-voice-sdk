import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// One push delivery receipt recorded by the FCM background isolate.
///
/// The background isolate sees the OS delivery callback but owns no reporting
/// client, so it records what it observed — the delivery push id, the receipt
/// time and the notification presentation timing — and the main isolate
/// replays the observation through its reporting owner when the SDK first
/// handles that call's push. Only ids and timestamps are stored.
class PendingPushReceipt {
  /// Creates one receipt with the delivery's observed ids and timestamps.
  PendingPushReceipt({
    required this.pushId,
    required this.messageKind,
    required this.recordedAtMs,
    this.voiceSdkId,
    this.callId,
    this.provider,
    this.channel,
    this.receivedAtIso,
    this.presentationRequestedAtIso,
    this.presentationResultAtIso,
    this.presentationSucceeded,
    this.presentationDurationMs,
    this.removalRequestedAtIso,
    this.removalReason,
    this.removalResultAtIso,
    this.removalSucceeded,
    this.removalDurationMs,
  });

  /// The delivery correlation id minted by the background isolate.
  final String pushId;

  /// Correlation key from the push metadata, when present.
  final String? voiceSdkId;

  /// Correlation key from the push metadata, when present.
  final String? callId;

  /// What the push is about (`incoming_call` / `missed_call`).
  final String messageKind;

  /// The delivery service (`'fcm'`) when known.
  final String? provider;

  /// The delivery channel (`'fcm_data'`) when known.
  final String? channel;

  /// When the FCM callback handed over the payload.
  final String? receivedAtIso;

  /// Notification presentation request time, before
  /// `NotificationService.showNotification` ran.
  final String? presentationRequestedAtIso;

  /// Notification presentation result time, after the show call returned.
  final String? presentationResultAtIso;

  /// Whether the presentation API call completed without throwing.
  final bool? presentationSucceeded;

  /// Measured presentation duration in milliseconds, when both timings exist.
  final double? presentationDurationMs;

  /// Missed-call push removal request against the incoming-call notification.
  final String? removalRequestedAtIso;

  /// Why the notification removal was requested (for example `call_missed`).
  final String? removalReason;

  /// Missed-call push removal result, after the removal call returned.
  final String? removalResultAtIso;

  /// Whether the removal API call completed without throwing.
  final bool? removalSucceeded;

  /// Measured removal duration in milliseconds, when both timings exist.
  final double? removalDurationMs;

  /// Epoch ms when this entry was persisted; drives the TTL.
  final int recordedAtMs;

  /// Serializes this receipt to a JSON-encodable map.
  Map<String, dynamic> toJson() => {
        'push_id': pushId,
        if (voiceSdkId != null) 'voice_sdk_id': voiceSdkId,
        if (callId != null) 'call_id': callId,
        'message_kind': messageKind,
        if (provider != null) 'provider': provider,
        if (channel != null) 'channel': channel,
        if (receivedAtIso != null) 'received_at': receivedAtIso,
        if (presentationRequestedAtIso != null)
          'presentation_requested_at': presentationRequestedAtIso,
        if (presentationResultAtIso != null)
          'presentation_result_at': presentationResultAtIso,
        if (presentationSucceeded != null)
          'presentation_succeeded': presentationSucceeded,
        if (presentationDurationMs != null)
          'presentation_duration_ms': presentationDurationMs,
        if (removalRequestedAtIso != null)
          'removal_requested_at': removalRequestedAtIso,
        if (removalReason != null) 'removal_reason': removalReason,
        if (removalResultAtIso != null)
          'removal_result_at': removalResultAtIso,
        if (removalSucceeded != null) 'removal_succeeded': removalSucceeded,
        if (removalDurationMs != null)
          'removal_duration_ms': removalDurationMs,
        'recorded_at_ms': recordedAtMs,
      };

  /// Reads back a receipt persisted by [PendingPushReceiptStore.record].
  factory PendingPushReceipt.fromJson(Map<String, dynamic> json) {
    double? number(Object? value) => value is num ? value.toDouble() : null;
    return PendingPushReceipt(
      pushId: json['push_id'] as String,
      messageKind: json['message_kind'] as String,
      recordedAtMs: json['recorded_at_ms'] as int,
      voiceSdkId: json['voice_sdk_id'] as String?,
      callId: json['call_id'] as String?,
      provider: json['provider'] as String?,
      channel: json['channel'] as String?,
      receivedAtIso: json['received_at'] as String?,
      presentationRequestedAtIso: json['presentation_requested_at'] as String?,
      presentationResultAtIso: json['presentation_result_at'] as String?,
      presentationSucceeded: json['presentation_succeeded'] as bool?,
      presentationDurationMs: number(json['presentation_duration_ms']),
      removalRequestedAtIso: json['removal_requested_at'] as String?,
      removalReason: json['removal_reason'] as String?,
      removalResultAtIso: json['removal_result_at'] as String?,
      removalSucceeded: json['removal_succeeded'] as bool?,
      removalDurationMs: number(json['removal_duration_ms']),
    );
  }
}

/// Persisted pending push receipts shared between the FCM background isolate
/// and the main isolate.
///
/// Entries are keyed by call id and message kind, expire after [ttl]
/// (missed-kind entries after [missedCallTtl]) and are capped at [maxEntries]
/// (oldest dropped first). Every read and write re-loads the SharedPreferences
/// snapshot first so a receipt written by the background isolate is visible to
/// the main isolate, which caches its own snapshot. Consuming is take-and-
/// delete: a receipt is replayed exactly once.
class PendingPushReceiptStore {
  PendingPushReceiptStore._();

  static const String _storageKey = 'telnyx-pending-push-receipts';

  static const String _messageKindIncomingCall = 'incoming_call';
  static const String _messageKindMissedCall = 'missed_call';

  /// How long a pending receipt stays replayable.
  static const Duration ttl = Duration(seconds: 120);

  /// How long a missed-kind receipt stays replayable. The main isolate can
  /// surface a missed delivery long after it arrived (no call handling ever
  /// consumed it), so the removal observation must survive a day.
  static const Duration missedCallTtl = Duration(hours: 24);

  /// How many pending receipts are retained at most.
  static const int maxEntries = 8;

  /// In-isolate mutation queue. Every read-modify-write sequence runs through
  /// it so a consume deletes an entry before any later take in this isolate
  /// can observe it again; cross-isolate writes are covered by the replay
  /// guard the main isolate keeps.
  static Future<void> _mutationQueue = Future<void>.value();

  static Future<T> _synchronized<T>(Future<T> Function() action) {
    final run = _mutationQueue.then((_) => action());
    _mutationQueue = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  /// Persist one receipt, replacing any pending receipt for the same call and
  /// message kind.
  ///
  /// Receipts are keyed by call id; a payload without one cannot be correlated
  /// to the SDK's later processing and is not recorded. An incoming-call
  /// delivery and its missed-call removal coexist so the replay can report the
  /// full delivery observation set.
  static Future<void> record(PendingPushReceipt receipt) {
    if (receipt.callId == null || receipt.callId!.isEmpty) {
      return Future<void>.value();
    }
    return _synchronized<void>(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final entries = _decode(prefs.getString(_storageKey))
        ..removeWhere((entry) => _isStale(entry))
        ..removeWhere(
          (entry) =>
              entry.callId == receipt.callId &&
              entry.messageKind == receipt.messageKind,
        )
        ..add(receipt);
      while (entries.length > maxEntries) {
        entries.removeAt(_oldestIndex(entries));
      }
      await prefs.setString(
        _storageKey,
        jsonEncode(entries.map((entry) => entry.toJson()).toList()),
      );
    });
  }

  /// The push id of the pending incoming-call receipt for [callId], without
  /// consuming anything, or null when none is pending.
  static Future<String?> pendingIncomingPushIdForCall(String? callId) {
    if (callId == null || callId.isEmpty) return Future.value(null);
    return _synchronized(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final entries = _decode(prefs.getString(_storageKey));
      return entries
          .where((entry) => !_isStale(entry))
          .where((entry) => entry.callId == callId)
          .where((entry) => entry.messageKind == _messageKindIncomingCall)
          .map((entry) => entry.pushId)
          .firstOrNull;
    });
  }

  /// Take (consume) every pending receipt recorded for [callId].
  ///
  /// Expired and malformed entries are dropped; taken entries are removed
  /// from storage before the taken list is handed back, so a later consumer
  /// cannot replay the same delivery twice.
  static Future<List<PendingPushReceipt>> takeForCall(String? callId) {
    if (callId == null || callId.isEmpty) return Future.value(const []);
    return _synchronized(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final entries = _decode(prefs.getString(_storageKey));
      final live = entries.where((entry) => !_isStale(entry)).toList();
      final taken =
          live.where((entry) => entry.callId == callId).toList(growable: false);
      if (taken.isEmpty && live.length == entries.length) return const [];
      final remaining =
          live.where((entry) => entry.callId != callId).toList(growable: false);
      await prefs.setString(
        _storageKey,
        jsonEncode(remaining.map((entry) => entry.toJson()).toList()),
      );
      return taken;
    });
  }

  /// Take (consume) every non-expired pending receipt, grouped by call id.
  ///
  /// Used by the client's pending-receipt replay when a delivery was never
  /// handled by a call: the main isolate emits the observations on its next
  /// CallKit event, app resume, FCM message, or client login. Stale entries
  /// are pruned.
  static Future<Map<String, List<PendingPushReceipt>>> takeAll() {
    return _synchronized(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final entries = _decode(prefs.getString(_storageKey));
      final live = entries.where((entry) => !_isStale(entry)).toList();
      if (live.isEmpty) {
        if (entries.isNotEmpty) {
          await prefs.setString(_storageKey, jsonEncode(const <String>[]));
        }
        return const <String, List<PendingPushReceipt>>{};
      }
      await prefs.setString(_storageKey, jsonEncode(const <String>[]));
      final grouped = <String, List<PendingPushReceipt>>{};
      for (final entry in live) {
        final callId = entry.callId;
        if (callId == null || callId.isEmpty) continue;
        (grouped[callId] ??= <PendingPushReceipt>[]).add(entry);
      }
      return grouped;
    });
  }

  static List<PendingPushReceipt> _decode(String? raw) {
    if (raw == null || raw.isEmpty) return <PendingPushReceipt>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <PendingPushReceipt>[];
      return decoded
          .whereType<Map>()
          .map((entry) {
            try {
              return PendingPushReceipt.fromJson(
                Map<String, dynamic>.from(entry),
              );
            } catch (_) {
              return null;
            }
          })
          .whereType<PendingPushReceipt>()
          .toList();
    } catch (_) {
      return <PendingPushReceipt>[];
    }
  }

  static bool _isStale(PendingPushReceipt entry) =>
      DateTime.now().millisecondsSinceEpoch - entry.recordedAtMs >
      (entry.messageKind == _messageKindMissedCall
              ? missedCallTtl
              : ttl)
          .inMilliseconds;

  static int _oldestIndex(List<PendingPushReceipt> entries) {
    var oldest = 0;
    for (var i = 1; i < entries.length; i++) {
      if (entries[i].recordedAtMs < entries[oldest].recordedAtMs) {
        oldest = i;
      }
    }
    return oldest;
  }
}
