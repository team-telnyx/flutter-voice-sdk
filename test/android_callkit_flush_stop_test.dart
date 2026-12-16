import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:telnyx_flutter_webrtc/utils/android_callkit_flush_stop.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';

/// t057: the flutter_callkit_incoming teardown that stops its call foreground
/// service must wait for the Call Report V2 flush (drain + linger) of the
/// ended call, with a hard cap, because a background app's network is blocked
/// ~5 s after it leaves the foreground. Hang-up is never delayed; only the
/// plugin teardown is.
void main() {
  group('AndroidCallkitFlushStop', () {
    test('waits for the flush before ending the call service', () async {
      final h = _Harness();
      h.stop.schedule(callId: 'call-1');
      await pump();
      expect(h.stop.pending, isTrue);
      expect(h.flushCalls, isEmpty, reason: 'the settle window comes first');
      expect(h.ends, isEmpty, reason: 'the service must stay up');

      h.advance(AndroidCallkitFlushStop.defaultSettle);
      await pump();
      expect(h.flushCalls, hasLength(1), reason: 'the flush is awaited');
      expect(h.ends, isEmpty, reason: 'still no stop while the flush runs');

      h.flushCalls.single.complete(true);
      await h.stop.done;
      await pump();
      expect(h.ends, hasLength(1), reason: 'the teardown runs after the flush');
      expect(h.ends.single.ids, ['call-1']);
      expect(h.ends.single.clearAll, isFalse);
      expect(h.stop.pending, isFalse);
    });

    test(
      'ends the call service at the cap when the flush never completes',
      () async {
        final h = _Harness();
        h.stop.schedule(callId: 'call-1');
        await pump();
        h.advance(AndroidCallkitFlushStop.defaultSettle);
        await pump();
        expect(h.flushCalls, hasLength(1));
        expect(h.ends, isEmpty);

        h.advance(
          TelnyxClient.callReportV2FlushTimeout -
              AndroidCallkitFlushStop.defaultSettle,
        );
        await h.stop.done;
        await pump();

        expect(
          h.sleepRequests,
          [
            AndroidCallkitFlushStop.defaultSettle,
            TelnyxClient.callReportV2FlushTimeout -
                AndroidCallkitFlushStop.defaultSettle,
          ],
          reason: 'settle (500 ms) plus the flush window (3.5 s) = the 4 s cap',
        );
        expect(
          h.ends,
          hasLength(1),
          reason: 'a stuck flush must not keep the service up past the cap',
        );
        expect(
          h.flushCalls,
          hasLength(1),
          reason: 'the flush was awaited once',
        );
      },
    );

    test('a new call during the wait keeps the call service', () async {
      final h = _Harness();
      h.stop.schedule(callId: 'call-1');
      await pump();
      h.advance(AndroidCallkitFlushStop.defaultSettle);
      await pump();
      expect(h.flushCalls, hasLength(1));

      // A new call became current while the flush was running.
      h.callActive = true;
      h.flushCalls.single.complete(true);
      await h.stop.done;
      await pump();

      expect(
        h.ends,
        isEmpty,
        reason: 'a live call at teardown time keeps the service',
      );
      expect(h.stop.pending, isFalse);
    });

    test('repeated schedules are coalesced into one stop', () async {
      final h = _Harness();
      h.stop.schedule(callId: 'call-1');
      h.stop.schedule(callId: 'call-2');
      h.stop.schedule(clearAll: true);
      await pump();
      expect(h.stop.pending, isTrue);

      h.advance(AndroidCallkitFlushStop.defaultSettle);
      await pump();
      expect(
        h.flushCalls,
        hasLength(1),
        reason: 'all schedules share one settle + flush wait',
      );

      h.flushCalls.single.complete(true);
      await h.stop.done;
      await pump();

      expect(h.ends, hasLength(1), reason: 'one teardown covers all schedules');
      expect(h.ends.single.clearAll, isTrue);
      expect(h.ends.single.ids, containsAll(['call-1', 'call-2']));
      expect(h.stop.pending, isFalse);
    });

    test('ends promptly after the settle when reporting is disabled', () async {
      final h = _Harness(promptFlush: true);
      h.stop.schedule();
      await pump();
      h.advance(AndroidCallkitFlushStop.defaultSettle);
      await pump();

      expect(
        h.ends,
        hasLength(1),
        reason: 'a prompt flush does not extend the teardown window',
      );
    });

    test('does not schedule when the call service is not live', () async {
      final h = _Harness(callkitLive: false);
      h.stop.schedule(callId: 'call-1');
      await pump();

      expect(h.stop.pending, isFalse);
      expect(h.sleepRequests, isEmpty);
      expect(h.flushCalls, isEmpty);
      expect(h.ends, isEmpty);
    });
  });
}

/// Lets every scheduled microtask run.
Future<void> pump() async {
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

final class _Harness {
  _Harness({bool callkitLive = true, bool promptFlush = false}) {
    callActive = false;
    stop = AndroidCallkitFlushStop(
      flush: promptFlush ? _promptFlush : _flush,
      endCallkit: (ids, {required clearAll}) async {
        ends.add((ids: ids, clearAll: clearAll));
      },
      callkitLive: () => callkitLive,
      callActive: () => callActive,
      sleep: _sleep,
    );
  }

  late final AndroidCallkitFlushStop stop;
  bool callActive = false;
  final flushCalls = <Completer<bool>>[];
  final ends = <({Set<String> ids, bool clearAll})>[];
  final sleepRequests = <Duration>[];
  final _pendingSleeps = <_PendingSleep>[];

  Future<bool> _flush() {
    final completer = Completer<bool>();
    flushCalls.add(completer);
    return completer.future;
  }

  Future<bool> _promptFlush() {
    return Future<bool>.value(true);
  }

  Future<void> _sleep(Duration duration) {
    final pending = _PendingSleep(duration);
    sleepRequests.add(duration);
    _pendingSleeps.add(pending);
    return pending.completer.future;
  }

  /// Grants [duration] of fake time: every scheduled wait that fits completes.
  void advance(Duration duration) {
    var remaining = duration;
    for (final pending in List<_PendingSleep>.of(_pendingSleeps)) {
      if (pending.duration > remaining) {
        break;
      }
      remaining -= pending.duration;
      _pendingSleeps.remove(pending);
      pending.completer.complete();
    }
  }
}

final class _PendingSleep {
  _PendingSleep(this.duration);
  final Duration duration;
  final Completer<void> completer = Completer<void>();
}
