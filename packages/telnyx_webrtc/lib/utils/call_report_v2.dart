import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:telnyx_kmp/telnyx_kmp.dart';
import 'package:telnyx_webrtc/config.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/model/call_termination_reason.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error.dart';
import 'package:telnyx_webrtc/model/telnyx_warning.dart';
import 'package:telnyx_webrtc/model/tx_ice_server.dart';
import 'package:telnyx_webrtc/utils/v2_session_timeline.dart';
import 'package:uuid/uuid.dart';
export 'package:telnyx_kmp/telnyx_kmp.dart'
    show
        V2LoginType,
        TelnyxV2Fact,
        TelnyxV2PushContext,
        TelnyxV2PushVocabulary,
        TelnyxV2NotificationInstrumentation;

/// Adoption requires the complete immutable native configuration, including the explicit SDK ID.
final class CallReportV2Options {
  static const String defaultEnvironment = 'production';
  const CallReportV2Options({
    this.enabled = true,
    this.captureOnly = false,
    this.consoleMirroring = true,
    this.environment = defaultEnvironment,
    this.nativeClientKey,
    this.sdkInstanceId,
    this.osVersion = '',
    this.initialLoginType = V2LoginType.sipCredentials,
  });
  final V2LoginType initialLoginType;
  final bool enabled, captureOnly, consoleMirroring;
  final String environment, osVersion;
  final String? nativeClientKey, sdkInstanceId;

  /// Signaling host the reporting environment is derived from while
  /// [environment] keeps its default: a DEV signaling host reports
  /// `development`, everything else `production`.
  String resolvedEnvironment(String? signalingHost) {
    if (environment != defaultEnvironment) return environment;
    return CallReportV2Owner.environmentForSignalingHost(signalingHost);
  }
}

/// How often a failed (non-critical) reporting operation is retried before it
/// is given up, and how long the drain waits between attempts.
const int _operationRetryLimit = 8;
const Duration _operationRetryDelay = Duration(seconds: 2);

/// Cadence for bounded waits on the pending reporting queue.
const Duration _flushPollInterval = Duration(milliseconds: 25);

final class _Operation {
  _Operation(this.run, this.rejected, this.critical,
      {this.fact, this.expendable = false});
  final Future<void> Function(TelnyxV2Client) run;
  final void Function()? rejected;
  final bool critical;

  /// The single fact this operation submits, when it is a plain submit:
  /// consecutive plain submits leave in one bridge batch.
  final TelnyxV2Fact? fact;

  /// A forwarded log line: under ingress pressure it yields its queue slot
  /// to a structured fact (signaling frame, state, stats).
  final bool expendable;
  int attempts = 0;
}

/// Most facts one queue drain step hands the bridge in one `submit` batch
/// (the bridge accepts up to 100).
const int _submitBatchLimit = 50;

/// Immutable per-Call bridge lease. This only rejects stale host callbacks; KMP owns reporting state.
final class CallReportV2Call {
  CallReportV2Call._(
    this.owner,
    this.callId,
    this.outbound, {
    this.recoveredLeg = false,
  });
  final CallReportV2Owner owner;
  final String callId;

  /// Whether this lease replaced a live one for the same call (a recovery
  /// reattach): like the JS recovered call, its setup reports `recovering`.
  final bool recoveredLeg;

  /// Gap #3: JS keeps an established call `active` while offline. A drop
  /// (DROPPED/RECONNECTING) is held here and reported as `recovering` only
  /// when recovery resolves: the reattach replaces the lease, or the call
  /// ends while still recovering. A recovery in place reports nothing.
  bool _recoveryPending = false;

  /// Direction recorded when the native call lease was opened; `call_ended`
  /// classification for unanswered endpoints (rejected/cancelled) depends on it.
  final bool outbound;
  bool _answered = false;
  V2CallState _lastNonTerminalWireState = V2CallState.newCall;
  final Completer<String?> _handle = Completer<String?>();
  bool _valid = true, _ending = false, _ended = false;
  int _peer = 0;

  /// Canonical timing fields that travel under `extra` in `call_timings`
  /// (the JS telemetry's own marks), never as schema fields.
  static const Set<String> _timingExtraFields = {
    'ice_checking_ms',
    'peer_connecting_ms',
    'first_packet_sent_ms',
  };

  /// Timing marks accumulated for this call, keyed by the canonical field
  /// names; [LatencyTracker] milestones are the source for the schema fields,
  /// the peer/stats observations add the rest. Elapsed values stay relative
  /// to the LatencyTracker call start; only the first mark per field is kept.
  final Map<String, double> _timings = {};

  /// Telemetry's own marks (JS `extra`).
  final Map<String, double> _timingsExtra = {};

  bool _timingsSent = false;
  bool _iceConnectedSeen = false;
  bool _statsSampleAfterIceConnected = false;
  Timer? _timingsFallbackTimer;
  bool get valid => _valid && !_ended && owner.enabled;
  bool get acceptingState => valid && !_ending;

  /// The last non-terminal wire state this lease reported — the value frozen
  /// into `call_ended.last_state` like the JS SDK freezes its last state.
  V2CallState get lastNonTerminalWireState => _lastNonTerminalWireState;

  /// Wire name of [lastNonTerminalWireState], resolved here so hosts keep
  /// working with their own state enums.
  String get lastNonTerminalWireStateName => _lastNonTerminalWireState.wireName;
  void _reject() {
    _valid = false;
    _timingsFallbackTimer?.cancel();
    _timingsFallbackTimer = null;
    if (!_handle.isCompleted) _handle.complete(null);
  }

  int peerCreated() {
    final epoch = ++_peer;
    _peerStates.clear();
    if (valid && !_ending)
      _fact((handle) => TelnyxV2Fact.peerCreated(handle), critical: true);
    return epoch;
  }

  /// The peer connection's last observed states, keyed by the JS state kind;
  /// each `peer_states` observation carries every state observed so far for
  /// this peer epoch, so the shared bridge always sees the current tuple.
  final Map<String, String> _peerStates = {};

  /// One peer state observation (JS `_peerArea` vocabulary): only the values
  /// the peer connection really reported travel; each observation carries the
  /// full current tuple of the states seen so far on this peer epoch.
  void peerStates(
    int peer, {
    String? signalingState,
    String? iceConnectionState,
    String? iceGatheringState,
    String? connectionState,
  }) {
    if (!acceptingState || peer != _peer) return;
    var changed = false;
    void observe(String? value, String kind) {
      if (value == null || value.isEmpty || _peerStates[kind] == value) return;
      _peerStates[kind] = value;
      changed = true;
    }

    observe(signalingState, 'signaling_state');
    observe(iceConnectionState, 'ice_connection_state');
    observe(iceGatheringState, 'ice_gathering_state');
    observe(connectionState, 'connection_state');
    if (!changed) return;
    // Snapshot at observation time: the fact is built after the native round
    // trip, so a later observation must not leak into this one.
    final snapshot = Map<String, String>.of(_peerStates);
    _fact(
      (handle) => TelnyxV2Fact.peerStates(
        handle,
        signalingState: snapshot['signaling_state'],
        iceConnectionState: snapshot['ice_connection_state'],
        iceGatheringState: snapshot['ice_gathering_state'],
        connectionState: snapshot['connection_state'],
      ),
    );
  }

  /// The Telnyx signaling identifiers observed for this call, reported each
  /// time one becomes known (never invented; absent stays absent).
  final Map<String, String> _identifiers = {};

  void callIdentifiers({
    String? telnyxLegId,
    String? telnyxSessionId,
    String? sipCallId,
  }) {
    if (!acceptingState) return;
    var changed = false;
    void consider(String? value, String key) {
      if (value == null || value.isEmpty) return;
      if (_identifiers[key] == value) return;
      _identifiers[key] = value;
      changed = true;
    }

    consider(telnyxLegId, 'telnyx_leg_id');
    consider(telnyxSessionId, 'telnyx_session_id');
    consider(sipCallId, 'sip_call_id');
    if (!changed) return;
    // Snapshot at observation time: the fact is built after the native round
    // trip, so a later identifier must not leak into this one.
    final snapshot = Map<String, String>.of(_identifiers);
    _fact(
      (handle) => TelnyxV2Fact.callIdentifiers(
        handle,
        telnyxLegId: snapshot['telnyx_leg_id'],
        telnyxSessionId: snapshot['telnyx_session_id'],
        sipCallId: snapshot['sip_call_id'],
      ),
    );
  }

  /// JS call_state `answering`: the inbound call's accept began. Reported
  /// only while the call rings (never for outbound calls, recovering legs or
  /// calls already past ringing).
  void answering() {
    if (!acceptingState || outbound) return;
    if (_lastNonTerminalWireState != V2CallState.ringing) return;
    wireState(V2CallState.answering);
  }

  /// JS call_state `new`: the call lease exists and nothing else was observed
  /// yet (the first state of every non-recovered call). Never reported for a
  /// recovered leg.
  void created() {
    if (!acceptingState || recoveredLeg) return;
    wireState(V2CallState.newCall);
  }

  void iceConnectionState(int peer, String state) {
    if (acceptingState && peer == _peer)
      _fact((handle) => TelnyxV2Fact.iceConnectionState(handle, state));
  }

  /// One gathered (local) or received (remote) ICE candidate. The SDP line is
  /// parsed by the shared bridge; local-only `signaled`, `url` and
  /// `ice_gathering_state` are reported.
  void iceCandidate(
    int peer, {
    required String candidateLine,
    required String side,
    String? url,
    String? relayProtocol,
    bool? signaled,
    double? sinceGatheringStartedMs,
    String? sdpMid,
    int? sdpMLineIndex,
    String? iceGatheringState,
  }) {
    if (!valid || peer != _peer) return;
    _fact(
      (handle) => TelnyxV2Fact.iceCandidate(
        handle,
        candidateLine: candidateLine,
        side: side,
        url: url,
        relayProtocol: relayProtocol,
        signaled: signaled,
        sinceGatheringStartedMs: sinceGatheringStartedMs,
        sdpMid: sdpMid,
        sdpMLineIndex: sdpMLineIndex,
        iceGatheringState: iceGatheringState,
      ),
    );
  }

  /// One media snapshot for the call. Obeying the protobuf rule 2, the first
  /// snapshot must include `sending` and later snapshots carry only the
  /// groups that changed, never an empty `changed` list.
  void mediaSnapshot(int peer, Map<String, Object?> payload) {
    if (!valid || peer != _peer) return;
    _fact((handle) => TelnyxV2Fact.mediaSnapshot(handle, payload));
  }

  /// Records one call timing mark, elapsed milliseconds since the
  /// LatencyTracker call start. With the strict host-event bridge the marks
  /// accumulate on this lease and the report sends exactly one
  /// `call_timings` host event per call, once the call is active with DTLS
  /// connected and ICE connected plus a post-ICE stats sample ran (or the
  /// fallback fired); only the first mark per field is kept. Bridges without
  /// host events keep the legacy per-milestone `callTiming` fact (the shared
  /// bridge accumulates and re-emits the whole map per mark); the telemetry's
  /// own marks (extras) have no such field there.
  void timing(String field, int elapsedMs) {
    if (!acceptingState || elapsedMs < 0) return;
    if (!owner.hostEventFacts) {
      if (!_timingExtraFields.contains(field)) {
        _fact((handle) => TelnyxV2Fact.callTiming(
              handle,
              field,
              elapsedMs.toDouble(),
              complete: field == 'call_active_ms',
            ));
      }
      return;
    }
    _recordTiming(field, elapsedMs.toDouble());
  }

  /// Ends the call_timings accumulation for a terminating or replaced
  /// segment, returning the `complete=false` payload when the call never
  /// reached the emission conditions (JS sends its marks once, with
  /// `complete` false when the call ends early).
  Map<String, Object?>? takeTimingsForEnd() {
    _timingsFallbackTimer?.cancel();
    _timingsFallbackTimer = null;
    if (_timingsSent || !owner.hostEventFacts) return null;
    _timingsSent = true;
    return timingsPayload(complete: false);
  }

  Map<String, Object?> timingsPayload({required bool complete}) => {
        'complete': complete,
        ..._timings,
        if (_timingsExtra.isNotEmpty) 'extra': Map.of(_timingsExtra),
      };

  void _recordTiming(String field, double elapsedMs) {
    if (_timingsSent) return;
    final isExtra = _timingExtraFields.contains(field);
    final target = isExtra ? _timingsExtra : _timings;
    if (target.containsKey(field)) return;
    target[field] = elapsedMs;
    if (!isExtra && field == 'ice_connected_ms') {
      _iceConnectedSeen = true;
    }
    _maybeEmitTimings();
  }

  /// Notes one V2 stats sample collected for this call (see
  /// `_collectV2Stats`), so post-ICE packet evidence can complete the
  /// call_timings emission conditions.
  void statsSampleObserved() {
    if (_iceConnectedSeen) _statsSampleAfterIceConnected = true;
    _maybeEmitTimings();
  }

  bool _callTimingsReady() =>
      (_answered || _timings.containsKey('call_active_ms')) &&
      _timings.containsKey('dtls_connected_ms');

  void _maybeEmitTimings() {
    if (_timingsSent || !valid || !_callTimingsReady()) return;
    if (_iceConnectedSeen && _statsSampleAfterIceConnected) {
      _submitTimings(complete: true);
      return;
    }
    _timingsFallbackTimer ??= Timer(owner.callTimingsFallbackDelay, () {
      _timingsFallbackTimer = null;
      if (_timingsSent || !valid || !_callTimingsReady()) return;
      _submitTimings(complete: true);
    });
  }

  void _submitTimings({required bool complete}) {
    if (_timingsSent) return;
    _timingsSent = true;
    _timingsFallbackTimer?.cancel();
    _timingsFallbackTimer = null;
    _fact((handle) => TelnyxV2Fact.hostEvent(
        'call_timings', timingsPayload(complete: complete),
        callHandle: handle));
  }

  void state(CallState state) {
    if (state == CallState.active) {
      _answered = true;
      _maybeEmitTimings();
    }
    var wireState = CallReportV2Owner.mapState(state);
    if (state == CallState.dropped || state == CallState.reconnecting) {
      if (_recoveryPending ||
          _lastNonTerminalWireState == V2CallState.active ||
          _lastNonTerminalWireState == V2CallState.held) {
        _recoveryPending = true;
        return;
      }
    } else if (_recoveryPending) {
      // Recovered in place: the reported state never left it.
      if (wireState == _lastNonTerminalWireState) {
        _recoveryPending = false;
        return;
      }
      _reportPendingRecovery();
    } else if (recoveredLeg && !_answered && state == CallState.connecting) {
      // JS recovered call: `new -> recovering -> active`.
      wireState = V2CallState.recovering;
    }
    // `call_ended` freezes the last non-terminal state like JS; the terminal
    // state facts (hangup) do not move it.
    if (wireState != V2CallState.hangup) _lastNonTerminalWireState = wireState;
    if (valid && !_ending)
      _fact(
        (handle) => TelnyxV2Fact.callState(handle, wireState),
      );
  }

  /// One JS-vocabulary call_state fact for states the SDK's own
  /// [CallState] enum does not model (`requesting` when the invite is sent,
  /// `trying` when the gateway answers the invite) or that are emitted after
  /// the host state already moved on (`destroy`, part of the JS call_state
  /// sequence before `call_ended`).
  void wireState(V2CallState state) {
    if (state != V2CallState.destroy) _lastNonTerminalWireState = state;
    if (!valid || _ending) return;
    _fact((handle) => TelnyxV2Fact.callState(handle, state));
  }

  /// Marks the report's call_state sequence finished with the JS `destroy`
  /// state, emitted just before the terminal `call_ended` fact. Returns false
  /// when the lease is no longer accepting facts.
  bool destroy() {
    if (!valid || _ending) return false;
    _reportPendingRecovery();
    _fact((handle) => TelnyxV2Fact.callState(handle, V2CallState.destroy));
    return true;
  }

  /// Reports the held drop as `recovering` now that recovery resolved.
  void _reportPendingRecovery() {
    if (!_recoveryPending) return;
    _recoveryPending = false;
    _lastNonTerminalWireState = V2CallState.recovering;
    if (valid && !_ending) {
      _fact((handle) => TelnyxV2Fact.callState(handle, V2CallState.recovering));
    }
  }

  bool beginEnd() {
    if (!valid || _ending) return false;
    _ending = true;
    return true;
  }

  void stats(
    int peer,
    Map<String, double> numbers,
    double intervalMs,
    String? candidatePairId,
  ) {
    if (!valid || peer != _peer) return;
    _fact(
      (handle) => TelnyxV2Fact.stats(
        handle,
        numbers,
        intervalMs,
        candidatePairId: candidatePairId,
      ),
    );
  }

  void ended({
    required String reason,
    required CallState lastState,
    required bool answered,
    required double durationMs,
    CallTerminationReason? termination,
    String? initiator,
    String? timestamp,
    String? lastStateWire,
    Map<String, Object?>? extra,
  }) {
    if (!valid) return;
    final eventTimestamp =
        timestamp ?? DateTime.now().toUtc().toIso8601String();
    // The single call_timings fact leaves before the terminal one, with
    // complete=false when the emission conditions never held (JS
    // _sendTimings(false) on end).
    final pendingTimings = takeTimingsForEnd();
    owner._enqueue((client) async {
      final handle = await _handle.future;
      if (!_valid || handle == null) return;
      // Marked ended when the terminal fact is actually handed over, so
      // observations enqueued before the end (e.g. a coded media error) still
      // reach the report while the native lease is live.
      _ended = true;
      await client.submit([
        if (pendingTimings != null)
          TelnyxV2Fact.hostEvent('call_timings', pendingTimings,
                  callHandle: handle)
              .at(eventTimestamp),
        TelnyxV2Fact.callEndedWithCause(
          handle,
          reason: CallReportV2Owner.classifyEndReason(
            reason: reason,
            termination: termination,
            answered: answered,
            outbound: outbound,
          ).wireName,
          lastState:
              lastStateWire ?? CallReportV2Owner.mapState(lastState).wireName,
          answered: answered,
          durationMs: durationMs,
          cause: termination?.cause,
          causeCode: termination?.causeCode,
          sipCode: termination?.sipCode,
          sipReason: termination?.sipReason,
          initiator: initiator,
          timestamp: eventTimestamp,
        ).withPayload(extra: extra),
      ]);
      if (identical(owner._calls[callId], this)) owner._calls.remove(callId);
    }, critical: true);
  }

  void _fact(TelnyxV2Fact Function(String) make, {bool critical = false}) {
    // Construct timestamp at the original host callback, not after the queued native round trip.
    final timestamp = DateTime.now().toUtc().toIso8601String();
    owner._enqueue((client) async {
      final handle = await _handle.future;
      if (!_valid || handle == null) return;
      await client.submit([make(handle).at(timestamp)]);
    }, critical: critical);
  }
}

/// Token-bucket rate cap for forwarded log lines: 50 lines/s refill with a
/// burst of 100. [admit] returns the number of dropped lines to summarize
/// (negative when the line itself is dropped); the summary is emitted when
/// the bucket refills, right before the line that consumed it.
final class V2LogRateCap {
  V2LogRateCap({this.capacity = 100, this.perSecond = 50}) : tokens = capacity;

  final int capacity;
  final int perSecond;

  int tokens;
  int _dropped = 0;
  final Stopwatch _sinceRefill = Stopwatch();

  /// Consumes one token. Returns -1 when the line is dropped, 0 when it is
  /// admitted, or the count of lines dropped since the last summary when the
  /// consuming token came from a refill.
  int admit() {
    _refill();
    if (tokens <= 0) {
      _dropped++;
      return -1;
    }
    tokens--;
    final dropped = _dropped;
    _dropped = 0;
    return dropped;
  }

  void _refill() {
    if (tokens >= capacity) {
      // A full bucket has nothing to refill; the clock restarts on the next
      // consumption so stale elapsed time cannot overfill it.
      _sinceRefill
        ..stop()
        ..reset();
      return;
    }
    _sinceRefill.start();
    final gained = _sinceRefill.elapsedMilliseconds * perSecond ~/ 1000;
    if (gained <= 0) return;
    tokens = math.min(capacity, tokens + gained);
    _sinceRefill
      ..reset()
      ..start();
  }
}

/// Builds the per-group media snapshot payloads per the protobuf rule 2: the
/// first snapshot carries `sending` (the audio area) and later snapshots each
/// carry one changed group, never an empty `changed` list without data. The
/// caller gathers the observed values (absent in stays absent); this is a pure
/// state machine so the change detection stays testable.
/// Structural equality for snapshot values: the observed maps and lists are
/// rebuilt on every stats sample, so identity would report a change each tick.
bool _v2SameValue(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!b.containsKey(entry.key)) return false;
      if (!_v2SameValue(entry.value, b[entry.key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_v2SameValue(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

final class CallReportV2MediaTracker {
  bool _sent = false;
  final Map<String, Object?> _previous = {};
  int _pairChanges = 0;

  /// Records the selected pair identity so the pair-change count is real.
  Object? _pairId;

  /// Snapshots for the changed groups; empty when nothing changed.
  List<Map<String, Object?>> next(Map<String, Object?> state) {
    if (!_sent) {
      final sending = state['sending'];
      if (sending is! bool) return const [];
      _sent = true;
      // Only the audio area rides `initial`; the other groups observed in
      // the same sample are reported as their own first observations (like
      // native), so they must not be absorbed as already reported.
      _previous.clear();
      for (final key in [..._audioKeys, ..._audioExtraKeys]) {
        if (state.containsKey(key)) _previous[key] = state[key];
      }
      final record = <String, Object?>{
        'changed': <String>['initial'],
        'sending': sending,
      };
      for (final key in const ['direction', 'input_settings']) {
        final value = state[key];
        if (value != null) record[key] = value;
      }
      for (final key in const [
        'input_ready_state',
        'requested_direction',
        'remote_track',
      ]) {
        final value = state[key];
        if (value != null) {
          (record.putIfAbsent('extra', () => <String, Object?>{}) as Map)[key] =
              value;
        }
      }
      return [record, ..._groupRecords(state, audio: false)];
    }
    return _groupRecords(state, audio: true);
  }

  List<Map<String, Object?>> _groupRecords(
    Map<String, Object?> state, {
    required bool audio,
  }) {
    _trackPair(state);
    final records = <Map<String, Object?>>[];
    final audioRecord = audio ? _audio(state) : null;
    if (audioRecord != null) records.add(audioRecord);
    final codec = _codec(state);
    if (codec != null) records.add(codec);
    final pair = _pair(state);
    if (pair != null) records.add(pair);
    final peerRecords = _peerState(state);
    if (peerRecords.isNotEmpty) records.addAll(peerRecords);
    _previous
      ..clear()
      ..addAll(state);
    return records;
  }

  void _trackPair(Map<String, Object?> state) {
    final pairId = state['pair_id'];
    if (pairId == null || _pairId == pairId) return;
    _pairChanges++;
    _pairId = pairId;
  }

  /// One changed key in this observation reopens the group.
  bool _changed(Map<String, Object?> state, Iterable<String> keys) {
    for (final key in keys) {
      final value = state[key];
      if (value == null) continue;
      if (!_v2SameValue(_previous[key], value)) return true;
    }
    return false;
  }

  static const List<String> _audioKeys = [
    'sending',
    'direction',
    'input_settings'
  ];
  static const List<String> _audioExtraKeys = [
    'input_ready_state',
    'requested_direction',
    'remote_track',
  ];
  static const List<String> _codecKeys = [
    'codec_in',
    'codec_out',
    'target_bitrate_bps',
  ];
  static const List<String> _codecExtraKeys = [
    'mid',
    'ssrc_in',
    'ssrc_out',
    'send_parameters',
    'receive_parameters',
  ];
  static const List<String> _pairKeys = [
    'local_candidate',
    'remote_candidate',
    'pair_state',
    'pair_nominated',
  ];
  static const List<String> _peerExtraKeys = [
    'dtls_cipher',
    'dtls_role',
    'ice_role',
    'ice_gathering_state',
    'signaling_state',
    'local_certificate_algorithm',
    'remote_certificate_algorithm',
    'peer_configuration',
  ];

  Map<String, Object?>? _audio(Map<String, Object?> state) {
    final audioChanged = _changed(state, _audioKeys);
    final extraChanged = _changed(state, _audioExtraKeys);
    if (!audioChanged && !extraChanged) return null;
    final record = <String, Object?>{
      'changed': <String>['sending'],
    };
    for (final key in _audioKeys) {
      final value = state[key];
      if (value == null) continue;
      record[key] = value;
    }
    for (final key in _audioExtraKeys) {
      final value = state[key];
      if (value == null) continue;
      (record.putIfAbsent('extra', () => <String, Object?>{}) as Map)[key] =
          value;
    }
    return record;
  }

  Map<String, Object?>? _codec(Map<String, Object?> state) {
    final codecChanged = _changed(state, _codecKeys);
    final parametersChanged = _changed(state, _codecExtraKeys);
    if (!codecChanged && !parametersChanged) return null;
    final record = <String, Object?>{
      'changed': <String>['codec'],
    };
    for (final key in _codecKeys) {
      final value = state[key];
      if (value == null) continue;
      record[key] = value;
    }
    for (final key in _codecExtraKeys) {
      final value = state[key];
      if (value == null) continue;
      (record.putIfAbsent('extra', () => <String, Object?>{}) as Map)[key] =
          value;
    }
    return record;
  }

  Map<String, Object?>? _pair(Map<String, Object?> state) {
    // The pair area carries data only when both sides decode, like the JS
    // `_pairArea`.
    if (state['local_candidate'] == null || state['remote_candidate'] == null) {
      return null;
    }
    // Like native, a record follows a pair MOVE only: pair_state/nominated
    // ride along (the selected pair's state flips between `succeeded` and
    // `in-progress` on consent checks and is no change of its own).
    if (!_changed(state, const ['local_candidate', 'remote_candidate'])) {
      return null;
    }
    final record = <String, Object?>{
      'changed': <String>['candidate_pair'],
    };
    for (final key in _pairKeys) {
      final value = state[key];
      if (value == null) continue;
      if (key == 'local_candidate' &&
          _previous.containsKey('local_candidate')) {
        final previous = _previous['local_candidate'];
        if (!_v2SameValue(previous, value)) {
          record['previous_local_candidate'] = previous;
        }
      }
      if (key == 'remote_candidate' &&
          _previous.containsKey('remote_candidate')) {
        final previous = _previous['remote_candidate'];
        if (!_v2SameValue(previous, value)) {
          record['previous_remote_candidate'] = previous;
        }
      }
      if (key == 'pair_state' || key == 'pair_nominated') {
        (record.putIfAbsent('extra', () => <String, Object?>{}) as Map)[key] =
            value;
        continue;
      }
      record[key] = value;
    }
    record['pair_changes'] = _pairChanges.toDouble();
    return record;
  }

  /// The peer-state area: one record per typed change; a peer-connection-state
  /// change is its own record with an empty `changed` list, like the native
  /// bridge. The other observed facts ride the emitted records.
  List<Map<String, Object?>> _peerState(Map<String, Object?> state) {
    final extra = <String, Object?>{};
    for (final key in _peerExtraKeys) {
      final value = state[key];
      if (value == null) continue;
      extra[key] = value;
    }
    final changedKinds = [
      for (final key in const ['ice_state', 'dtls_state'])
        if (_changed(state, [key])) key,
    ];
    final peerConnectionChanged = _changed(state, ['peer_connection_state']);
    final hasData = changedKinds.isNotEmpty || peerConnectionChanged;
    if (!hasData) return const [];
    String? previousOf(String key) => state[key] != null &&
            _previous.containsKey(key) &&
            _previous[key] != state[key]
        ? _previous[key] as String?
        : null;
    Map<String, Object?> recordOf(List<String> kinds) {
      final record = <String, Object?>{'changed': kinds};
      for (final key in kinds) {
        final value = state[key];
        if (value != null) record[key] = value;
        final previous = previousOf(key);
        if (previous != null) record['previous_$key'] = previous;
      }
      final srtp = state['srtp_cipher'];
      if (srtp != null) record['srtp_cipher'] = srtp;
      final version = state['dtls_version'];
      if (version != null) record['dtls_version'] = version;
      if (extra.isNotEmpty) record['extra'] = Map.of(extra);
      return record;
    }

    if (changedKinds.isNotEmpty) {
      final record = recordOf(changedKinds);
      if (peerConnectionChanged) {
        // The peer connection state change rides the same record.
        final value = state['peer_connection_state'];
        if (value != null) {
          record['peer_connection_state'] = value;
          final previous = previousOf('peer_connection_state');
          if (previous != null)
            record['previous_peer_connection_state'] = previous;
        }
      }
      return [record];
    }
    // Only the peer connection state changed: the native bridge emits it as a
    // typed record with an empty `changed` list.
    final value = state['peer_connection_state'];
    if (value == null) return const [];
    final record = <String, Object?>{
      'changed': <String>[],
      'peer_connection_state': value,
    };
    final previous = previousOf('peer_connection_state');
    if (previous != null) record['previous_peer_connection_state'] = previous;
    final srtp = state['srtp_cipher'];
    if (srtp != null) record['srtp_cipher'] = srtp;
    final version = state['dtls_version'];
    if (version != null) record['dtls_version'] = version;
    if (extra.isNotEmpty) record['extra'] = extra;
    return [record];
  }

  /// Forget the tracked snapshot state (new peer epoch).
  void reset() {
    _sent = false;
    _previous.clear();
    _pairChanges = 0;
    _pairId = null;
  }

  /// The observed pair change count (never reset between epochs of a call).
  double get pairChanges => _pairChanges.toDouble();
}

/// Visibility of a Flutter lifecycle state, like Android's process
/// lifecycle (started = visible): `resumed` and `inactive` are visible,
/// `hidden`, `paused` and `detached` are not.
@visibleForTesting
bool? v2AppForeground(AppLifecycleState? state) => switch (state) {
      null => null,
      AppLifecycleState.resumed || AppLifecycleState.inactive => true,
      AppLifecycleState.hidden ||
      AppLifecycleState.paused ||
      AppLifecycleState.detached =>
        false,
    };

/// The app_state_changed fact for [state], or null when the visibility did
/// not change (Flutter steps through inactive/hidden/paused for one move).
/// The visibility it left travels as previous_state (KMP only knows earlier
/// appState facts, not the baseline seeded at attach); `extra.trigger` is
/// the lifecycle state that caused the move.
@visibleForTesting
TelnyxV2Fact? v2AppStateFact(
    bool? previousForeground, AppLifecycleState state) {
  final foreground = v2AppForeground(state)!;
  if (previousForeground == foreground) return null;
  // Like native: a foreground start is the runtime's default and stays
  // silent; a background start is still reported.
  if (previousForeground == null && foreground) return null;
  String name(bool visible) => visible ? 'foreground' : 'background';
  return TelnyxV2Fact.appState(
    foreground ? V2AppState.foreground : V2AppState.background,
  ).withPayload(
    fields: {
      if (previousForeground != null)
        'previous_state': name(previousForeground),
    },
    extra: {'trigger': state.name},
  );
}

/// Bounded scheduling and scoped native handles only. No Dart telemetry reducer or socket.
final class CallReportV2Owner with WidgetsBindingObserver {
  CallReportV2Owner(
    String sdkVersion,
    CallReportV2Options options, {
    String? signalingHost,
  })  : _consoleMirroring = options.consoleMirroring,
        _loginType = options.initialLoginType.wireName,
        _nativeClientKey = options.nativeClientKey,
        _sdkVersion = sdkVersion,
        _osVersion = options.osVersion,
        _captureOnly = options.captureOnly,
        _environment = options.resolvedEnvironment(signalingHost),
        sdkInstanceId = options.sdkInstanceId ?? const Uuid().v4(),
        _enabled = options.enabled && !kIsWeb {
    if (!_enabled) return;
    final construction = Stopwatch()..start();
    _creationStartedAt = DateTime.now().toUtc();
    // A failed configuration parks this owner instead of leaving a poisoned
    // future behind: the reporting sink is unavailable, so later facts are
    // rejected locally and the error is consumed exactly once.
    _client = TelnyxV2Client.configure(
      nativeClientKey: options.nativeClientKey ?? sdkInstanceId,
      sdkInstanceId: sdkInstanceId,
      sdkVersion: sdkVersion,
      osVersion: options.osVersion,
      environment: _environment,
      captureOnly: options.captureOnly,
      loginType: _loginType,
    ).then<TelnyxV2Client?>(
      (client) => client,
      onError: (Object error) {
        shutdown();
        return null;
      },
    );
    try {
      _binding = WidgetsBinding.instance;
      _binding!.addObserver(this);
      // Like native's appStateSeed: the visibility at attach is the baseline,
      // not a change. Unknown (no lifecycle reported yet) stays unknown.
      _appForeground = v2AppForeground(_binding!.lifecycleState);
    } catch (_) {}
    construction.stop();
    _timeline = V2SessionTimeline(
      _hostEvent,
      creationStartedAt: _creationStartedAt!.millisecondsSinceEpoch,
    )..created();
    // The environment is resolved from the signaling host at construction,
    // but a host application may still replace it through setEnvironment
    // before it registers (the demo picks DEV after constructing the client).
    // Hold sdk_created until the environment has settled so the first fact
    // never claims the wrong environment: flush it on the first
    // setEnvironment, or before the first credential configure, whichever
    // comes first, exactly once.
    _pendingSdkCreated = TelnyxV2Fact.sdkCreated(
      construction.elapsedMicroseconds / 1000,
    );
    _sdkCreatedEnrichment = _enrichSdkCreated();
    unawaited(_sdkCreatedEnrichment!);
  }

  /// Test seam: the in-flight sdk_created enrichment, if any.
  @visibleForTesting
  Future<void>? get sdkCreatedEnrichmentForTest => _sdkCreatedEnrichment;
  Future<void>? _sdkCreatedEnrichment;

  /// JS sdk_created extra: the devices the platform reported, the permission
  /// states and the negotiated RTP capabilities, gathered asynchronously once.
  /// Whatever the platform did not report before the fact leaves stays absent.
  Future<void> _enrichSdkCreated() async {
    TelnyxV2Client? client;
    try {
      client = await _client;
    } catch (_) {
      return; // a parked owner reports nothing
    }
    if (client == null || _closed || _captureOnly) return;
    try {
      audioInputFormat = await client.audioInputFormat();
    } catch (_) {/* keep the observation absent */}
    List<Map<String, Object?>>? devices;
    Map<String, Object?>? permissions;
    Map<String, Object?>? rtpCapabilities;
    try {
      devices = await _enumerateDevices();
    } catch (_) {/* keep the observation absent */}
    try {
      permissions = await client.permissions();
    } catch (_) {/* keep the observation absent */}
    try {
      rtpCapabilities = await _rtpCapabilities();
    } catch (_) {/* keep the observation absent */}
    final fact = _pendingSdkCreated;
    if (fact == null) return; // already flushed: the observation stays absent
    final extra = <String, Object?>{
      if (devices != null && devices.isNotEmpty) 'devices': devices,
      if (permissions != null && permissions.isNotEmpty) ...permissions,
      if (rtpCapabilities != null && rtpCapabilities.isNotEmpty)
        'rtp_capabilities': rtpCapabilities,
    };
    if (extra.isEmpty) return;
    _pendingSdkCreated = fact.withPayload(extra: extra);
  }

  static Future<List<Map<String, Object?>>?> _enumerateDevices() async {
    try {
      final devices = await webrtc.navigator.mediaDevices.enumerateDevices();
      return devices
          .take(64)
          .map((device) => {
                'device_id': device.deviceId,
                'kind': device.kind,
                if (device.label.isNotEmpty) 'label': device.label,
                if ((device.groupId ?? '').isNotEmpty)
                  'group_id': device.groupId,
              })
          .toList();
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, Object?>?> _rtpCapabilities() async {
    try {
      final audioSend = await webrtc.getRtpSenderCapabilities('audio');
      final audioReceive = await webrtc.getRtpReceiverCapabilities('audio');
      final videoSend = await webrtc.getRtpSenderCapabilities('video');
      final videoReceive = await webrtc.getRtpReceiverCapabilities('video');
      return {
        'audio_send': _capabilitiesFor(audioSend),
        'audio_receive': _capabilitiesFor(audioReceive),
        'video_send': _capabilitiesFor(videoSend),
        'video_receive': _capabilitiesFor(videoReceive),
      }..removeWhere((key, value) => value == null);
    } catch (_) {
      return null;
    }
  }

  static Map<String, Object?>? _capabilitiesFor(
      webrtc.RTCRtpCapabilities? capabilities) {
    if (capabilities == null) return null;
    final codecs = <Map<String, Object?>>[];
    for (final codec in capabilities.codecs ?? const []) {
      final mime = codec.mimeType;
      final clockRate = codec.clockRate;
      if (mime == null ||
          mime.isEmpty ||
          clockRate == null ||
          !clockRate.isFinite) {
        continue;
      }
      final fmtp = codec.sdpFmtpLine;
      codecs.add({
        'mime_type': mime,
        'clock_rate': clockRate.toDouble(),
        if (codec.channels != null) 'channels': codec.channels!.toDouble(),
        if (fmtp != null && fmtp.isNotEmpty) 'sdp_fmtp_line': fmtp,
      });
    }
    final extensions = <String>[];
    for (final extension in capabilities.headerExtensions ?? const []) {
      final uri = extension.uri;
      if (uri != null && uri.isNotEmpty) extensions.add(uri);
    }
    return {
      if (codecs.isNotEmpty) 'codecs': codecs,
      if (extensions.isNotEmpty) 'header_extensions': extensions,
    };
  }

  final String sdkInstanceId;
  final bool _enabled, _consoleMirroring;
  final String? _nativeClientKey, _sdkVersion, _osVersion;
  final bool _captureOnly;
  bool get enabled => _enabled && !_closed;

  /// Derives the telemetry environment from a signaling host: the DEV
  /// signaling server (`rtcdev.telnyx.com`) reports `development`, every
  /// other host reports `production`.
  static String environmentForSignalingHost(String? host) {
    final address = host ?? DefaultConfig.telnyxProdHostAddress;
    final normalized =
        address.replaceFirst(RegExp(r'^wss?://'), '').split(':').first;
    return normalized.contains(DefaultConfig.telnyxDevHostAddress)
        ? 'development'
        : 'production';
  }

  /// Upper bound the owner applies to a single drain wait when one is driven
  /// through [awaitDrain], mirroring the shared reporting runtime's internal
  /// drain cap (`awaitV2TelemetryDrain`): a bounded flush waits at most this
  /// long for the pending queue to empty, whatever budget the caller asked
  /// for. Callers that own their own larger budget (for example
  /// [flushShutdown]) wait directly on the idle state instead.
  static const Duration flushDrainCap = Duration(milliseconds: 1500);

  /// Linger the flush awaits after a drain so the telemetry proxy forwards
  /// handed frames before the transport is closed or the network is blocked
  /// again (t057); owned here so [TelnyxClient.awaitCallReportV2Flush] and
  /// the tests share one timing seam.
  static const Duration flushLinger = Duration(milliseconds: 2000);

  /// Wait seam for the flush helpers: production awaits a real timer. Tests
  /// replace it with a fake clock so the bounded waits stay deterministic.
  @visibleForTesting
  Future<void> Function(Duration duration) flushWaitFor = Future<void>.delayed;

  /// Test seam: the call_timings emission fallback delay. Tests shorten it so
  /// the fallback path stays deterministic without a wall clock.
  @visibleForTesting
  Duration callTimingsFallbackDelay = const Duration(seconds: 3);

  late Future<TelnyxV2Client?> _client;
  final _pending = Queue<_Operation>();
  final _calls = <String, CallReportV2Call>{};
  final _pushIds = <String, String>{};
  bool _working = false, _closed = false;
  Future<void>? _cleanup;
  WidgetsBinding? _binding;

  /// The last visibility reported (or seeded at attach); null while unknown.
  bool? _appForeground;
  int droppedIngress = 0, rejectedOperations = 0;

  /// The platform audio device module's recording format (`sampleRate`,
  /// `channelCount`), read once with the sdk_created enrichment; the source
  /// of `input_settings.sample_rate`/`channel_count` where the track
  /// settings carry none (Android). Null until read or without a source.
  Map<String, Object?>? audioInputFormat;
  String _loginType, _environment;
  TelnyxV2Fact? _pendingSdkCreated, _pendingSdkCreationStarted;
  DateTime? _creationStartedAt;
  V2SessionTimeline? _timeline;
  bool _sdkCreationStartedSent = false;

  /// JS session events the bridge never synthesizes (Android only). Like the
  /// JS SDK, a session event observed while a call is live — `session_timings`
  /// and the `gateway_check_*` polls — is stamped with that call's own
  /// handle; without a live call it stays session-wide.
  void _hostEvent(String event, Map<String, Object?> payload) {
    if (!hostEventFacts || !enabled) return;
    final call = _stampedCallFor(event);
    final timestamp = DateTime.now().toUtc().toIso8601String();
    if (call == null) {
      _submit(TelnyxV2Fact.hostEvent(event, payload).at(timestamp));
      return;
    }
    _submitAttributed(
      call,
      (handle) => TelnyxV2Fact.hostEvent(event, payload, callHandle: handle)
          .at(timestamp),
    );
  }

  /// The call a session event should be stamped with: only the JS session
  /// events the native SDK stamps while a call is live (`session_timings`,
  /// `gateway_check_*`); `sdk_creation_started` stays session-wide.
  CallReportV2Call? _stampedCallFor(String event) {
    const stampable = {
      'session_timings',
      'gateway_check_started',
      'gateway_check_succeeded',
      'gateway_check_failed',
    };
    if (!stampable.contains(event)) return null;
    return _callForReport(null);
  }

  /// JS `sdk_creation_started` (order 1, before `sdk_created`): the SDK
  /// options and the redacted client options, once per owner, stamped with
  /// the owner's construction start. Flutter only learns the options at the
  /// first connect, so the fact is held with `sdk_created` when that is
  /// still pending and leaves first.
  void sdkCreationStarted(
    Map<String, Object?> options,
    Map<String, Object?> rawClientOptions,
  ) {
    if (_sdkCreationStartedSent || !hostEventFacts || !enabled) return;
    _sdkCreationStartedSent = true;
    final fact = TelnyxV2Fact.hostEvent('sdk_creation_started', {
      'options': options,
      'raw_client_options': rawClientOptions,
    }).at((_creationStartedAt ?? DateTime.now().toUtc()).toIso8601String());
    if (_pendingSdkCreated != null) {
      _pendingSdkCreationStarted = fact;
    } else {
      _submit(fact);
    }
  }

  /// A connect (or reconnect) chain starts: JS `_ensureChain`.
  void connectCalled() => _timeline?.connectCalled();

  /// Submits the held `sdk_created` fact exactly once, onto the client the
  /// environment settled on. Called when the environment is replaced by
  /// [setEnvironment] or before the first credential configure, whichever
  /// comes first.
  Future<void> _flushSdkCreated(TelnyxV2Client client) async {
    final created = _pendingSdkCreated;
    if (created == null) return;
    final started = _pendingSdkCreationStarted;
    _pendingSdkCreated = null;
    _pendingSdkCreationStarted = null;
    await client.submit([if (started != null) started, created]);
  }

  CallReportV2Call beginCall(
    String id, {
    required bool outbound,
    bool trickleIce = false,
    bool forceRelay = false,
    required int iceServersCount,
    required bool customIceServers,
    String? callerNumber,
    String? callerName,
    String? destinationNumber,
    List<String>? preferredCodecs,
    List<String>? customHeaderNames,
    List<TxIceServer>? iceServers,
    Map<String, Object?>? rawCallOptions,
  }) {
    final timestamp = DateTime.now().toUtc().toIso8601String();
    final old = _calls[id];
    if (old != null) _endReplacedSegment(old, timestamp);
    old?._reject();
    final call =
        CallReportV2Call._(this, id, outbound, recoveredLeg: old != null);
    if (!enabled || (old == null && _calls.length >= 256)) {
      droppedIngress++;
      call._reject();
      return call;
    }
    _calls[id] = call;
    _enqueue(
      (client) async {
        if (!call._valid) return;
        final handle = await client.beginCall(id, replace: old != null);
        if (!call._handle.isCompleted) call._handle.complete(handle);
        await client.submit([
          TelnyxV2Fact.callStarted(
            handle,
            outbound: outbound,
            trickleIce: trickleIce,
            forceRelay: forceRelay,
            isReattach: old != null,
            iceServersCount: iceServersCount,
            customIceServers: customIceServers,
            callerNumber: callerNumber,
            callerName: callerName,
            destinationNumber: destinationNumber,
            preferredCodecs: preferredCodecs,
            customHeaderNames: customHeaderNames,
          ).at(timestamp).withPayload(
                fields: rawCallOptions == null || rawCallOptions.isEmpty
                    ? null
                    : {'raw_call_options': rawCallOptions},
                extra: _iceServersExtra(iceServers),
              ),
        ]);
      },
      critical: true,
      rejected: () {
        call._reject();
        if (identical(_calls[id], call)) _calls.remove(id);
      },
    );
    return call;
  }

  /// JS call_started extra: the effective ICE servers (url and whether a
  /// credential exists, never the credential itself).
  static Map<String, Object?>? _iceServersExtra(List<TxIceServer>? servers) {
    if (servers == null || servers.isEmpty) return null;
    final entries = <Map<String, Object?>>[];
    for (final server in servers) {
      final hasCredential =
          server.credential != null || server.username != null;
      for (final url in server.urls) {
        if (url.isEmpty) continue;
        entries.add({'url': url, 'has_credential': hasCredential});
        if (entries.length >= 32) return {'ice_servers': entries};
      }
    }
    return entries.isEmpty ? null : {'ice_servers': entries};
  }

  /// A recovery reattach replaces the live call segment (JS
  /// `sdk:attach-recovery`): the old segment ends `network_lost` with
  /// NORMAL_CLEARING/16 before the same-id lease is reissued, so the report
  /// never loses the pre-reattach facts and the recovered segment continues
  /// under a fresh `call_started`.
  void _endReplacedSegment(CallReportV2Call old, String timestamp) {
    if (old._ended) return;
    old._ended = true;
    final pendingTimings = old.takeTimingsForEnd();
    // Gap #3: like the JS attach-recovery hangup, the old leg moves to
    // `recovering` only now, at the reattach (it stayed active offline).
    final enterRecovering =
        old._lastNonTerminalWireState != V2CallState.recovering && !old._ending;
    old
      .._recoveryPending = false
      .._lastNonTerminalWireState = V2CallState.recovering;
    _enqueue((client) async {
      final handle = await old._handle.future;
      if (handle == null) return;
      await client.submit([
        if (pendingTimings != null)
          TelnyxV2Fact.hostEvent('call_timings', pendingTimings,
                  callHandle: handle)
              .at(timestamp),
        if (enterRecovering)
          TelnyxV2Fact.callState(
            handle,
            V2CallState.recovering,
            timestamp: timestamp,
          ),
        TelnyxV2Fact.callEndedWithCause(
          handle,
          reason: 'network_lost',
          lastState: V2CallState.recovering.wireName,
          answered: old._answered,
          durationMs: 0,
          cause: 'NORMAL_CLEARING',
          causeCode: 16,
          initiator: 'sdk:attach-recovery',
          timestamp: timestamp,
        ),
      ]);
    }, critical: true);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final fact = v2AppStateFact(_appForeground, state);
    _appForeground = v2AppForeground(state);
    if (fact == null) return;
    // Visibility is an observation, not permission to park an active VoIP report socket.
    // Native OS lifecycle owners may explicitly suspend when execution is actually unavailable.
    _enqueue((client) => client.submit([fact]));
  }

  void _enqueue(
    Future<void> Function(TelnyxV2Client) operation, {
    bool critical = false,
    void Function()? rejected,
    TelnyxV2Fact? fact,
    bool expendable = false,
  }) {
    if (!enabled) {
      rejected?.call();
      return;
    }
    if (_pending.length >= 128 && !expendable) {
      // A burst of forwarded log lines must not crowd out a structured fact
      // (a trickle answer's endOfCandidates frame): the oldest queued log
      // line yields its slot.
      _Operation? victim;
      for (final queued in _pending) {
        if (queued.expendable) {
          victim = queued;
          break;
        }
      }
      if (victim != null) {
        _pending.remove(victim);
        droppedIngress++;
        victim.rejected?.call();
      }
    }
    if (_pending.length >= 128) {
      droppedIngress++;
      rejected?.call();
      if (critical)
        shutdown(); // Auth transitions cannot silently leave the previous credentials active.
      return;
    }
    _pending.add(_Operation(operation, rejected, critical,
        fact: fact, expendable: expendable));
    if (!_working) unawaited(_drain());
  }

  Future<void> _drain() async {
    _working = true;
    try {
      while (_pending.isNotEmpty && !_closed) {
        final operation = _pending.removeFirst();
        try {
          final client = await _client;
          if (client == null) {
            // Configure failed; the owner is parked and facts are rejected.
            rejectedOperations++;
            operation.rejected?.call();
            continue;
          }
          if (operation.fact != null &&
              operation.attempts == 0 &&
              _pending.isNotEmpty &&
              _pending.first.fact != null &&
              _pending.first.attempts == 0) {
            await _submitBatch(client, operation);
            continue;
          }
          await operation.run(client).timeout(const Duration(seconds: 3));
        } catch (_) {
          if (operation.critical) {
            rejectedOperations++;
            operation.rejected?.call();
            shutdown(); // A rejected reporting fact must not park a live call's telemetry.
          } else if (operation.attempts + 1 < _operationRetryLimit) {
            // A transport outage (no network while the app is backgrounded,
            // failed native socket open) must not lose observations: keep
            // them queued and send them when the transport recovers.
            operation.attempts++;
            _pending.addFirst(operation);
            await Future<void>.delayed(_operationRetryDelay);
          } else {
            rejectedOperations++;
            operation.rejected?.call();
          }
        }
      }
    } finally {
      _working = false;
    }
  }

  /// Hands [first] and the plain submits queued right behind it to the
  /// bridge as one batch, so an ICE-gathering burst drains in a few platform
  /// calls instead of one per fact. A batch the bridge refuses (size bound,
  /// one malformed fact, transport outage) is put back, flagged as tried, so
  /// each fact then runs alone with the usual retry and rejection rules.
  Future<void> _submitBatch(TelnyxV2Client client, _Operation first) async {
    final batch = <_Operation>[first];
    while (batch.length < _submitBatchLimit &&
        _pending.isNotEmpty &&
        _pending.first.fact != null &&
        _pending.first.attempts == 0) {
      batch.add(_pending.removeFirst());
    }
    try {
      await client
          .submit([for (final operation in batch) operation.fact!]).timeout(
              const Duration(seconds: 3));
    } catch (_) {
      for (final operation in batch.reversed) {
        operation.attempts++;
        _pending.addFirst(operation);
      }
    }
  }

  /// Whether queued observations reach the telemetry transport. `false` when
  /// reporting is disabled, the owner was shut down (its queue was rejected
  /// and cleared), or the configuration is capture-only: in all three cases a
  /// flush has nothing to wait for and may return promptly.
  bool get sendsToServer => _enabled && !_closed && !_captureOnly;

  /// Waits at most [maxWait] (capped at [flushDrainCap]) for the pending
  /// reporting queue to drain: every queued observation handed to the
  /// telemetry transport. Drained means handed, not received: the shared
  /// reporting runtime (telnyx_kmp) exposes no acknowledgement or in-flight
  /// count, so this is never a server acknowledgement. Returns false when the
  /// deadline expired first; a shut-down owner reports true because its
  /// remaining records were rejected locally.
  Future<bool> awaitDrain([Duration maxWait = flushDrainCap]) {
    return _waitForIdle(
      maxWait < flushDrainCap ? maxWait : flushDrainCap,
    );
  }

  /// Lingers for [flushLinger] so the telemetry proxy forwards the handed
  /// frames before the transport is closed or the network is blocked again
  /// (t057).
  Future<void> lingerForFlush() => flushWaitFor(flushLinger);

  /// Shared bounded wait for the reporting queue to reach an idle state. The
  /// wait consumes the poll cadence through [flushWaitFor] until either the
  /// queue is idle or [maxWait] elapsed, so the bound holds without a wall
  /// clock and stays deterministic under a fake clock.
  Future<bool> _waitForIdle(Duration maxWait) async {
    final remaining = maxWait < Duration.zero ? Duration.zero : maxWait;
    var waited = Duration.zero;
    while (true) {
      if (_closed || (_pending.isEmpty && !_working)) return true;
      if (waited >= remaining) return false;
      final step = remaining - waited < _flushPollInterval
          ? remaining - waited
          : _flushPollInterval;
      await flushWaitFor(step);
      waited += step;
    }
  }

  void configureSip(String login, String password) {
    final timestamp = DateTime.now().toUtc().toIso8601String();
    _loginType = login.toLowerCase().startsWith('gencred')
        ? 'gencred'
        : 'sip_credentials';
    final type = _loginType;
    _appliedSipLogin = login;
    _appliedSipPassword = password;
    _appliedToken = null;
    _appliedAnonymousTarget = null;
    _enqueue((client) async {
      await _flushSdkCreated(client);
      await client.updateSignalingContext(
        generation: null,
        voiceSdkId: null,
        serverSessionId: null,
        loginType: type,
      );
      await client.configureSip(login, password, timestamp: timestamp);
      await client.resumeTelemetry();
    }, critical: true);
  }

  void configureToken(String token) {
    final timestamp = DateTime.now().toUtc().toIso8601String();
    _loginType = 'token';
    _appliedToken = token;
    _appliedSipLogin = null;
    _appliedSipPassword = null;
    _appliedAnonymousTarget = null;
    _enqueue((client) async {
      await _flushSdkCreated(client);
      await client.updateSignalingContext(
        generation: null,
        voiceSdkId: null,
        serverSessionId: null,
        loginType: 'token',
      );
      await client.configureToken(token, timestamp: timestamp);
      await client.resumeTelemetry();
    }, critical: true);
  }

  void suspendTelemetry() {
    _enqueue((client) => client.suspendTelemetry(), critical: true);
  }

  /// Cycles the native telemetry transport after a signaling (re)connect (E4).
  ///
  /// The native V2 sender only drains its pending queue when it reaches the
  /// authenticated state — `drain()` runs from the telemetry login response —
  /// so a transport whose WebSocket was severed without a close callback during
  /// a connectivity loss never re-drains, even after the signaling socket
  /// reconnects: re-opening the signaling socket does not touch the telemetry
  /// transport. Suspending (closes the transport socket, sender back to `idle`)
  /// and resuming (fresh open → telemetry login → drain) re-arms that path and
  /// flushes the V2 records queued while the transport was dead. Best effort:
  /// a failure here must never break reconnect handling.
  void refreshTelemetryTransport() {
    _enqueue((client) async {
      try {
        await client.suspendTelemetry();
        await client.resumeTelemetry();
      } catch (_) {
        /* The native sender's own retry backoff still applies. */
      }
    });
  }

  void configureAnonymous({
    String targetType = 'ai_assistant',
    String targetId = '',
  }) {
    final timestamp = DateTime.now().toUtc().toIso8601String();
    _loginType = 'anonymous';
    _appliedAnonymousTarget = targetType;
    _appliedAnonymousTargetId = targetId;
    _appliedToken = null;
    _appliedSipLogin = null;
    _appliedSipPassword = null;
    _enqueue(
      (client) async {
        await _flushSdkCreated(client);
        await client.configureAnonymous(
          targetType,
          targetId,
          timestamp: timestamp,
        );
      },
      critical: true,
    );
  }

  String? _appliedSipLogin, _appliedSipPassword, _appliedToken;
  String? _appliedAnonymousTarget, _appliedAnonymousTargetId;

  /// Replaces the telemetry environment on the same reporting owner without
  /// dropping credentials: signaling, authentication and V2 telemetry all
  /// follow the application's DEV/PROD selection.
  void setEnvironment(String environment) {
    if (_environment == environment || !_enabled) return;
    final loginType = _loginType;
    final sipLogin = _appliedSipLogin;
    final sipPassword = _appliedSipPassword;
    final token = _appliedToken;
    final anonymousTarget = _appliedAnonymousTarget;
    final anonymousTargetId = _appliedAnonymousTargetId;
    _enqueue((client) async {
      _environment = environment;
      try {
        await client.shutdown();
      } catch (_) {}
      final replacement = await TelnyxV2Client.configure(
        nativeClientKey: _nativeClientKey ?? sdkInstanceId,
        sdkInstanceId: sdkInstanceId,
        sdkVersion: _sdkVersion ?? '',
        osVersion: _osVersion ?? '',
        environment: environment,
        captureOnly: _captureOnly,
        loginType: loginType,
      );
      _client = Future.value(replacement);
      // The environment is now settled: the held sdk_created fact leaves on
      // the replacement client, so the first fact of the new session carries
      // the environment the application actually selected.
      await _flushSdkCreated(replacement);
      if (sipLogin != null) {
        await replacement.configureSip(
          sipLogin,
          sipPassword ?? '',
          timestamp: DateTime.now().toUtc().toIso8601String(),
        );
        await replacement.resumeTelemetry();
      } else if (token != null) {
        await replacement.configureToken(
          token,
          timestamp: DateTime.now().toUtc().toIso8601String(),
        );
        await replacement.resumeTelemetry();
      } else if (anonymousTarget != null) {
        await replacement.configureAnonymous(
          anonymousTarget,
          anonymousTargetId ?? '',
          timestamp: DateTime.now().toUtc().toIso8601String(),
        );
      }
    }, critical: true);
  }

  /// Stable correlation identity for one push delivery. Observations made for
  /// the same delivery (receipt, processing, attach, actions) carry the same
  /// `telnyx_telemetry_push_id`; a delivery without an observed call or
  /// signaling identity cannot be correlated and gets none.
  String? pushIdFor({String? voiceSdkId, String? callId}) {
    final key = _pushIdKey(voiceSdkId, callId);
    if (key == null) return null;
    final callKey = callId?.trim().isNotEmpty == true ? 'c:$callId' : null;
    // One delivery keeps one push id whichever key a report resolves it by:
    // an id already known for the call (adopted from a background receipt
    // that had no voice sdk id, say) wins over minting a new one.
    final existing =
        _pushIds[key] ?? (callKey == null ? null : _pushIds[callKey]);
    final id = existing ?? const Uuid().v4();
    while (_pushIds.length >= 32) {
      _pushIds.remove(_pushIds.keys.first);
    }
    _pushIds[key] = id;
    if (callKey != null) _pushIds.putIfAbsent(callKey, () => id);
    return id;
  }

  /// Adopts a push id minted outside this owner (for example by the FCM
  /// background isolate) so the delivery processed here carries the same
  /// `telnyx_telemetry_push_id` as the background receipt. An id already
  /// tracked for the key is never replaced.
  void adoptPushId({
    required String pushId,
    String? voiceSdkId,
    String? callId,
  }) {
    final key = _pushIdKey(voiceSdkId, callId);
    if (key == null || _pushIds.containsKey(key)) return;
    while (_pushIds.length >= 32) {
      _pushIds.remove(_pushIds.keys.first);
    }
    _pushIds[key] = pushId;
    if (callId?.trim().isNotEmpty == true) {
      _pushIds.putIfAbsent('c:$callId', () => pushId);
    }
  }

  static String? _pushIdKey(String? voiceSdkId, String? callId) {
    return voiceSdkId?.trim().isNotEmpty == true
        ? 'v:$voiceSdkId'
        : callId?.trim().isNotEmpty == true
            ? 'c:$callId'
            : null;
  }

  void forgetPushId({String? voiceSdkId, String? callId}) {
    if (voiceSdkId != null) _pushIds.remove('v:$voiceSdkId');
    if (callId != null) _pushIds.remove('c:$callId');
  }

  /// Submits one typed native-push observation. When [call] is known the
  /// observation is attributed to that call's own lease; otherwise it stays
  /// SDK-wide and the native owner fans it out exactly like Android/iOS. A
  /// rejected push observation never parks the reporting owner.
  void pushObservation(TelnyxV2Fact fact, {CallReportV2Call? call}) {
    final attributed = call;
    _enqueue((client) async {
      if (attributed != null) {
        final handle = await attributed._handle.future;
        if (!attributed._valid || handle == null) return;
        await client.submit([fact.atCallHandle(handle)]);
        return;
      }
      await client.submit([fact]);
    });
  }

  void _submit(TelnyxV2Fact fact, {bool expendable = false}) => _enqueue(
        (client) => client.submit([fact]),
        fact: fact,
        expendable: expendable,
      );

  /// Forwards one SDK log line to the V2 report as one categorized `logs`
  /// event (the KMP `categorizeLog` classes it like the JS categories
  /// call/connection/ice/media/warning/error/general).
  ///
  /// Levels map to the KMP vocabulary — trace/verbose to debug, debug, info,
  /// warn/warning to warn, error — and only debug/info/warn/error lines are
  /// forwarded. Two caps apply before a line leaves:
  ///
  /// - a 16 KiB per-line size cap: oversized lines are skipped (they are
  ///   never truncated), and
  /// - a token-bucket rate cap of 50 lines/s with a burst of 100: lines
  ///   beyond the bucket are dropped and counted, and when the bucket
  ///   refills exactly one `V2 log rate cap: dropped N lines` info line
  ///   reports how many lines were dropped.
  void consoleLog(String level, String message) {
    // Existing global utilities without an owning client are deliberately not broadcast.
    // Native shared sanitizer runs before either capture or telemetry delivery.
    if (!_consoleMirroring) return;
    final wireLevel = _logEntryLevels[level];
    if (wireLevel == null) return;
    if (utf8.encode(message).length > 16 * 1024) return;
    final summary = logRateCap.admit();
    if (summary < 0) return;
    if (summary > 0) {
      _submit(
          TelnyxV2Fact.logEntry(
              'info', 'V2 log rate cap: dropped $summary lines'),
          expendable: true);
    }
    _submit(TelnyxV2Fact.logEntry(wireLevel, message), expendable: true);
  }

  /// Wire vocabulary for forwarded log lines; unmapped levels are not
  /// forwarded. `trace`/`verbose` collapse to `debug`, `warning` to `warn`.
  static const Map<String, String> _logEntryLevels = {
    'trace': 'debug',
    'verbose': 'debug',
    'debug': 'debug',
    'info': 'info',
    'warn': 'warn',
    'warning': 'warn',
    'error': 'error',
  };

  /// Test seam: the forwarded-line rate cap. Tests may replace it.
  @visibleForTesting
  V2LogRateCap logRateCap = V2LogRateCap();

  /// Forwards one structured SDK error to the V2 `error` family with the
  /// SDK's coded vocabulary. The fact is stamped with the owning call's own
  /// native handle: the named call when it is live, otherwise the active
  /// call (session errors raised while a call is active belong to that call's
  /// report, like the JS SDK stamping the active call_id — B1/B2). Errors
  /// without a live call are not reportable through the bridge: an empty
  /// handle is rejected by the KMP contract, so they stay unreported.
  void callError(
    TelnyxError error, {
    String? callId,
  }) {
    final call = _callForReport(callId);
    if (call == null) return;
    _submitAttributed(call, (handle) {
      return TelnyxV2Fact.error(
        handle,
        name: error.name,
        message: error.message,
        code: error.code.toString(),
        isFatal: error.fatal,
      );
    });
  }

  /// Forwards one structured SDK warning to the V2 `call_warning` family
  /// like JS `CallTelemetry.onWarning`. The warning is stamped with the named
  /// call's own handle when that call is live; warnings without a call are
  /// SDK-only and never fabricate attribution. Metric, value and threshold
  /// travel when the detector measured them.
  void callWarning(
    TelnyxWarning warning, {
    String? callId,
  }) {
    final call = callId == null || callId.isEmpty ? null : _calls[callId];
    if (call == null) return;
    final context = warning.context;
    final metric = context?['metric'];
    final value = (context?['value'] as num?)?.toDouble();
    final threshold = (context?['threshold'] as num?)?.toDouble();
    _submitAttributed(call, (handle) {
      return TelnyxV2Fact.callWarning(
        handle,
        code: warning.code,
        name: warning.name,
        metric: metric is String && metric.isNotEmpty ? metric : null,
        value: value,
        threshold: threshold,
        message: warning.message.isNotEmpty ? warning.message : null,
      );
    });
  }

  /// Whether the native bridge maps the contract host-event facts
  /// (`mediaPermission`, `socketFailed`). Only the Android plugin does; the
  /// iOS bridge would reject them, so they are not sent there.
  @visibleForTesting
  bool hostEventFacts = defaultTargetPlatform == TargetPlatform.android;

  /// One `media_permission` answer for [callId]'s own getUserMedia, like JS
  /// `CallTelemetry.onMediaAccess` -> `SessionTelemetry.mediaAccess`: kind
  /// `microphone` (the SDK only asks for audio), granted unless [error] is
  /// set, `after_recovery` on the media-permission recovery retry. A denial
  /// carries the platform error's name/message and the SDK [errorCode]
  /// (42001 permission denied, 42003 otherwise); [constraints] travel under
  /// `extra.constraints` like JS.
  void mediaPermission({
    String? callId,
    required bool granted,
    bool afterRecovery = false,
    Object? error,
    int? errorCode,
    Map<String, Object?>? constraints,
  }) {
    if (!hostEventFacts) return;
    final call = _callForReport(callId);
    if (call == null) return;
    final timestamp = DateTime.now().toUtc().toIso8601String();
    final failure = granted ? null : _platformError(error);
    _submitAttributed(call, (handle) {
      return TelnyxV2Fact.mediaPermission(
        handle,
        kind: 'microphone',
        granted: granted,
        afterRecovery: afterRecovery,
        errorName: failure?.$1,
        errorMessage: failure?.$2,
        errorCode: granted ? null : errorCode?.toString(),
        extra: constraints == null || constraints.isEmpty
            ? null
            : {'constraints': constraints},
        timestamp: timestamp,
      );
    });
  }

  /// The platform error's (name, message), like JS `toErrorInfo` reading a
  /// DOMException: a [PlatformException]'s code is its name. flutter_webrtc
  /// rejects getUserMedia with a plain String carrying the DOMException name
  /// ("getUserMedia(): DOMException, NotAllowedError"): that name is the JS
  /// `error.name`, never the Dart type `String`.
  static (String, String) _platformError(Object? error) => switch (error) {
        PlatformException(:final code, :final message) => (
            code.isEmpty ? 'PlatformException' : code,
            message ?? '',
          ),
        null => ('Error', ''),
        String() => (_domExceptionName(error) ?? 'Error', error),
        _ => (
            _domExceptionName(error.toString()) ?? error.runtimeType.toString(),
            error.toString(),
          ),
      };

  static final RegExp _domExceptionNamePattern = RegExp(
    r'\b(NotAllowedError|NotFoundError|NotReadableError|OverconstrainedError|'
    r'SecurityError|AbortError|InvalidStateError|TypeError)\b',
  );

  static String? _domExceptionName(String text) =>
      _domExceptionNamePattern.firstMatch(text)?.group(1);

  /// Resolves the call a report observation belongs to: the named call when
  /// one is given (live or not — stale attributions are rejected locally),
  /// otherwise the most recently begun live call.
  CallReportV2Call? _callForReport(String? callId) {
    if (callId == null || callId.isEmpty) {
      CallReportV2Call? latest;
      for (final call in _calls.values) {
        if (call.valid) latest = call;
      }
      return latest;
    }
    return _calls[callId];
  }

  void _submitAttributed(
    CallReportV2Call call,
    TelnyxV2Fact Function(String handle) make,
  ) {
    _enqueue((client) async {
      final handle = await call._handle.future;
      if (!call.valid || handle == null) return;
      await client.submit([make(handle)]);
    });
  }

  void socketStarting(String url) {
    _submit(TelnyxV2Fact.socketStarting(url));
    _timeline?.socketStarting();
  }

  void socketOpened(String url) {
    _submit(TelnyxV2Fact.socketOpened(url));
    _timeline?.socketOpened();
  }

  /// One signaling socket close observation. Like JS `CloseEvent.wasClean`,
  /// the close is clean only when the peer sent close code 1000; anything
  /// else (including a socket that never saw a close frame) is not clean.
  void socketClosed({
    int? code,
    String? reason,
    bool failed = false,
    bool byClient = false,
  }) =>
      _submit(
        TelnyxV2Fact.socketClosed(
          code: code,
          reason: reason,
          failed: failed,
          byClient: byClient,
        ).withPayload(extra: {'was_clean': code == 1000}),
      );

  /// Announces the login frame the SDK is about to send: [rpcId] is that
  /// frame's JSON-RPC id and [resumeSessionId] the prior server session the
  /// frame asks to resume (a first login has nothing to resume).
  void nextLogin(String? resumeSessionId, String rpcId) =>
      _enqueue((client) => client.nextLogin(resumeSessionId, rpcId));

  /// One connect attempt that failed before the socket opened (gap #2),
  /// like JS `socketEnded` without `openedAt`: `socket_failed` with
  /// [attempt], [willRetry], close code 1006 and the canonical
  /// SocketError/45001 error, `extra.elapsed_ms`/`online`/`was_clean` (and
  /// the platform `error_type`). Never a `socket_closed` for a socket that
  /// never opened. A bridge without host events (iOS) keeps the legacy
  /// `socket_closed` fact (code 500, failed). Like the JS SDK, a socket
  /// failure observed while a call is live is stamped with that call.
  void socketFailed({
    required int attempt,
    required bool willRetry,
    required bool online,
    required int elapsedMs,
    String? errorType,
    String? legacyReason,
  }) {
    final timestamp = DateTime.now().toUtc().toIso8601String();
    if (!hostEventFacts) {
      socketClosed(code: 500, reason: legacyReason, failed: true);
      return;
    }
    final call = _callForReport(null);
    TelnyxV2Fact fact(String? handle) => TelnyxV2Fact.socketFailed(
          attempt: attempt < 1 ? 1 : attempt,
          willRetry: willRetry,
          callHandle: handle,
          extra: {
            'was_clean': false,
            'elapsed_ms': elapsedMs < 0 ? 0 : elapsedMs,
            'online': online,
            if (errorType != null && errorType.isNotEmpty)
              'error_type': errorType,
          },
          timestamp: timestamp,
        );
    if (call == null) {
      _submit(fact(null));
      return;
    }
    _submitAttributed(call, fact);
  }

  /// One connectivity observation, mapped to the V2 `network_changed` event
  /// like JS `networkSnapshot`: an offline transition (online -> offline/none)
  /// and its recovery are emitted as their own facts, deduplicated by the
  /// caller. The [trigger] names the transition (`initial`, `offline`,
  /// `online`, `connection_change`) like the Android FIX4 capture.
  /// B1: like a JS shared session event, a network change observed while
  /// calls are live is reported once per active call, stamped with that
  /// call (JS sender `_build` fan-out); with no live call it stays
  /// session-wide. Bridges without host events keep the session-wide fact.
  void networkChanged({
    required String networkType,
    required bool online,
    bool initial = false,
    String? trigger,
  }) {
    unawaited(_networkChanged(
      networkType: networkType,
      online: online,
      initial: initial,
      trigger: trigger,
    ));
  }

  /// The first connect's initial `network_changed` (JS/native report the
  /// network before the first socket): [probe] runs inside the ordered queue,
  /// so the fact precedes any socket fact enqueued after this call and the
  /// shared core derives socket_connect_started/call_started `online` from it.
  /// [probe] returns null when the network was already reported.
  void initialNetwork(Future<(String, bool)?> Function() probe) {
    _enqueue((client) async {
      final observed = await probe();
      if (observed == null) return;
      final (networkType, online) = observed;
      double? downlinkMbps;
      if (online) {
        try {
          downlinkMbps = await client.downlink();
        } catch (_) {
          // The estimate stays absent when the platform has no source.
        }
      }
      if (downlinkMbps != null && !downlinkMbps.isFinite) downlinkMbps = null;
      await client.submit([
        TelnyxV2Fact.networkChanged(
          networkType: networkType,
          online: online,
          initial: true,
          trigger: 'initial',
          downlinkMbps: downlinkMbps,
          timestamp: DateTime.now().toUtc().toIso8601String(),
        ),
      ]);
    });
  }

  /// The platform's downstream estimate travels only when the platform really
  /// reported one (Android: NetworkCapabilities.linkDownstreamBandwidthKbps).
  Future<void> _networkChanged({
    required String networkType,
    required bool online,
    required bool initial,
    required String? trigger,
  }) async {
    double? downlinkMbps;
    if (online) {
      try {
        final client = await _client;
        downlinkMbps = await client?.downlink();
      } catch (_) {
        // The estimate stays absent when the platform has no source.
      }
    }
    if (downlinkMbps != null && !downlinkMbps.isFinite) downlinkMbps = null;
    final timestamp = DateTime.now().toUtc().toIso8601String();
    TelnyxV2Fact make([String? handle]) => TelnyxV2Fact.networkChanged(
          networkType: networkType,
          online: online,
          initial: initial,
          trigger: trigger,
          downlinkMbps: downlinkMbps,
          timestamp: timestamp,
          callHandle: handle,
        );
    final live = hostEventFacts
        ? _calls.values.where((call) => call.valid).toList()
        : const <CallReportV2Call>[];
    if (live.isEmpty) {
      _submit(make());
      return;
    }
    for (final call in live) {
      _submitAttributed(call, make);
    }
  }

  void signalingFrame(Object? frame, {required bool outbound}) {
    if (frame is! String) return;
    // KMP's conservative batch bound allows six escaped bytes per input UTF-8 byte.
    if (utf8.encode(frame).length > 40 * 1024) {
      droppedIngress++;
      return;
    }
    try {
      // Structural admission only: KMP retains semantic validation and sanitization.
      final decoded = jsonDecode(frame);
      if (decoded is Map<String, dynamic>) {
        _timeline?.frame(decoded, outbound: outbound);
        // Gap #7: the KMP sanitizer only knows credential keys, so the push
        // device token is redacted here, in the telemetry copy only.
        final cleaned = _withoutPushDeviceToken(decoded);
        final text = identical(cleaned, decoded) ? frame : jsonEncode(cleaned);
        _submit(TelnyxV2Fact.signalingFrame(text, outbound: outbound));
      }
    } catch (_) {
      /* Non-object/malformed frames must not poison the reporting owner. */
    }
  }

  /// `push_device_token` and its spellings (`pushDeviceToken`,
  /// `push-device-token`): case folded, `-`/`_` separators ignored.
  static bool _isPushDeviceTokenKey(String key) =>
      key.replaceAll(RegExp('[-_]'), '').toLowerCase() == 'pushdevicetoken';

  /// [value] with every non-empty push device token, at any depth, replaced
  /// by `[REDACTED]`; the same instance when there is nothing to redact.
  static Object? _withoutPushDeviceToken(Object? value) {
    if (value is Map) {
      var changed = false;
      final copy = <String, Object?>{};
      value.forEach((key, child) {
        final cleaned =
            _isPushDeviceTokenKey('$key') && child != null && child != ''
                ? '[REDACTED]'
                : _withoutPushDeviceToken(child);
        changed |= !identical(cleaned, child);
        copy['$key'] = cleaned;
      });
      return changed ? copy : value;
    }
    if (value is List) {
      final copy = [for (final child in value) _withoutPushDeviceToken(child)];
      for (var i = 0; i < copy.length; i++) {
        if (!identical(copy[i], value[i])) return copy;
      }
    }
    return value;
  }

  void clientReady() {
    _submit(TelnyxV2Fact.clientReady());
    // JS: right after each client_ready, the connect chain's step times.
    _timeline?.clientReady();
  }

  /// One gateway registration state, with the source the state was observed
  /// from (`result` for a gateway_state RPC answer) when known.
  void gateway(String state, {String? source}) => _submit(
        TelnyxV2Fact.gateway(state).withPayload(
          extra: source == null || source.isEmpty ? null : {'source': source},
        ),
      );

  void signalingContext(
    int generation,
    String? voiceSdkId,
    String? serverSessionId,
  ) {
    final type = _loginType;
    _enqueue(
      (client) => client.updateSignalingContext(
        generation: generation,
        voiceSdkId: voiceSdkId,
        serverSessionId: serverSessionId,
        loginType: type,
      ),
    );
  }

  static V2CallState mapState(CallState state) => switch (state) {
        CallState.newCall => V2CallState.newCall,
        CallState.connecting => V2CallState.requesting,
        CallState.ringing => V2CallState.ringing,
        CallState.active => V2CallState.active,
        CallState.held => V2CallState.held,
        // DROPPED is a recoverable state (like RECONNECTING/RENEGOTIATION):
        // the report stays in recovery until the call is reattached or
        // reconnection finally gives up.
        CallState.reconnecting ||
        CallState.renegotiation ||
        CallState.dropped =>
          V2CallState.recovering,
        CallState.done || CallState.error => V2CallState.hangup,
      };

  /// Classifies `call_ended`'s `end_reason` the way the JS SDK's
  /// `mapEndReason` does. The KMP 0.2.4 bridge fact carries only `reason`
  /// (no `cause`/`cause_code`/`sip_code`/`sip_reason`), so the classification
  /// must happen here, at the only site that sees the hangup cause.
  static V2CallEndReason classifyEndReason({
    required String reason,
    required CallTerminationReason? termination,
    required bool answered,
    required bool outbound,
  }) =>
      switch (reason) {
        'network_lost' => V2CallEndReason.networkLost,
        'failed' => V2CallEndReason.failed,
        'local_hangup' when !answered =>
          outbound ? V2CallEndReason.cancelled : V2CallEndReason.rejected,
        'local_hangup' => V2CallEndReason.localHangup,
        _ => _classifyRemote(termination),
      };

  /// Remote classifications mirror the JS `mapEndReason` generic pre-answer
  /// rule: `busy` for USER_BUSY/CALL_REJECTED_BUSY/486/600, `no_answer` for
  /// the no-answer causes and 480/408, and `remote_hangup` for everything
  /// else — never `failed`, never `rejected`.
  static const List<String> _noAnswerCauseNames = [
    'NO_ANSWER',
    'NO_USER_RESPONSE',
    'ORIGINATOR_CANCEL_TIMEOUT',
    'USER_ALERTING_NO_ANSWER',
  ];

  static V2CallEndReason _classifyRemote(CallTerminationReason? termination) {
    final cause = termination?.cause;
    final causeCode = termination?.causeCode;
    final sipCode = termination?.sipCode;
    if (cause == 'USER_BUSY' ||
        cause == 'CALL_REJECTED_BUSY' ||
        causeCode == 17 ||
        sipCode == 486 ||
        sipCode == 600) {
      return V2CallEndReason.busy;
    }
    if (_noAnswerCauseNames.contains(cause) ||
        causeCode == 18 ||
        causeCode == 19 ||
        sipCode == 480 ||
        sipCode == 408) {
      return V2CallEndReason.noAnswer;
    }
    return V2CallEndReason.remoteHangup;
  }

  Future<List<String>> capturedFrames() async {
    if (!_enabled) return const [];
    while (_working) {
      await Future<void>.delayed(Duration.zero);
    }
    if (_closed) {
      await _cleanup;
      return const [];
    }
    final client = await _client;
    if (client == null) return const [];
    return client.capturedFrames();
  }

  void shutdown() {
    if (_closed) return;
    _closed = true;
    _binding?.removeObserver(this);
    _binding = null;
    for (final operation in _pending) {
      operation.rejected?.call();
    }
    _pending.clear();
    for (final call in _calls.values) {
      call._reject();
    }
    _calls.clear();
    if (_enabled)
      _cleanup = () async {
        try {
          final client = await _client;
          await client?.shutdown();
        } catch (_) {}
      }();
  }

  /// Shuts the owner down only after giving the reporting queue a bounded
  /// window to drain, so short-lived clients (for example a push-decline
  /// temp client in a background isolate) can flush queued observations to
  /// the telemetry transport instead of having them rejected by an immediate
  /// [shutdown].
  Future<void> flushShutdown(
      {Duration maxWait = const Duration(seconds: 3)}) async {
    await _waitForIdle(maxWait);
    shutdown();
  }
}
