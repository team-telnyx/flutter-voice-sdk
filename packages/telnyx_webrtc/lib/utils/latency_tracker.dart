import 'dart:async';

import 'package:telnyx_webrtc/model/latency_metrics.dart';
import 'package:telnyx_webrtc/utils/logging/global_logger.dart';

/// Tracks and calculates latency metrics for WebRTC call establishment.
///
/// This class provides detailed timing information for:
/// - Registration latency: Time from login to CLIENT_READY
/// - Inbound call latency: Time from acceptCall() to first RTP packet
/// - Outbound call latency: Time from newInvite() to first RTP packet
class LatencyTracker {
  /// Instance-scoped typed host measurements for the shared reporting owner.
  void Function(String callId, String milestone, int elapsedMs)?
      onCallMilestone;

  // Milestone names for registration
  static const String milestoneLoginInitiated = 'login_initiated';
  static const String milestoneSocketConnected = 'socket_connected';
  static const String milestoneLoginSent = 'login_sent';
  static const String milestoneClientReady = 'client_ready';

  // Milestone names for calls
  static const String milestoneCallInitiated = 'call_initiated';
  static const String milestonePeerCreated = 'peer_connection_created';
  static const String milestonePeerSetupComplete = 'peer_setup_complete';
  static const String milestoneMediaDevicesAcquired = 'media_devices_acquired';
  static const String milestoneSdpNegotiationStarted =
      'sdp_negotiation_started';
  static const String milestoneLocalSdpCreated = 'local_sdp_created';
  static const String milestoneLocalSdpSet = 'local_sdp_set';
  static const String milestoneInviteSent = 'invite_sent';
  static const String milestoneAnswerSent = 'answer_sent';
  static const String milestoneRemoteSdpReceived = 'remote_sdp_received';
  static const String milestoneRemoteSdpSet = 'remote_sdp_set';

  // Inbound call specific milestones
  static const String milestoneInviteReceived = 'invite_received';
  static const String milestoneAnswerInitiated = 'answer_initiated';

  // Outbound call specific milestones
  static const String milestoneRemoteRinging = 'remote_side_ringing';
  static const String milestoneCallAnsweredByRemote = 'call_answered_by_remote';

  // ICE gathering milestones
  static const String milestoneIceGatheringStarted = 'ice_gathering_started';
  static const String milestoneFirstIceCandidate = 'first_ice_candidate';
  static const String milestoneFirstSrflxRelayCandidate =
      'first_srflx_relay_candidate';
  static const String milestoneIceGatheringComplete = 'ice_gathering_complete';

  // ICE connection milestones
  static const String milestoneIceChecking = 'ice_checking';
  static const String milestoneIceConnected = 'ice_connected';
  static const String milestoneIceCompleted = 'ice_completed';

  // DTLS milestones
  static const String milestoneDtlsConnecting = 'dtls_connecting';
  static const String milestoneDtlsConnected = 'dtls_connected';

  // Peer connection milestones
  static const String milestonePeerConnected = 'peer_connected';
  static const String milestonePeerConnecting = 'peer_connecting';
  static const String milestoneFirstRtpSent = 'first_rtp_sent';
  static const String milestoneFirstRtpReceived = 'first_rtp_received';
  static const String milestoneMediaActive = 'media_active';
  static const String milestoneCallActive = 'call_active';

  // ===== Registration Tracking =====
  int _registrationStartTime = 0;
  final Map<String, int> _registrationMilestones = {};
  bool _isTrackingRegistration = false;

  /// Whether registration tracking is currently in progress.
  bool get isTrackingRegistration => _isTrackingRegistration;

  // ===== Per-Call Tracking =====
  final Map<String, _CallTrackingState> _callTrackers = {};

  /// Call start times of completed calls, retained so direct V2 binding
  /// marks keep the LatencyTracker call-start origin.
  final Map<String, int> _completedCallStarts = {};

  // ===== Listeners =====
  LatencyMetricsCallback? _latencyMetricsListener;
  bool _disposed = false;

  final StreamController<LatencyMetrics> _latencyMetricsController =
      StreamController<LatencyMetrics>.broadcast();

  /// Stream of latency metrics updates.
  Stream<LatencyMetrics> get latencyMetricsStream =>
      _latencyMetricsController.stream;

  /// Sets the callback for latency metrics updates.
  void setLatencyMetricsListener(LatencyMetricsCallback? listener) {
    if (_disposed) return;

    _latencyMetricsListener = listener;
  }

  // ===== Registration Tracking =====

  /// Starts tracking registration latency.
  /// Call this when login/connect is initiated.
  void startRegistrationTracking() {
    _registrationStartTime = DateTime.now().millisecondsSinceEpoch;
    _registrationMilestones.clear();
    _isTrackingRegistration = true;
    markRegistrationMilestone(milestoneLoginInitiated);
  }

  /// Records a milestone during registration.
  void markRegistrationMilestone(String milestone) {
    if (!_isTrackingRegistration) return;
    final elapsed =
        DateTime.now().millisecondsSinceEpoch - _registrationStartTime;
    _registrationMilestones[milestone] = elapsed;
  }

  /// Completes registration tracking and emits metrics.
  /// Call this when CLIENT_READY is received.
  void completeRegistrationTracking() {
    if (!_isTrackingRegistration) return;

    markRegistrationMilestone(milestoneClientReady);
    _isTrackingRegistration = false;

    final registrationLatency =
        DateTime.now().millisecondsSinceEpoch - _registrationStartTime;

    final metrics = LatencyMetrics(
      registrationLatencyMs: registrationLatency,
      milestones: Map.unmodifiable(_registrationMilestones),
    );

    _emitMetrics(metrics);
    GlobalLogger().i('Registration completed in ${registrationLatency}ms');
    GlobalLogger().d(metrics.toString());
  }

  // ===== Call Tracking =====

  /// Starts tracking latency for a new call.
  /// [callId] The unique identifier for the call.
  /// [isOutbound] True for outbound calls, false for inbound.
  /// [useTrickleIce] True when trickle ICE is enabled for this call.
  void startCallTracking(
    String callId, {
    bool isOutbound = false,
    bool useTrickleIce = true,
  }) {
    _callTrackers[callId] = _CallTrackingState(
      startTime: DateTime.now().millisecondsSinceEpoch,
      isOutbound: isOutbound,
      iceMode: useTrickleIce ? 'trickle' : 'standard',
    );
    markCallMilestone(callId, milestoneCallInitiated);
  }

  /// Records a milestone for a specific call.
  void markCallMilestone(String callId, String milestone) {
    final state = _callTrackers[callId];
    if (state == null) return;
    final elapsed = DateTime.now().millisecondsSinceEpoch - state.startTime;
    state.milestones[milestone] = elapsed;
    try {
      onCallMilestone?.call(callId, milestone, elapsed);
    } catch (_) {}
  }

  /// Marks when the first RTP packet is sent or received.
  void markFirstRtp(String callId, {bool isSent = false}) {
    final milestone =
        isSent ? milestoneFirstRtpSent : milestoneFirstRtpReceived;
    markCallMilestone(callId, milestone);
  }

  /// Milliseconds elapsed since the call's tracking started, or null when the
  /// call was never tracked. Call start times of already-completed calls stay
  /// observable so marks recorded directly on the V2 report binding after
  /// [completeCallTracking] keep the same call-start origin.
  int? elapsedSinceCallStart(String callId) {
    final state = _callTrackers[callId];
    if (state != null) {
      return DateTime.now().millisecondsSinceEpoch - state.startTime;
    }
    final completedStart = _completedCallStarts[callId];
    if (completedStart == null) return null;
    return DateTime.now().millisecondsSinceEpoch - completedStart;
  }

  /// Marks when an inbound call invite is received.
  /// Call this when the invite arrives, before user answers.
  void markInviteReceived(String callId) {
    markCallMilestone(callId, milestoneInviteReceived);
  }

  /// Marks when the user initiates answering an inbound call.
  /// Call this at the start of acceptCall().
  void markAnswerInitiated(String callId) {
    markCallMilestone(callId, milestoneAnswerInitiated);
  }

  /// Marks when the remote side starts ringing (outbound calls).
  /// Call this when SIP 180 Ringing or equivalent is received.
  void markRemoteRinging(String callId) {
    markCallMilestone(callId, milestoneRemoteRinging);
  }

  /// Marks when the remote side answers the call (outbound calls).
  /// Call this when SIP 200 OK or equivalent is received.
  void markCallAnsweredByRemote(String callId) {
    markCallMilestone(callId, milestoneCallAnsweredByRemote);
  }

  /// Marks when the first server-reflexive or relay ICE candidate is found.
  void markFirstSrflxRelayCandidate(String callId, String candidateType) {
    final state = _callTrackers[callId];
    if (state == null) return;
    // Only mark if not already marked
    if (!state.milestones.containsKey(milestoneFirstSrflxRelayCandidate)) {
      if (candidateType == 'srflx' || candidateType == 'relay') {
        markCallMilestone(callId, milestoneFirstSrflxRelayCandidate);
      }
    }
  }

  /// Marks when media devices (microphone/camera) are acquired.
  void markMediaDevicesAcquired(String callId) {
    markCallMilestone(callId, milestoneMediaDevicesAcquired);
  }

  /// Marks when SDP negotiation starts (createOffer/createAnswer).
  void markSdpNegotiationStarted(String callId) {
    markCallMilestone(callId, milestoneSdpNegotiationStarted);
  }

  /// Marks when peer setup is complete.
  void markPeerSetupComplete(String callId) {
    markCallMilestone(callId, milestonePeerSetupComplete);
  }

  /// Completes call tracking and emits the final metrics.
  /// Call this when the call reaches ACTIVE state.
  /// Returns generated CallTimings log entries before removing tracking state.
  List<Map<String, dynamic>> completeCallTracking(String callId) {
    final state = _callTrackers[callId];
    if (state == null) return [];

    markCallMilestone(callId, milestoneCallActive);
    final timingsLogs = generateCallTimingsLogs(callId);

    final milestones = Map<String, int>.unmodifiable(state.milestones);
    final totalTime = DateTime.now().millisecondsSinceEpoch - state.startTime;

    // Calculate derived metrics
    final iceGatheringLatency = _calculateIceGatheringLatency(milestones);
    final signalingLatency = _calculateSignalingLatency(
      milestones,
      state.isOutbound,
    );
    final mediaEstablishmentLatency = _calculateMediaEstablishmentLatency(
      milestones,
    );
    final timeToFirstRtp = _calculateTimeToFirstRtp(milestones);

    final metrics = LatencyMetrics(
      callId: callId,
      isOutbound: state.isOutbound,
      callSetupLatencyMs: totalTime,
      timeToFirstRtpMs: timeToFirstRtp,
      iceGatheringLatencyMs: iceGatheringLatency,
      signalingLatencyMs: signalingLatency,
      mediaEstablishmentLatencyMs: mediaEstablishmentLatency,
      milestones: milestones,
    );

    _emitMetrics(metrics);
    GlobalLogger().i('Call $callId completed in ${totalTime}ms');
    GlobalLogger().d(metrics.toString());

    // Retain the call's start time so direct V2 binding marks recorded after
    // completion keep the LatencyTracker call-start origin.
    while (_completedCallStarts.length >= 32) {
      _completedCallStarts.remove(_completedCallStarts.keys.first);
    }
    _completedCallStarts[callId] = state.startTime;

    // Clean up
    _callTrackers.remove(callId);
    return timingsLogs;
  }

  /// Cancels tracking for a call (e.g., if call fails).
  void cancelCallTracking(String callId) {
    _callTrackers.remove(callId);
  }

  /// Gets current metrics snapshot for a call in progress.
  LatencyMetrics? getCurrentCallMetrics(String callId) {
    final state = _callTrackers[callId];
    if (state == null) return null;
    final milestones = Map<String, int>.unmodifiable(state.milestones);
    final currentTime = DateTime.now().millisecondsSinceEpoch - state.startTime;

    return LatencyMetrics(
      callId: callId,
      isOutbound: state.isOutbound,
      callSetupLatencyMs: currentTime,
      milestones: milestones,
    );
  }

  /// Calculates the answer delay for inbound calls.
  /// This is the time from invite received to user answering.
  int? calculateAnswerDelay(String callId) {
    final state = _callTrackers[callId];
    if (state == null) return null;
    final inviteReceived = state.milestones[milestoneInviteReceived];
    final answerInitiated = state.milestones[milestoneAnswerInitiated];
    if (inviteReceived == null || answerInitiated == null) return null;
    return answerInitiated - inviteReceived;
  }

  /// Calculates the time for remote side to answer (outbound calls).
  /// This is from invite sent to call answered.
  int? calculateRemoteAnswerTime(String callId) {
    final state = _callTrackers[callId];
    if (state == null) return null;
    final inviteSent = state.milestones[milestoneInviteSent];
    final callAnswered = state.milestones[milestoneCallAnsweredByRemote];
    if (inviteSent == null || callAnswered == null) return null;
    return callAnswered - inviteSent;
  }

  /// Clears all tracking state.
  void reset() {
    _registrationStartTime = 0;
    _registrationMilestones.clear();
    _isTrackingRegistration = false;
    _callTrackers.clear();
    _completedCallStarts.clear();
  }

  // ===== CallTimings Log Generation =====

  // Column widths must match the JS SDK format so the call-report-stats
  // portal can parse data rows with its regex:
  //   ~r/^(?<step>.+?)\s{2,}(?<delta>[\d.]+ms|-)\s+(?<from>[\d.]+)ms\s*$/
  // The key requirement is at least 2 spaces between columns.
  static const int _stepColumnWidth = 40;
  static const int _deltaColumnWidth = 10;

  /// Step name mapping for outbound calls.
  static const Map<String, String> _outboundStepMapping = {
    milestoneCallInitiated: 'Call Start',
    milestonePeerCreated: 'Peer object created',
    milestonePeerSetupComplete: 'Peer setup complete',
    milestoneMediaDevicesAcquired: 'Media devices acquired',
    milestoneSdpNegotiationStarted: 'SDP negotiation started',
    milestoneLocalSdpCreated: 'Local SDP created',
    milestoneLocalSdpSet: 'Local SDP set',
    milestoneInviteSent: 'INVITE sent',
    milestoneRemoteRinging: 'Remote ringing',
    milestoneCallAnsweredByRemote: 'Remote answered',
    milestoneRemoteSdpReceived: 'Remote SDP received',
    milestoneRemoteSdpSet: 'Remote SDP set',
    milestoneIceGatheringStarted: 'ICE gathering started',
    milestoneFirstIceCandidate: 'First ICE candidate',
    milestoneFirstSrflxRelayCandidate: 'First srflx/relay candidate',
    milestoneIceGatheringComplete: 'ICE gathering complete',
    milestoneIceChecking: 'ICE checking',
    milestoneIceConnected: 'ICE connected',
    milestoneDtlsConnecting: 'DTLS connecting',
    milestoneDtlsConnected: 'DTLS connected',
    milestonePeerConnected: 'Peer connected',
    milestoneFirstRtpSent: 'First RTP sent',
    milestoneFirstRtpReceived: 'First RTP received',
    milestoneMediaActive: 'Media active',
    milestoneCallActive: 'Call is active',
  };

  /// Step name mapping for inbound calls.
  static const Map<String, String> _inboundStepMapping = {
    milestoneCallInitiated: 'Call Start',
    milestoneInviteReceived: 'Invite received',
    milestoneAnswerInitiated: 'Answer initiated',
    milestonePeerCreated: 'Peer object created',
    milestonePeerSetupComplete: 'Peer setup complete',
    milestoneMediaDevicesAcquired: 'Media devices acquired',
    milestoneSdpNegotiationStarted: 'SDP negotiation started',
    milestoneLocalSdpCreated: 'Local SDP created',
    milestoneLocalSdpSet: 'Local SDP set',
    milestoneAnswerSent: 'ANSWER sent',
    milestoneRemoteSdpReceived: 'Remote SDP received',
    milestoneRemoteSdpSet: 'Remote SDP set',
    milestoneIceGatheringStarted: 'ICE gathering started',
    milestoneFirstIceCandidate: 'First ICE candidate',
    milestoneFirstSrflxRelayCandidate: 'First srflx/relay candidate',
    milestoneIceGatheringComplete: 'ICE gathering complete',
    milestoneIceChecking: 'ICE checking',
    milestoneIceConnected: 'ICE connected',
    milestoneDtlsConnecting: 'DTLS connecting',
    milestoneDtlsConnected: 'DTLS connected',
    milestonePeerConnected: 'Peer connected',
    milestoneFirstRtpSent: 'First RTP sent',
    milestoneFirstRtpReceived: 'First RTP received',
    milestoneMediaActive: 'Media active',
    milestoneCallActive: 'Call is active',
  };

  /// Generates CallTimings log entries for a call based on tracked milestones.
  /// The output format matches the JS SDK's CallTimings log format:
  ///   [CallTimings][direction][mode] <step> <delta_ms> <from_start_ms>
  ///
  /// Returns a list of maps with 'level', 'message', and 'timestamp' keys,
  /// compatible with CallReportLogCollector.addLog().
  List<Map<String, dynamic>> generateCallTimingsLogs(String callId) {
    final state = _callTrackers[callId];
    final milestones = state?.milestones;
    if (milestones == null || milestones.isEmpty) {
      return [];
    }

    final direction = state!.isOutbound ? 'outbound' : 'inbound';
    final mode = state.iceMode;
    final prefix = '[CallTimings][$direction][$mode]';

    final stepMapping =
        state.isOutbound ? _outboundStepMapping : _inboundStepMapping;
    final entries = <Map<String, dynamic>>[];
    final timestamp = DateTime.now().toUtc().toIso8601String();

    // Header entries
    entries.add({
      'level': 'info',
      'message': '$prefix Call establishment timing breakdown:',
      'timestamp': timestamp,
    });
    entries.add({
      'level': 'info',
      'message':
          '$prefix ${_padRight('Step', _stepColumnWidth)}${_padLeft('Delta', _deltaColumnWidth)}    From Start',
      'timestamp': timestamp,
    });
    entries.add({
      'level': 'info',
      'message':
          '$prefix --------------------------------------------------------------------------',
      'timestamp': timestamp,
    });

    // Step entries — sorted by actual chronological order to avoid negative deltas.
    final recordedSteps = <_TimedStep>[];
    for (final entry in stepMapping.entries) {
      final fromStartMs = milestones[entry.key];
      if (fromStartMs != null) {
        recordedSteps.add(_TimedStep(entry.value, fromStartMs));
      }
    }
    recordedSteps.sort((a, b) => a.fromStartMs.compareTo(b.fromStartMs));

    int? previousMs;
    for (final step in recordedSteps) {
      final deltaMs = previousMs != null ? step.fromStartMs - previousMs : null;
      previousMs = step.fromStartMs;

      final stepPadded = _padRight(step.stepName, _stepColumnWidth);
      final message = deltaMs == null
          ? '$prefix $stepPadded${_padLeft('-', _deltaColumnWidth)}        ${(step.fromStartMs.toDouble()).toStringAsFixed(2)}ms'
          : '$prefix $stepPadded${_padLeft('${deltaMs.toDouble().toStringAsFixed(2)}ms', _deltaColumnWidth)}        ${(step.fromStartMs.toDouble()).toStringAsFixed(2)}ms';

      entries.add({
        'level': 'info',
        'message': message,
        'timestamp': timestamp,
      });
    }

    // Footer
    entries.add({
      'level': 'info',
      'message':
          '$prefix --------------------------------------------------------------------------',
      'timestamp': timestamp,
    });

    return entries;
  }

  /// Right-pads a string to [width] characters.
  static String _padRight(String s, int width) =>
      s.length >= width ? s : s + ' ' * (width - s.length);

  /// Left-pads a string to [width] characters.
  static String _padLeft(String s, int width) =>
      s.length >= width ? s : ' ' * (width - s.length) + s;

  /// Disposes resources.
  void dispose() {
    if (_disposed) return;

    _disposed = true;
    _latencyMetricsListener = null;
    reset();
    _latencyMetricsController.close();
  }

  // ===== Private Helpers =====

  void _emitMetrics(LatencyMetrics metrics) {
    if (_disposed) return;

    _latencyMetricsListener?.call(metrics);
    if (!_latencyMetricsController.isClosed) {
      _latencyMetricsController.add(metrics);
    }
  }

  int? _calculateIceGatheringLatency(Map<String, int> milestones) {
    final start = milestones[milestoneFirstIceCandidate];
    if (start == null) return null;
    final end = milestones[milestoneIceGatheringComplete] ??
        milestones[milestoneIceConnected];
    if (end == null) return null;
    return end - start;
  }

  int? _calculateSignalingLatency(
    Map<String, int> milestones,
    bool isOutbound,
  ) {
    if (isOutbound) {
      final start = milestones[milestoneInviteSent];
      final end = milestones[milestoneRemoteSdpReceived];
      if (start == null || end == null) return null;
      return end - start;
    } else {
      final start = milestones[milestoneCallInitiated];
      final end = milestones[milestoneAnswerSent];
      if (start == null || end == null) return null;
      return end - start;
    }
  }

  int? _calculateMediaEstablishmentLatency(Map<String, int> milestones) {
    final start =
        milestones[milestoneIceConnected] ?? milestones[milestonePeerConnected];
    if (start == null) return null;
    final end = milestones[milestoneFirstRtpReceived] ??
        milestones[milestoneFirstRtpSent] ??
        milestones[milestoneMediaActive];
    if (end == null) return null;
    return end > start ? end - start : null;
  }

  int? _calculateTimeToFirstRtp(Map<String, int> milestones) {
    return milestones[milestoneFirstRtpReceived] ??
        milestones[milestoneFirstRtpSent];
  }
}

/// Internal state for per-call tracking.
class _CallTrackingState {
  final int startTime;
  final bool isOutbound;
  final String iceMode;
  final Map<String, int> milestones = {};

  _CallTrackingState({
    required this.startTime,
    required this.isOutbound,
    required this.iceMode,
  });
}

/// Internal helper for sorting steps chronologically.
class _TimedStep {
  final String stepName;
  final int fromStartMs;

  _TimedStep(this.stepName, this.fromStartMs);
}
