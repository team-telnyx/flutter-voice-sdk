import 'dart:async';

import 'package:telnyx_webrtc/telnyx_client.dart';

/// Schedules the flutter_callkit_incoming teardown for ended calls so the
/// plugin's call foreground service stays up until the Call Report V2 records
/// of the ended call are flushed (t057): on Android 15+ a background app loses
/// network ~5 s after leaving the foreground, so stopping the service right
/// after a background hang-up would keep the final records (`call_ended`,
/// last metrics, summary) queued until the next push or foreground event.
///
/// The hang-up itself is never delayed: the SDK call, audio routing and UI
/// teardown run immediately; only the plugin end is deferred. The wait is
/// bounded by [cap] in total: [settle] lets the terminal records enqueue (the
/// peer's final stats capture runs within ~250 ms of the hang-up), then the
/// flush (whose drain and linger match the native SDK's contract) is awaited
/// at most for the rest of the window, then the CallKit calls are ended —
/// even if the flush never completes. When V2 reporting is disabled the flush
/// returns promptly and the teardown runs right after [settle].
///
/// Guards, mirroring the native design:
/// - repeated schedules coalesce into one wait and at most one teardown;
/// - a call that becomes active again before the teardown runs keeps the
///   service (the pending teardown is dropped; the next end cleans up the
///   stale CallKit entries, as it does today).
final class AndroidCallkitFlushStop {
  AndroidCallkitFlushStop({
    required Future<bool> Function() flush,
    required Future<void> Function(Set<String> ids, {required bool clearAll})
    endCallkit,
    required bool Function() callkitLive,
    required bool Function() callActive,
    Future<void> Function(Duration duration)? sleep,
    this.settle = defaultSettle,
    this.cap = TelnyxClient.callReportV2FlushTimeout,
  }) : flush = flush,
       endCallkit = endCallkit,
       callkitLive = callkitLive,
       callActive = callActive,
       sleep = sleep ?? Future<void>.delayed;

  /// Lets the terminal records enqueue before the flush: the peer's final
  /// stats capture runs within ~250 ms of the hang-up.
  static const Duration defaultSettle = Duration(milliseconds: 500);

  /// Hard cap for the deferred teardown: settle + flush.
  final Duration cap;

  final Duration settle;

  /// Waits for the Call Report V2 flush (usually
  /// `TelnyxClient.awaitCallReportV2Flush`). Best effort: a returned true is
  /// never a server acknowledgement.
  final Future<bool> Function() flush;

  /// Ends the CallKit call(s), which stops the plugin's call foreground
  /// service. Errors must be handled by the callback; the teardown never
  /// throws.
  final Future<void> Function(Set<String> ids, {required bool clearAll})
  endCallkit;

  /// Whether there is a CallKit call to end at all.
  final bool Function() callkitLive;

  /// Whether a call is live at teardown time; a new call during the wait
  /// keeps the service.
  final bool Function() callActive;

  /// Wait seam: production awaits a real timer; tests drive a fake clock.
  final Future<void> Function(Duration duration) sleep;

  Future<void>? _pendingRun;
  final Set<String> _ids = {};
  bool _clearAll = false;

  /// Whether a deferred teardown is pending (waiting for the flush, then
  /// ending the CallKit calls).
  bool get pending => _pendingRun != null;

  /// Completes once the pending teardown finished (ended, skipped, or absent).
  Future<void> get done => _pendingRun ?? Future<void>.value();

  /// Schedules the teardown for [callId]; [clearAll] additionally ends every
  /// CallKit entry once no call is live.
  void schedule({String? callId, bool clearAll = false}) {
    if (!callkitLive()) return;
    if (clearAll) _clearAll = true;
    if (callId != null) _ids.add(callId);
    if (_pendingRun != null) return;
    final run = _run();
    _pendingRun = run;
    unawaited(run.whenComplete(() => _pendingRun = null));
  }

  Future<void> _run() async {
    await sleep(settle);
    try {
      await _boundedFlush();
    } catch (_) {
      // A stuck flush must still end the call service at the cap.
    }
    final ids = Set<String>.of(_ids);
    final clearAll = _clearAll;
    _ids.clear();
    _clearAll = false;
    if (callActive()) return;
    try {
      await endCallkit(ids, clearAll: clearAll);
    } catch (_) {
      // The teardown is best effort; the callback owns its own reporting.
    }
  }

  /// Awaits [flush] at most for the window between the settle and the cap:
  /// when the flush never completes the watchdog ends the wait anyway, so the
  /// teardown always stops even on timeout.
  Future<bool> _boundedFlush() {
    final result = Completer<bool>();
    var settled = false;
    void completeOnce(bool value) {
      if (!settled) {
        settled = true;
        result.complete(value);
      }
    }

    var window = cap - settle;
    if (window < Duration.zero) {
      window = Duration.zero;
    }
    unawaited(
      flush().then(completeOnce, onError: (Object _) => completeOnce(false)),
    );
    unawaited(sleep(window).then((_) => completeOnce(false)));
    return result.future;
  }
}
