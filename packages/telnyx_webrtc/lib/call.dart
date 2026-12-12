import 'dart:async';
import 'dart:convert';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

import 'package:flutter/foundation.dart';
import 'package:telnyx_webrtc/model/audio_codec.dart';
import 'package:telnyx_webrtc/model/call_quality_metrics.dart';
import 'package:telnyx_webrtc/model/jsonrpc.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';

import 'package:telnyx_webrtc/model/socket_method.dart';
import 'package:telnyx_webrtc/model/verto/receive/received_message_body.dart';
import 'package:telnyx_webrtc/model/verto/send/send_bye_message_body.dart';
import 'package:telnyx_webrtc/model/verto/send/info_dtmf_message_body.dart';
import 'package:telnyx_webrtc/model/verto/send/invite_answer_message_body.dart';
import 'package:telnyx_webrtc/model/verto/send/modify_message_body.dart';
import 'package:telnyx_webrtc/model/verto/send/conversation_message.dart';
import 'package:telnyx_webrtc/peer/peer.dart'
    if (dart.library.html) 'package:telnyx_webrtc/peer/web/peer.dart';
import 'package:telnyx_webrtc/src/recovery/call_recovery_binding.dart';
import 'package:telnyx_webrtc/src/recovery/call_recovery_monitor.dart';
import 'package:telnyx_webrtc/tx_socket.dart'
    if (dart.library.js) 'package:telnyx_webrtc/tx_socket_web.dart';
import 'package:telnyx_webrtc/utils/logging/global_logger.dart';
import 'package:uuid/uuid.dart';
import 'package:just_audio/just_audio.dart';

import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/model/call_termination_reason.dart';
import 'package:telnyx_webrtc/model/gateway_state.dart';
import 'package:telnyx_webrtc/model/telnyx_message.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error_codes.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error_factory.dart';

/// Callback for call state changes
typedef CallStateCallback = void Function(CallState state);

/// Callback for call quality metrics updates
typedef CallQualityChangeCallback = void Function(CallQualityMetrics metrics);

/// **CallHandler - Single Source of Truth for Call State Management**
///
/// The CallHandler class serves as the centralized state management system for all call state changes
/// within the Telnyx WebRTC SDK. It ensures consistent state transitions and guarantees that state
/// change callbacks are always triggered when the call state is modified.
///
/// **Key Responsibilities:**
/// - Maintains the authoritative call state for each Call instance
/// - Ensures all state changes trigger the registered callback
/// - Provides a consistent interface for state management across the SDK
///
/// **Usage Pattern:**
/// Instead of directly modifying `call.callState`, use `callHandler.changeState(newState)` to ensure
/// proper state management and callback execution.
///
/// **Access Points Throughout SDK:**
/// - `call.dart`: Used in `endCall()`, `onHoldUnholdPressed()` methods
/// - `telnyx_client.dart`: Used for new calls, connections, and call termination
/// - `peer/peer.dart`: Used when WebRTC connection becomes active
///
/// **Example:**
/// ```dart
/// // Correct way to change call state
/// callHandler.changeState(CallState.active);
///
/// // This ensures both the state is updated AND the callback is triggered
/// ```
class CallHandler {
  /// Callback function that gets invoked whenever the call state changes
  late CallStateCallback onCallStateChanged;

  /// Reference to the associated Call instance whose state this handler manages
  late Call? call;

  /// Creates a new CallHandler instance
  ///
  /// @param onCallStateChanged - The callback to invoke when state changes
  /// @param call - The Call instance this handler will manage
  CallHandler(this.onCallStateChanged, this.call);

  /// **Primary State Change Method - Use This Instead of Direct Assignment**
  ///
  /// This method is the single source of truth for all call state changes.
  /// It updates the call's state and ensures the callback is triggered.
  ///
  /// @param state - The new CallState to transition to
  ///
  void changeState(CallState state) {
    final reportingCall = call;
    final reportingId = reportingCall?.callId;
    if (reportingCall != null && reportingId != null) {
      if (state == CallState.active &&
          reportingCall.callReportV2Binding?.acceptingState == true)
        reportingCall._v2Answered = true;
      // DROPPED/RECONNECTING are recoverable states, not terminal ones: the
      // call only ends when recovery gives up at the reconnection timeout.
      if (state == CallState.done || state == CallState.error) {
        reportingCall.callReportV2Binding?.state(state);
        unawaited(reportingCall._finishV2(reportingId, state));
      } else {
        reportingCall.callReportV2Binding?.state(state);
      }
    }
    if (state == CallState.dropped || state == CallState.reconnecting) {
      reportingCall?._v2Recovering = true;
    } else if (state == CallState.active) {
      reportingCall?._v2Recovering = false;
    }
    call?.callState = state;
    call?._syncRecoveryWithState(state);
    onCallStateChanged(state);

    // Post call report when call ends (regardless of who initiated the BYE)
    // Also post on dropped state (network loss) — matches iOS behaviour
    // Use unawaited - don't block state change on stats/network operations
    if (state == CallState.done || state == CallState.dropped) {
      call?._disposeAudio();
      unawaited(call?._stopStatsAndPostReport());
    }
  }
}

/// The Call class which is used for call related methods such as hold/mute or
/// creating invitations, declining calls, etc.
class Call {
  bool _v2Answered = false;
  bool _v2Recovering = false;
  bool _v2RecoveryExhausted = false;

  /// E5: the call is ended by the SDK after a failed media setup (JS
  /// `hangup({initiator: 'sdk:media-error'})`).
  bool _v2MediaError = false;
  String _v2EndReason = 'unknown';
  CallTerminationReason? _v2TerminationReason;
  Future<void>? _v2EndFuture;

  /// Internal SDK fact: an actual signaling BYE was received for this call.
  /// The optional [termination] cause/code lets the V2 `call_ended` fact
  /// classify the end reason like the remote hangup cause (busy, no_answer,
  /// rejected) instead of collapsing every remote end to `remote_hangup`.
  void markRemoteHangupForReporting([CallTerminationReason? termination]) {
    _v2EndReason = 'remote_hangup';
    _v2TerminationReason = termination;
  }

  /// Internal SDK fact: recovery gave up on this call (the reconnection
  /// timeout expired or reconnection is disabled after a network loss). The
  /// V2 `call_ended` then classifies as `network_lost` with the
  /// RECOVERY_ON_TIMER_EXPIRE cause and the `sdk:reconnection-timeout`
  /// initiator, like the Android FIX4 capture.
  void markRecoveryExhaustedForReporting() {
    _v2RecoveryExhausted = true;
  }

  /// Internal SDK fact: per-call recovery gave up (the reconnect/reattach
  /// fallback failed) and the call is torn down in the recoverable DROPPED
  /// state, which no longer ends the V2 report on its own (B4). The report
  /// ends here like the reconnection-timeout give-up: `network_lost` with the
  /// RECOVERY_ON_TIMER_EXPIRE/102 cause and the `sdk:reconnection-timeout`
  /// initiator.
  void finishReportingAfterRecoveryGaveUp() {
    final id = callId;
    if (id == null) return;
    _v2RecoveryExhausted = true;
    unawaited(_finishV2(id, CallState.dropped));
  }

  /// Ends the call locally after a failed media setup (E5): the coded V2
  /// `error` fact has already been emitted by the caller, so this only moves
  /// the call to its terminal [CallState.error] state — which emits the V2
  /// `call_ended` fact with end reason `failed` (answered false: the call
  /// never reached signaling) — and cleans the local resources up so the call
  /// does not dangle. Never sends a BYE: the invite was never accepted (or
  /// never sent), so there is no session to end remotely.
  void failLocallyForMediaSetupError() {
    if (callState.isDone ||
        callState.isDropped ||
        callState == CallState.error) {
      return;
    }
    try {
      peerConnection?.closeSession();
    } catch (_) {
      /* A failing peer disposal must not block the teardown. */
    }
    stopAudio();
    _v2MediaError = true;
    callHandler.changeState(CallState.error);
    callEnded();
    if (callId != null) {
      _txClient.calls.remove(callId!);
      _txClient.onCallStateChangedToActive(callId);
      _txClient.latencyTracker.cancelCallTracking(callId!);
      _txClient.callManager.endCurrentAndUnholdLast(callId!);
    }
  }

  Future<void> _finishV2(String id, CallState terminal) =>
      _v2EndFuture ??= () async {
        final binding = callReportV2Binding;
        if (binding == null) return;
        // The JS `destroy` state closes the call_state sequence before the
        // terminal fact; it must precede the ending capture below.
        if (!binding.destroy()) return;
        if (!binding.beginEnd()) return;
        final lastState = callState;
        final timestamp = DateTime.now().toUtc().toIso8601String();
        final durationMs = peerConnection?.existingCallDurationMs ?? 0;
        final answered = _v2Answered;
        // A recovering call (network loss mid-call) is not a terminal event:
        // the call reports `network_lost` only when recovery gives up — or,
        // like the JS SDK, when it ends while still recovering.
        final exhausted = _v2RecoveryExhausted;
        final recovering = _v2Recovering || terminal == CallState.dropped;
        final reason = recovering || exhausted || terminal == CallState.dropped
            ? 'network_lost'
            : terminal == CallState.error
                ? 'failed'
                : _v2EndReason;
        // E5: a media failure ends like JS `hangup({initiator:
        // 'sdk:media-error'})` with the JS state-dependent default cause:
        // USER_BUSY/17 before answer, NORMAL_CLEARING/16 after.
        final mediaError = _v2MediaError && reason == 'failed';
        final termination = exhausted
            ? const CallTerminationReason(
                cause: 'RECOVERY_ON_TIMER_EXPIRE',
                causeCode: 102,
              )
            : mediaError
                ? (answered
                    ? const CallTerminationReason(
                        cause: 'NORMAL_CLEARING',
                        causeCode: 16,
                      )
                    : const CallTerminationReason(
                        cause: 'USER_BUSY',
                        causeCode: 17,
                      ))
                : _v2TerminationReason;
        // JS-vocabulary hangup initiator: null means the SDK lost the session.
        final initiator = switch (reason) {
          // JS `hangup()` default initiator (BaseCall.hangup).
          'local_hangup' => 'app:call.hangup',
          'remote_hangup' => 'remote:telnyx_rtc.bye',
          'failed' => mediaError ? 'sdk:media-error' : 'sdk:error',
          _ => exhausted ? 'sdk:reconnection-timeout' : null,
        };
        try {
          await peerConnection?.captureFinalV2Stats(id);
        } catch (_) {
          /* A failed final stats read must still release the native call. */
        }
        binding.ended(
          reason: reason,
          lastState: lastState,
          lastStateWire: binding.lastNonTerminalWireStateName,
          answered: answered,
          durationMs: durationMs,
          termination: termination,
          initiator: initiator,
          timestamp: timestamp,
          extra: {
            'final_stats': peerConnection?.v2FinalStatsAttempted ?? false,
            'stats_failures': peerConnection?.v2StatsFailures ?? 0,
          },
        );
      }();

  /// Creates a call instance.
  Call(
    this.txSocket,
    this._txClient,
    this.sessid,
    this.ringToneFile,
    this.ringBackFile,
    this.callHandler,
    this.callEnded,
    this.debug, {
    AudioService? audioService,
  }) : _audioService = audioService;

  /// **CallHandler Instance - Single Source of Truth for State Management**
  ///
  /// This is the authoritative state manager for this Call instance. All call state changes
  /// MUST go through this handler to ensure proper state transitions and callback execution.
  ///
  /// **Usage:**
  /// - Use `callHandler.changeState(newState)` instead of direct `callState` assignment
  /// - Automatically triggers registered callbacks when state changes occur
  /// - Ensures consistent state management across the entire SDK
  ///
  /// **State Change Locations in this Class:**
  /// - `endCall()` method: Sets state to `CallState.done`
  /// - `onHoldUnholdPressed()` method: Toggles between `CallState.active` and `CallState.held`
  late CallHandler callHandler;

  /// **Current Call State - Managed by CallHandler**
  ///
  /// This property holds the current state of the call. While it can be read directly,
  /// it should NEVER be modified directly. All state changes must go through the
  /// `callHandler.changeState()` method to maintain consistency.
  ///
  /// **Important:**
  /// - READ ONLY in practice - do not assign directly
  /// - Modified only through `callHandler.changeState()`
  /// - Represents states like: newCall, ringing, connecting, active, held, done, etc.
  CallState callState = CallState.newCall;

  /// AudioService instance to handle audio playback (lazy initialized)
  AudioService get audioService => _audioService ??= AudioService();
  AudioService? _audioService;

  /// Whether this call has allocated audio playback resources.
  @visibleForTesting
  bool get hasAudioService => _audioService != null;

  /// Debug mode flag to enable call quality metrics
  final bool debug;

  /// Callback function that gets invoked when the call ends
  final Function callEnded;

  /// The TxSocket instance used for sending messages to the Telnyx WebRTC server
  final TxSocket txSocket;

  /// The TelnyxClient instance used for managing calls and connections
  final TelnyxClient _txClient;

  /// Session ID for the current call
  final String sessid;

  /// The file path for the ringback audio file (audio played when calling)
  final String ringBackFile;

  /// The file path for the ringtone audio file (audio played when receiving a call)
  final String ringToneFile;

  /// The unique identifier for the call, used to track the call session
  bool reportingTrickleIce = false;
  String? _callId;
  CallReportV2Call? callReportV2Binding;

  /// Call-start reporting facts for `call_started` (names only, never
  /// values). Populated by the SDK at the point the call id is assigned:
  /// the remote caller for inbound calls, or the local session identity for
  /// outbound ones.
  List<AudioCodec>? reportingPreferredCodecs;
  Map<String, String> reportingCustomHeaders = {};
  String? reportingCallerNumber;
  String? reportingCallerName;
  String? reportingDestinationNumber;
  bool reportingMutedMicOnStart = false;
  bool reportingDebug = false;

  String? get callId => _callId;
  set callId(String? value) {
    if (value == _callId) return;
    _callId = value;
    if (value == null) return;
    final outbound = sessionDestinationNumber.isNotEmpty;
    String? startedNumber(String? value) =>
        (value == null || value.isEmpty) ? null : value;
    String? startedName(String? value) =>
        (value == null || value.isEmpty) ? null : value;
    final headers = (outbound ? customHeaders : reportingCustomHeaders).keys;
    callReportV2Binding = _txClient.callReportV2Owner.beginCall(
      value,
      outbound: outbound,
      trickleIce: reportingTrickleIce,
      forceRelay: _txClient.getForceRelayCandidate(),
      iceServersCount: _txClient.reportingIceServersCount,
      customIceServers: _txClient.reportingCustomIceServers,
      callerNumber: startedNumber(
        outbound ? sessionCallerNumber : reportingCallerNumber,
      ),
      callerName: startedName(
        outbound ? sessionCallerName : reportingCallerName,
      ),
      destinationNumber: startedNumber(
        outbound ? sessionDestinationNumber : reportingDestinationNumber,
      ),
      preferredCodecs: reportingPreferredCodecs
          ?.map((codec) => codec.mimeType)
          .whereType<String>()
          .where((name) => name.isNotEmpty)
          .toList(),
      customHeaderNames: headers.where((name) => name.isNotEmpty).toList(),
      iceServers: _txClient.effectiveIceServers,
      rawCallOptions: _v2RawCallOptions(outbound, headers),
    );
  }

  /// The options object the app passed to `newInvite`/`acceptCall`, in the
  /// JS/native camelCase vocabulary, exactly as received: only the keys the
  /// app really set travel, and never credentials or tokens.
  Map<String, Object?> _v2RawCallOptions(
      bool outbound, Iterable<String> headers) {
    final options = <String, Object?>{
      if (sessionCallerName.isNotEmpty) 'callerName': sessionCallerName,
      if (sessionCallerNumber.isNotEmpty) 'callerNumber': sessionCallerNumber,
      if (outbound && sessionDestinationNumber.isNotEmpty)
        'destinationNumber': sessionDestinationNumber,
      if (sessionClientState.isNotEmpty) 'clientState': sessionClientState,
      if (headers.isNotEmpty)
        'customHeaders': [
          for (final name in headers)
            {
              'name': name,
              'value':
                  (outbound ? customHeaders : reportingCustomHeaders)[name],
            },
        ],
      'debug': reportingDebug,
      if (outbound) 'mutedMicOnStart': reportingMutedMicOnStart,
      'useTrickleIce': reportingTrickleIce,
    };
    final preferred = reportingPreferredCodecs
        ?.map((codec) => codec.mimeType)
        .whereType<String>()
        .where((name) => name.isNotEmpty)
        .toList();
    if (preferred != null && preferred.isNotEmpty) {
      options['preferredCodecs'] = preferred;
    }
    return options;
  }

  /// The call ID of a previous (pre-restart) call that this call was recovered
  /// from, used to correlate a restored call with the one that was persisted in
  /// the active-calls recovery marker (VSDK-418). Null for fresh calls.
  String? recoveredCallId;

  /// The Peer connection instance used for WebRTC communication
  Peer? peerConnection;

  /// Indicates whether the call is currently on hold
  bool onHold = false;

  /// Indicates whether the call is currently using speaker phone
  bool speakerPhone = false;

  /// Indicates whether this call is a reconnection (attach) or initial connection
  bool isReconnection = false;

  /// The caller's name for the current session
  String sessionCallerName = '';

  /// The caller's number for the current session
  String sessionCallerNumber = '';

  /// The destination number for the current session
  String sessionDestinationNumber = '';

  /// The client state for the current session, used to pass custom data
  String sessionClientState = '';

  /// Custom SIP headers to be sent with the call
  Map<String, String> customHeaders = {};

  /// The Telnyx Call Control ID for this call.
  ///
  /// This field is available for outbound flows (parked & bridged) and can be
  /// used to identify the call in the Telnyx Call Control API. It is populated
  /// when a `telnyx_rtc.answer` event is received with a `telnyx_call_control_id`
  /// in the params.
  ///
  /// Example usage:
  /// ```dart
  /// // Access the call control ID after the call is answered
  /// if (call.telnyxCallControlId != null) {
  ///   print('Call Control ID: ${call.telnyxCallControlId}');
  /// }
  /// ```
  String? telnyxCallControlId;

  /// Telnyx session identifier received from signaling.
  String? telnyxSessionId;

  /// Telnyx leg identifier received from signaling.
  String? telnyxLegId;

  /// Reports this call's signaling identifiers to the V2 report once known
  /// (never invented; the identifiers signaling actually provided).
  void reportV2Identifiers() {
    callReportV2Binding?.callIdentifiers(
      telnyxLegId: telnyxLegId,
      telnyxSessionId: telnyxSessionId,
    );
  }

  /// Reports the SIP Call-ID observed on a received telnyx_rtc.bye. Only the
  /// value the remote signaling actually sent travels (never invented); the
  /// Verto call UUID is not a SIP Call-ID.
  void reportV2SipCallIdFromBye(String? sipCallId) {
    if (sipCallId == null || sipCallId.trim().isEmpty) return;
    callReportV2Binding?.callIdentifiers(sipCallId: sipCallId);
  }

  /// Authoritative signaling datacenter retained across ATTACH recovery.
  String? resolvedDatacenter;

  /// Callback for call quality metrics updates.
  /// This will be called periodically with updated metrics when debug mode is enabled.
  ///
  /// Example usage:
  /// ```dart
  /// call.onCallQualityChange = (metrics) {
  ///   print('Call quality: ${metrics.quality}');
  ///   print('MOS: ${metrics.mos}');
  ///   print('Jitter: ${metrics.jitter * 1000} ms');
  ///   print('RTT: ${metrics.rtt * 1000} ms');
  /// };
  /// ```
  CallQualityChangeCallback? onCallQualityChange;

  /// Creates an invitation to send to a [destinationNumber] or SIP Destination
  /// using the provided [callerName], [callerNumber] and a [clientState]
  ///
  /// @param callerName The name of the caller
  /// @param callerNumber The number of the caller
  /// @param destinationNumber The number to call
  /// @param clientState Custom client state to pass with the call
  /// @param customHeaders Optional custom SIP headers
  /// @param preferredCodecs Optional list of preferred audio codecs in order of preference
  /// @param debug Whether to enable call quality metrics (default: false)
  void newInvite(
    String callerName,
    String callerNumber,
    String destinationNumber,
    String clientState, {
    Map<String, String> customHeaders = const {},
    List<AudioCodec>? preferredCodecs,
    bool debug = false,
  }) {
    // Store the session information for later use
    sessionCallerName = callerName;
    sessionCallerNumber = callerNumber;
    sessionDestinationNumber = destinationNumber;
    sessionClientState = clientState;
    this.customHeaders = Map.from(customHeaders);

    _txClient.newInvite(
      callerName,
      callerNumber,
      destinationNumber,
      clientState,
      customHeaders: customHeaders,
      preferredCodecs: preferredCodecs,
      debug: debug,
    );
  }

  /// Handles the remote session received from the peer connection.
  void onRemoteSessionReceived(String? sdp) {
    if (sdp != null) {
      peerConnection?.remoteSessionReceived(sdp);
    } else {
      // Invalid params — SDP was required but missing.
      final err = ArgumentError.notNull('sdp');
      GlobalLogger(
        onReport: _txClient.callReportV2Owner.consoleLog,
      ).e('Call :: onRemoteSessionReceived called with null SDP');
      _txClient.emitTelnyxError(
        createTelnyxError(
          TelnyxErrorCodes.invalidCallParameters,
          originalError: err,
          message: 'Remote SDP was null when answering a call',
        ),
        callId: callId,
      );
    }
  }

  /// Accepts the incoming call specified via the [invite] parameter, sending
  /// your local specified [callerName], [callerNumber] and [clientState]
  ///
  /// @param invite The incoming invite parameters
  /// @param callerName The name of the caller
  /// @param callerNumber The number of the caller
  /// @param clientState Custom client state to pass with the call
  /// @param isAttach Whether this is an attach operation
  /// @param customHeaders Optional custom SIP headers
  /// @param debug Whether to enable call quality metrics (default: false)
  /// @param useTrickleIce Whether to use trickle ICE for faster call setup (default: false)
  Call acceptCall(
    IncomingInviteParams invite,
    String callerName,
    String callerNumber,
    String clientState, {
    bool isAttach = false,
    Map<String, String> customHeaders = const {},
    bool debug = false,
    bool useTrickleIce = false,
    String? answeredDeviceToken,
    bool forceRelayCandidateForRecovery = false,
  }) {
    // Store the session information for later use
    sessionCallerName = callerName;
    sessionCallerNumber = callerNumber;
    sessionDestinationNumber = invite.callerIdNumber ?? '';
    sessionClientState = clientState;
    this.customHeaders = Map.from(customHeaders);
    telnyxSessionId ??= invite.telnyxSessionId;
    telnyxLegId ??= invite.telnyxLegId;

    // Track whether this is a reconnection scenario
    isReconnection = isAttach;

    return _txClient.acceptCall(
      invite,
      callerName,
      callerNumber,
      clientState,
      customHeaders: customHeaders,
      isAttach: isAttach,
      debug: debug,
      useTrickleIce: useTrickleIce,
      answeredDeviceToken: answeredDeviceToken,
      forceRelayCandidateForRecovery: forceRelayCandidateForRecovery,
    );
  }

  /// Attempts to end the call identified via the [callID]
  ///
  /// This method handles the complete call termination process and uses the CallHandler
  /// to ensure proper state management during call end.
  ///
  /// **State Management:**
  /// - Uses `callHandler.changeState(CallState.done)` as the single source of truth
  /// - Ensures state transition callbacks are triggered
  /// - Maintains consistency with the rest of the SDK
  /// Ends the call and reports the end request at the SDK boundary. When a
  /// decline was already reported for this gesture (rejected calls), set
  /// [reportSdkCallAction] to false so the same request is observed once.
  void endCall({bool reportSdkCallAction = true}) {
    _v2EndReason = 'local_hangup';
    if (reportSdkCallAction) {
      _txClient.callReportV2Owner.pushObservation(
        TelnyxV2Fact.callAction(
          action: 'end',
          observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
          interactionSource: TelnyxV2PushVocabulary.interactionSdkApi,
        ),
        call: callReportV2Binding,
      );
    }
    final uuid = const Uuid().v4();
    final byeDialogParams = ByeDialogParams(callId: callId);

    // Determine the appropriate cause code based on current call state
    final (causeCode, causeName) = switch (callState) {
      // When Active or Connecting, use NORMAL_CLEARING
      CallState.active => (
          CauseCode.NORMAL_CLEARING.value,
          CauseCode.NORMAL_CLEARING.name,
        ),
      CallState.connecting => (
          CauseCode.NORMAL_CLEARING.value,
          CauseCode.NORMAL_CLEARING.name,
        ),
      // When Ringing (i.e. Rejecting an incoming call), use USER_BUSY
      CallState.ringing => (
          CauseCode.USER_BUSY.value,
          CauseCode.USER_BUSY.name,
        ),
      // Default to NORMAL_CLEARING for other states
      _ => (CauseCode.NORMAL_CLEARING.value, CauseCode.NORMAL_CLEARING.name),
    };

    // The report carries the cause the BYE sends, like the JS `hangup()`
    // (NORMAL_CLEARING/16 after answer, USER_BUSY/17 when rejecting) and
    // native #903. A cause the SDK already recorded (remote BYE) is kept.
    _v2TerminationReason ??= CallTerminationReason(
      cause: causeName,
      causeCode: causeCode,
    );

    final byeParams = SendByeParams(
      cause: causeName,
      causeCode: causeCode,
      dialogParams: byeDialogParams,
      sessid: sessid,
    );

    final byeMessage = SendByeMessage(
      id: uuid,
      jsonrpc: JsonRPCConstant.jsonrpc,
      method: SocketMethod.bye,
      params: byeParams,
    );

    final String jsonByeMessage = jsonEncode(byeMessage);

    if (_txClient.gatewayState != GatewayState.reged &&
        _txClient.gatewayState != GatewayState.idle &&
        _txClient.gatewayState != GatewayState.attached) {
      GlobalLogger(
        onReport: _txClient.callReportV2Owner.consoleLog,
      ).d('Session end gateway not registered ${_txClient.gatewayState}');
      return;
    } else {
      GlobalLogger(
        onReport: _txClient.callReportV2Owner.consoleLog,
      ).d('Session end peer connection null');
    }

    try {
      txSocket.send(jsonByeMessage);
    } catch (e) {
      GlobalLogger(
        onReport: _txClient.callReportV2Owner.consoleLog,
      ).e('Call :: Failed to send BYE message: $e');
      _txClient.emitTelnyxError(
        createTelnyxError(TelnyxErrorCodes.byeSendFailed, originalError: e),
        callId: callId,
      );
    }
    if (peerConnection != null) {
      peerConnection?.closeSession();
    } else {
      GlobalLogger(
        onReport: _txClient.callReportV2Owner.consoleLog,
      ).d('Session end peer connection null');
    }
    stopAudio();
    callHandler.changeState(CallState.done);
    callEnded();

    // Cancel any reconnection timer for this call
    _txClient.onCallStateChangedToActive(callId);

    _txClient.calls.remove(callId);
    _txClient.discardCallRecoveryState(callId);

    // Cancel latency tracking for this call
    if (callId != null) {
      _txClient.latencyTracker.cancelCallTracking(callId!);
    }

    // Let CallManager handle multi-call cleanup (auto-unhold held calls).
    // This mirrors Android's EndCurrentAndUnholdLast.
    if (callId != null) {
      _txClient.callManager.endCurrentAndUnholdLast(callId!);
    }

    final message = TelnyxMessage(
      socketMethod: SocketMethod.bye,
      message: ReceivedMessage(method: 'telnyx_rtc.bye'),
    );
    _txClient.onSocketMessageReceived.call(message);
  }

  /// Stops stats collection and posts the call report to voice-sdk-proxy.
  /// Called automatically when call state transitions to DONE (via CallHandler).
  /// This handles both local hangup (endCall) and remote hangup (BYE received).
  Future<void> _stopStatsAndPostReport() async {
    if (peerConnection == null || callId == null) {
      return;
    }

    // Stop stats collection - await to ensure final stats are captured
    await peerConnection!.stopStats(callId!);

    // Determine direction based on whether we have a destination number
    // If sessionDestinationNumber is set, it's an outbound call
    // If sessionCallerNumber is set but not destination, it's likely inbound
    final direction =
        sessionDestinationNumber.isNotEmpty ? 'outbound' : 'inbound';

    // Post call report (don't block call cleanup on network issues)
    unawaited(
      peerConnection!
          .postCallReport(
        callId: callId!,
        direction: direction,
        destinationNumber: sessionDestinationNumber.isNotEmpty
            ? sessionDestinationNumber
            : null,
        callerNumber:
            sessionCallerNumber.isNotEmpty ? sessionCallerNumber : null,
        state: callState.toString().split('.').last,
        telnyxSessionId: telnyxSessionId,
        telnyxLegId: telnyxLegId,
      )
          .catchError((error) {
        GlobalLogger(
          onReport: _txClient.callReportV2Owner.consoleLog,
        ).e('Failed to post call report: $error');
      }),
    );
  }

  /// Sends a DTMF message with the chosen [tone] to the call
  /// specified via the [callID]
  void dtmf(String tone) {
    final uuid = const Uuid().v4();
    final dialogParams = DialogParams(
      attach: false,
      audio: true,
      callID: callId,
      callerIdName: sessionCallerName,
      callerIdNumber: sessionCallerNumber,
      clientState: sessionClientState,
      destinationNumber: sessionDestinationNumber,
      remoteCallerIdName: '',
      screenShare: false,
      useStereo: false,
      userVariables: [],
      video: false,
    );

    final infoParams = InfoParams(
      dialogParams: dialogParams,
      dtmf: tone,
      sessid: sessid,
    );

    final dtmfMessageBody = DtmfInfoMessage(
      id: uuid,
      jsonrpc: JsonRPCConstant.jsonrpc,
      method: SocketMethod.info,
      params: infoParams,
    );

    final String jsonDtmfMessage = jsonEncode(dtmfMessageBody);
    try {
      txSocket.send(jsonDtmfMessage);
    } catch (e) {
      GlobalLogger(
        onReport: _txClient.callReportV2Owner.consoleLog,
      ).e('Call :: Failed to send DTMF: $e');
      _txClient.emitTelnyxError(
        createTelnyxError(TelnyxErrorCodes.unexpectedError, originalError: e),
        callId: callId,
      );
    }
  }

  /// Either mutes or unmutes local audio based on the current mute state
  void onMuteUnmutePressed() {
    peerConnection?.muteUnmuteMic();
  }

  /// Sets the microphone mute state to a specific value.
  ///
  /// @param muted True to mute the microphone, false to unmute.
  void setMuteState(bool muted) {
    peerConnection?.setMuteState(muted);
  }

  /// Enables or disables the speakerphone based on the [enable] parameter
  void enableSpeakerPhone(bool enable) {
    peerConnection?.enableSpeakerPhone(enable);
    speakerPhone = enable;
    GlobalLogger(
      onReport: _txClient.callReportV2Owner.consoleLog,
    ).d('Speakerphone ${enable ? 'enabled' : 'disabled'}');
  }

  /// Either places the call on hold, or unholds the call based on the current
  /// hold state.
  ///
  /// **State Management via CallHandler:**
  /// - Uses `callHandler.changeState()` as the single source of truth for state transitions
  /// - When unholding: Sets state to `CallState.active`
  /// - When holding: Sets state to `CallState.held`
  /// - Ensures proper callback execution and consistency across the SDK
  void onHoldUnholdPressed() {
    if (onHold) {
      try {
        _sendHoldModifier('unhold');
        onHold = false;
        callHandler.changeState(CallState.active);
      } catch (e) {
        GlobalLogger(
          onReport: _txClient.callReportV2Owner.consoleLog,
        ).e('Call :: Failed to send unhold modifier: $e');
        _txClient.emitTelnyxError(
          createTelnyxError(TelnyxErrorCodes.holdFailed, originalError: e),
          callId: callId,
        );
      }
    } else {
      try {
        _sendHoldModifier('hold');
        onHold = true;
        callHandler.changeState(CallState.held);
      } catch (e) {
        GlobalLogger(
          onReport: _txClient.callReportV2Owner.consoleLog,
        ).e('Call :: Failed to send hold modifier: $e');
        _txClient.emitTelnyxError(
          createTelnyxError(TelnyxErrorCodes.holdFailed, originalError: e),
          callId: callId,
        );
      }
    }
  }

  // Per-call recovery.

  CallRecoveryMonitor? _recoveryMonitor;
  Timer? _recoveryHealthTimer;

  /// Internal: the per-call ICE / signaling recovery monitor, present while
  /// the call is active and recovery is enabled. Not part of the public API.
  CallRecoveryMonitor? get recoveryMonitor => _recoveryMonitor;

  /// Whether coordinated ICE/signaling recovery is currently in progress.
  bool get isRecoveryActive => _recoveryMonitor?.isRecoveryActive ?? false;

  /// Keeps the recovery monitor in step with the call state: running while
  /// ACTIVE, cancelled while held / reconnecting, disposed once terminal.
  void _syncRecoveryWithState(CallState state) {
    if (state.isActive) {
      _startRecovery();
    } else if (state.isDone || state.isDropped || state == CallState.error) {
      disposeRecovery();
    } else {
      _recoveryMonitor?.cancel('call-state-${state.name}');
    }
  }

  void _startRecovery() {
    final id = callId;
    if (id == null || !_txClient.isCallRecoveryEnabled) return;
    var monitor = _recoveryMonitor;
    if (monitor == null || monitor.isDisposed) {
      monitor = CallRecoveryMonitor(
        callId: id,
        delegate: CallRecoveryBinding(this, _txClient),
      );
      _recoveryMonitor = monitor;
    }
    _recoveryHealthTimer ??= Timer.periodic(
      monitor.config.signalingHealthCheckInterval,
      (_) => _recoveryMonitor?.checkSignalingHealth(),
    );
  }

  /// Internal: stops recovery for this call and releases its timers.
  void disposeRecovery() {
    _recoveryHealthTimer?.cancel();
    _recoveryHealthTimer = null;
    _recoveryMonitor?.dispose();
    _recoveryMonitor = null;
  }

  /// Restarts ICE for this active call without replacing the peer
  /// connection.
  ///
  /// The SDK creates an ICE-restart offer, exchanges it with Telnyx through a
  /// `telnyx_rtc.modify` (`updateMedia`) request, applies the answer and
  /// verifies that inbound audio resumes. If that fails, the normal single
  /// reconnect / reattach recovery fallback runs. Completion is observable
  /// through the call state and the `onTelnyxWarning` / `onTelnyxError`
  /// callbacks.
  ///
  /// When a reattach has replaced this call, the request is forwarded to the
  /// replacement call with the same call ID.
  ///
  /// The timeout, media verification and fallback above apply only while
  /// call recovery is enabled (`enableSignalingHealthMonitor`, the default).
  /// With it disabled, this falls back to the legacy direct ICE
  /// renegotiation: the offer is sent and the answer applied, without
  /// recovery's timeout, media verification or reattach fallback.
  ///
  /// Returns `true` when the restart was accepted, and `false` when the call
  /// is not active, the signaling socket is not connected, the peer
  /// connection is unavailable, or a recovery is already in progress.
  bool iceRestart() {
    final current = _txClient.calls[callId];
    if (current != null && !identical(current, this)) {
      GlobalLogger().d('Call :: forwarding ICE restart to the reattached call');
      return current.iceRestart();
    }
    if (!callState.isActive) {
      GlobalLogger().w('Call :: ICE restart skipped, call is not active');
      return false;
    }
    if (!_txClient.isConnected()) {
      GlobalLogger().w('Call :: ICE restart skipped, signaling is down');
      return false;
    }
    if (peerConnection == null || callId == null) {
      GlobalLogger().e('Call :: ICE restart failed, no peer connection');
      return false;
    }
    final monitor = _recoveryMonitor;
    if (monitor != null) {
      return monitor.requestIceRestart();
    }
    // Recovery disabled: legacy direct renegotiation.
    return startLegacyIceRenegotiation();
  }

  /// Triggers a WebRTC ICE restart for this call.
  @Deprecated('Use iceRestart() instead')
  bool restartIce() => iceRestart();

  /// Internal: legacy direct ICE renegotiation, used when per-call recovery
  /// is disabled (`Config.enableSignalingHealthMonitor: false`). Returns
  /// `true` when a restart could be started (a peer connection and call ID
  /// are present).
  bool startLegacyIceRenegotiation() {
    final peer = peerConnection;
    final id = callId;
    if (peer == null || id == null) {
      return false;
    }
    // startIceRenegotiation is async and handles its own errors internally.
    unawaited(peer.startIceRenegotiation(id, sessid));
    return true;
  }

  /// Handles call quality metrics updates.
  void callQualityMetricsHandler(CallQualityMetrics metrics) {
    onCallQualityChange?.call(metrics);
  }

  /// Initializes call metrics tracking by setting the callback for call quality changes.
  void initCallMetrics() {
    peerConnection?.onCallQualityChange = callQualityMetricsHandler;
  }

  void _sendHoldModifier(String action) {
    final uuid = const Uuid().v4();
    final dialogParams = DialogParams(
      attach: false,
      audio: true,
      callID: callId,
      callerIdName: sessionCallerName,
      callerIdNumber: sessionCallerNumber,
      clientState: sessionClientState,
      destinationNumber: sessionDestinationNumber,
      remoteCallerIdName: '',
      screenShare: false,
      useStereo: false,
      userVariables: [],
      video: false,
    );

    final modifyParams = ModifyParams(
      action: action,
      dialogParams: dialogParams,
      sessid: sessid,
    );

    final modifyMessage = ModifyMessage(
      id: uuid.toString(),
      method: SocketMethod.modify,
      params: modifyParams,
      jsonrpc: JsonRPCConstant.jsonrpc,
    );

    final String jsonModifyMessage = jsonEncode(modifyMessage);
    try {
      txSocket.send(jsonModifyMessage);
    } catch (e) {
      GlobalLogger(
        onReport: _txClient.callReportV2Owner.consoleLog,
      ).e('Call :: Failed to send hold/unhold modifier: $e');
      _txClient.emitTelnyxError(
        createTelnyxError(TelnyxErrorCodes.holdFailed, originalError: e),
        callId: callId,
      );
      rethrow;
    }
  }

  /// AI Assistant Conversation Method.
  /// Sends a conversation message to an assistant agent with optional image attachments.
  ///
  /// @param message The text message to send
  /// @param base64Images Optional list of base64 encoded images to attach to the message.
  ///                     Can be null (no images), a single image, or multiple images.
  /// @param base64Image [DEPRECATED] Optional single base64 encoded image. Use base64Images instead.
  ///                    This parameter is kept for backward compatibility.
  ///
  /// Note: In order to provide images to your assistant, you need to make sure that you are using a vision-capable model.
  /// The base64 images should be base64 encoded strings of the image data.
  ///
  /// Example usage:
  /// ```dart
  /// // Send text only
  /// call.sendConversationMessage("Hello");
  ///
  /// // Send text with single image
  /// call.sendConversationMessage("What's in this image?", base64Images: ["data:image/jpeg;base64,..."]);
  ///
  /// // Send text with multiple images
  /// call.sendConversationMessage("Compare these images", base64Images: [
  ///   "data:image/jpeg;base64,...",
  ///   "data:image/png;base64,...",
  ///   "data:image/jpeg;base64,..."
  /// ]);
  ///
  /// // Backward compatibility - single image (deprecated)
  /// call.sendConversationMessage("What's in this image?", base64Image: "data:image/jpeg;base64,...");
  /// ```
  void sendConversationMessage(
    String message, {
    List<String>? base64Images,
    @Deprecated(
      'Use base64Images parameter instead for better support of multiple images',
    )
    String? base64Image,
  }) {
    final uuid = const Uuid().v4();
    final messageId = const Uuid().v4();

    // Create content list, adding text message only if it's not empty
    final List<ConversationContentData> content = [];
    if (message.isNotEmpty) {
      content.add(ConversationContentData(type: 'input_text', text: message));
    }

    // Handle images - prioritize base64Images over deprecated base64Image
    List<String>? imagesToProcess;
    if (base64Images != null && base64Images.isNotEmpty) {
      imagesToProcess = base64Images;
    } else if (base64Image != null && base64Image.isNotEmpty) {
      // Backward compatibility: convert single image to list
      imagesToProcess = [base64Image];
    }

    // Add image content for each provided image
    if (imagesToProcess != null) {
      for (String imageData in imagesToProcess) {
        if (imageData.isNotEmpty) {
          // Ensure the base64 string has the proper data URL format
          String imageDataUrl = imageData;
          if (!imageData.startsWith('data:image/')) {
            // Default to JPEG if no format is specified
            imageDataUrl = 'data:image/jpeg;base64,$imageData';
          }

          content.add(
            ConversationContentData(
              type: 'image_url',
              imageUrl: ConversationImageUrl(url: imageDataUrl),
            ),
          );
        }
      }
    }

    final conversationItem = ConversationItemData(
      id: messageId,
      type: 'message',
      role: 'user',
      content: content,
    );

    final conversationParams = ConversationMessageParams(
      type: 'conversation.item.create',
      previousItemId: null,
      item: conversationItem,
    );

    final conversationMessage = ConversationMessage(
      id: uuid,
      jsonrpc: JsonRPCConstant.jsonrpc,
      method: SocketMethod.aiConversation,
      params: conversationParams,
    );

    final String jsonConversationMessage = jsonEncode(conversationMessage);
    try {
      txSocket.send(jsonConversationMessage);
    } catch (e) {
      GlobalLogger(
        onReport: _txClient.callReportV2Owner.consoleLog,
      ).e('Call :: Failed to send conversation message: $e');
      _txClient.emitTelnyxError(
        createTelnyxError(TelnyxErrorCodes.unexpectedError, originalError: e),
        callId: callId,
      );
    }
  }

  /// Plays an audio file from the assets directory.
  /// Example file path for '/assets/audio/sound.wav'
  void playAudio(String filePath) {
    if (filePath.isNotEmpty) {
      audioService.playLocalFile(filePath);
    }
  }

  /// Play ringtone for only web, iOS and Android will use native audio player
  void playRingtone(String filePath) {
    if (kIsWeb && filePath.isNotEmpty) {
      audioService.playLocalFile(filePath);
      return;
    }
  }

  /// Stops the currently playing audio.
  void stopAudio() {
    unawaited(_audioService?.stopAudio());
  }

  void _disposeAudio() {
    final audioService = _audioService;
    if (audioService == null) {
      return;
    }

    unawaited(audioService.dispose());
    _audioService = null;
  }
}

/// Factory for creating audio playback adapters.
typedef AudioPlaybackFactory = AudioPlayback Function();

/// Minimal playback surface used by [AudioService].
abstract class AudioPlayback {
  /// Loads an asset for playback.
  Future<void> setAsset(String filePath);

  /// Sets the looping behavior.
  Future<void> setLoopMode(LoopMode loopMode);

  /// Starts playback.
  Future<void> play();

  /// Stops playback.
  Future<void> stop();

  /// Releases playback resources.
  Future<void> dispose();
}

/// just_audio-backed playback adapter.
class JustAudioPlayback implements AudioPlayback {
  /// Creates a playback adapter.
  JustAudioPlayback({AudioPlayer? audioPlayer})
      : _audioPlayer = audioPlayer ?? AudioPlayer();

  final AudioPlayer _audioPlayer;

  @override
  Future<void> setAsset(String filePath) => _audioPlayer.setAsset(filePath);

  @override
  Future<void> setLoopMode(LoopMode loopMode) =>
      _audioPlayer.setLoopMode(loopMode);

  @override
  Future<void> play() => _audioPlayer.play();

  @override
  Future<void> stop() => _audioPlayer.stop();

  @override
  Future<void> dispose() => _audioPlayer.dispose();
}

/// AudioService class to handle audio playback
class AudioService {
  /// Creates an audio service.
  AudioService({AudioPlaybackFactory? playbackFactory})
      : _playbackFactory = playbackFactory ?? (() => JustAudioPlayback()) {
    _playback = _playbackFactory();
  }

  final AudioPlaybackFactory _playbackFactory;
  late AudioPlayback _playback;
  bool _isDisposed = false;
  int _playGeneration = 0;

  /// Plays a local audio file from the assets directory.
  Future<void> playLocalFile(String filePath) async {
    if (_isDisposed) {
      _playback = _playbackFactory();
      _isDisposed = false;
    }

    final playGeneration = ++_playGeneration;
    final playback = _playback;

    // Ensure the file path is correct and accessible from the web directory
    await playback.setAsset(filePath);
    if (!_isCurrentPlay(playGeneration, playback)) return;

    await playback.setLoopMode(LoopMode.all);
    if (!_isCurrentPlay(playGeneration, playback)) return;

    await playback.play();
  }

  /// Stops the currently playing audio.
  Future<void> stopAudio() async {
    _playGeneration++;
    if (_isDisposed) {
      return;
    }

    // Ensure the file path is correct and accessible from the web directory
    await _playback.stop();
  }

  /// Releases audio playback resources.
  Future<void> dispose() async {
    _playGeneration++;
    if (_isDisposed) {
      return;
    }

    await _playback.dispose();
    _isDisposed = true;
  }

  bool _isCurrentPlay(int generation, AudioPlayback playback) {
    return !_isDisposed &&
        generation == _playGeneration &&
        identical(_playback, playback);
  }
}
