import 'dart:convert';
import 'package:flutter/services.dart';

enum V2LoginType { sipCredentials, gencred, token, anonymous }

extension V2LoginTypeWire on V2LoginType {
  String get wireName =>
      this == V2LoginType.sipCredentials ? 'sip_credentials' : name;
}

enum V2AppState { foreground, background }

enum V2CallEndReason {
  localHangup,
  remoteHangup,
  rejected,
  busy,
  noAnswer,
  cancelled,
  failed,
  networkLost,
  unknown,
}

String _reason(V2CallEndReason value) => switch (value) {
      V2CallEndReason.localHangup => 'local_hangup',
      V2CallEndReason.remoteHangup => 'remote_hangup',
      V2CallEndReason.noAnswer => 'no_answer',
      V2CallEndReason.networkLost => 'network_lost',
      _ => value.name,
    };

extension V2CallEndReasonWire on V2CallEndReason {
  String get wireName => _reason(this);
}

extension V2CallStateWire on V2CallState {
  String get wireName => this == V2CallState.newCall ? 'new' : name;
}

enum V2CallState {
  newCall,
  requesting,
  trying,
  recovering,
  ringing,
  answering,
  early,
  active,
  held,
  hangup,
  destroy,
  purge,
}

/// Correlation identity for one push delivery across the observations it
/// produces. Every observation of the same delivery carries the same
/// `push_id` (the `telnyx_telemetry_push_id`); unknown values stay null so no
/// fabricated correlation is ever reported.
final class TelnyxV2PushContext {
  TelnyxV2PushContext({
    this.pushId,
    this.providerMessageId,
    this.provider,
    this.channel,
    this.messageKind,
  });
  final String? pushId, providerMessageId, provider, channel, messageKind;

  Map<String, Object?>? toWire() {
    final wire = <String, Object?>{};
    void put(String key, String? value, int max) {
      if (value == null) return;
      if (value.isEmpty || value.length > max) {
        throw ArgumentError('Push context $key is empty or oversized');
      }
      wire[key] = value;
    }

    put('pushId', pushId, 512);
    put('providerMessageId', providerMessageId, 512);
    put('provider', provider, 128);
    put('channel', channel, 128);
    put('messageKind', messageKind, 128);
    return wire.isEmpty ? null : wire;
  }
}

/// Declared instrumentation coverage per notification observation point. A
/// declared capability, never runtime success.
final class TelnyxV2NotificationInstrumentation {
  TelnyxV2NotificationInstrumentation({
    this.receipt,
    this.presentation,
    this.actions,
    this.dismissal,
  });
  final String? receipt, presentation, actions, dismissal;

  Map<String, Object?>? toWire() {
    final wire = <String, Object?>{};
    void put(String key, String? value) {
      if (value == null) return;
      if (value.isEmpty || value.length > 64) {
        throw ArgumentError('Instrumentation $key is empty or oversized');
      }
      wire[key] = value;
    }

    put('receipt', receipt);
    put('presentation', presentation);
    put('actions', actions);
    put('dismissal', dismissal);
    return wire.isEmpty ? null : wire;
  }
}

/// Pinned vocabulary for the six native-push families. Domains are open
/// strings: a future stage, surface or owner value is valid data and travels
/// unmodified; these constants only document the pinned wire values.
abstract final class TelnyxV2PushVocabulary {
  /// Where the observation was made.
  static const String sourceOsCallback = 'os_callback';
  static const String sourceSdkEntry = 'sdk_entry';
  static const String sourceSdkSignaling = 'sdk_signaling';
  static const String sourceNotificationApi = 'notification_api';
  static const String sourceHostUi = 'host_ui';
  static const String sourceCallkitApi = 'callkit_api';
  static const String sourceFcmCallback = 'fcm_callback';

  /// Push delivery service and channel.
  static const String providerFcm = 'fcm';
  static const String providerApns = 'apns';
  static const String channelFcmData = 'fcm_data';
  static const String channelFcmNotification = 'fcm_notification';
  static const String channelApnsVoip = 'apns_voip';
  static const String channelApnsAlert = 'apns_alert';

  /// What the integration believes the push is about.
  static const String messageKindIncomingCall = 'incoming_call';
  static const String messageKindMissedCall = 'missed_call';
  static const String messageKindAnsweredElsewhere = 'answered_elsewhere';
  static const String messageKindUnknown = 'unknown';

  /// push_notification stages and outcomes.
  static const String stageReceived = 'received';
  static const String stageProcessingStarted = 'processing_started';
  static const String stageProcessingResult = 'processing_result';
  static const String outcomeAccepted = 'accepted';
  static const String outcomeRejected = 'rejected';
  static const String outcomeIgnored = 'ignored';

  /// call_notification stages, outcomes and surfaces.
  static const String stageConfigured = 'configured';
  static const String stagePresentationRequested = 'presentation_requested';
  static const String stagePresentationResult = 'presentation_result';
  static const String stageAction = 'action';
  static const String stageDismissed = 'dismissed';
  static const String stageRemovalRequested = 'removal_requested';
  static const String stageRemovalResult = 'removal_result';
  static const String stageCapabilitiesChanged = 'capabilities_changed';
  static const String outcomeSucceeded = 'succeeded';
  static const String outcomeFailed = 'failed';
  static const String outcomeCancelled = 'cancelled';
  static const String outcomeSuperseded = 'superseded';
  static const String outcomeCompleted = 'completed';
  static const String outcomeFulfilled = 'fulfilled';
  static const String surfaceAndroidCallstyle = 'android_callstyle';
  static const String surfaceAndroidNotification = 'android_notification';
  static const String surfaceAndroidCustomUi = 'android_custom_ui';
  static const String surfaceIosCallkit = 'ios_callkit';
  static const String surfaceIosNotification = 'ios_notification';
  static const String surfaceIosCustomUi = 'ios_custom_ui';
  static const String uiOwnerTelnyxCommon = 'telnyx_common';
  static const String uiOwnerHostApp = 'host_app';
  static const String uiOwnerSystemCallkit = 'system_callkit';

  /// Extra key that carries the original host-provided ui owner when the
  /// reporting layer collapses it to a wire-safe value.
  static const String extraUiOwnerDetail = 'ui_owner_detail';

  /// The ui owners the shared protobuf vocabulary knows. Anything else is
  /// rejected by the native codec enum and must be collapsed before submit.
  static const Set<String> knownUiOwners = const <String>{
    uiOwnerTelnyxCommon,
    uiOwnerHostApp,
    uiOwnerSystemCallkit,
  };

  /// Maps a host-provided ui owner to a protobuf-safe value. The host app owns
  /// every surface it presents through its own plugins, so an unknown owner
  /// (a plugin name) collapses to `host_app`; callers keep the original string
  /// in `extra.ui_owner_detail`. A null or empty owner stays unset.
  static String? resolveUiOwner(String? uiOwner) {
    if (uiOwner == null || uiOwner.isEmpty) return uiOwner;
    return knownUiOwners.contains(uiOwner) ? uiOwner : uiOwnerHostApp;
  }

  /// Declared instrumentation coverage values.
  static const String instrumented = 'instrumented';
  static const String hostReported = 'host_reported';
  static const String unavailable = 'unavailable';
  static const String instrumentationUnknown = 'unknown';

  /// push_attachment stages and outcomes.
  static const String attachmentStarted = 'started';
  static const String attachmentResult = 'result';

  /// call_action actions and interaction sources.
  static const String actionAnswer = 'answer';
  static const String actionDecline = 'decline';
  static const String actionEnd = 'end';
  static const String actionOpen = 'open';
  static const String actionCustom = 'custom';
  static const String interactionSdkApi = 'sdk_api';
  static const String interactionCallkitBridge = 'callkit_bridge';
  static const String interactionHostUi = 'host_ui';
  static const String interactionUnknown = 'unknown';

  /// push_registration states.
  static const String registrationTokenAvailable = 'token_available';
  static const String registrationTokenUnavailable = 'token_unavailable';
  static const String registrationConfigured = 'configured';
  static const String registrationDisabled = 'disabled';
  static const String registrationFailed = 'failed';

  /// push_diagnostic kinds.
  static const String diagnosticPushkitHandlerCompleted =
      'pushkit_handler_completed';
  static const String diagnosticCallkitActionCompleted =
      'callkit_action_completed';
  static const String diagnosticFcmMessagesDeleted = 'fcm_messages_deleted';
}

/// A bounded semantic observation, never a caller-authored wire envelope or log string.
final class TelnyxV2Fact {
  TelnyxV2Fact._(this._value);
  final Map<String, Object?> _value;
  static String _time() => DateTime.now().toUtc().toIso8601String();
  TelnyxV2Fact at(String timestamp) =>
      TelnyxV2Fact._({..._value, 'timestamp': timestamp});

  /// Attributes this observation to a known call lease when one exists. The
  /// native owner keeps call attribution authoritative and drops stale
  /// leases; without a handle the observation stays SDK-wide.
  TelnyxV2Fact atCallHandle(String? callHandle) => callHandle == null
      ? this
      : TelnyxV2Fact._({..._value, 'callHandle': callHandle});

  /// Enriches any fact with the contract-typed [fields] (schema payload
  /// fields the KMP contract models) and [extra] (the telemetry's own keys,
  /// copied to every split media record). The native bridge validates both
  /// shapes; empty maps stay absent. Only keys the platform really reported
  /// travel — this never widens the wire contract.
  TelnyxV2Fact withPayload({
    Map<String, Object?>? fields,
    Map<String, Object?>? extra,
  }) =>
      TelnyxV2Fact._({
        ..._value,
        if (fields != null && fields.isNotEmpty) 'fields': fields,
        if (extra != null && extra.isNotEmpty) 'extra': extra,
      });

  /// One call's Telnyx signaling identifiers, exactly as signaling reported
  /// them; unknown values stay absent.
  factory TelnyxV2Fact.callIdentifiers(
    String callHandle, {
    String? telnyxLegId,
    String? telnyxSessionId,
    String? sipCallId,
    String? timestamp,
  }) =>
      TelnyxV2Fact._({
        'type': 'callIdentifiers',
        'call_handle': callHandle,
        if (telnyxLegId != null && telnyxLegId.isNotEmpty)
          'telnyx_leg_id': telnyxLegId,
        if (telnyxSessionId != null && telnyxSessionId.isNotEmpty)
          'telnyx_session_id': telnyxSessionId,
        if (sipCallId != null && sipCallId.isNotEmpty) 'sip_call_id': sipCallId,
        'timestamp': timestamp ?? _time(),
      });

  /// One peer-connection state observation: the JS state names the SDK
  /// actually observed. Only the reported values travel; each value is
  /// decoded by the shared bridge like JS `_peerArea`.
  factory TelnyxV2Fact.peerStates(
    String callHandle, {
    String? signalingState,
    String? iceConnectionState,
    String? iceGatheringState,
    String? connectionState,
    String? timestamp,
  }) =>
      TelnyxV2Fact._({
        'type': 'peerStates',
        'call_handle': callHandle,
        if (signalingState != null && signalingState.isNotEmpty)
          'signaling_state': signalingState,
        if (iceConnectionState != null && iceConnectionState.isNotEmpty)
          'ice_connection_state': iceConnectionState,
        if (iceGatheringState != null && iceGatheringState.isNotEmpty)
          'ice_gathering_state': iceGatheringState,
        if (connectionState != null && connectionState.isNotEmpty)
          'connection_state': connectionState,
        'timestamp': timestamp ?? _time(),
      });
  factory TelnyxV2Fact.consoleLog(String level, String message) =>
      TelnyxV2Fact._({
        'type': 'consoleLog',
        'level': level,
        'message': message,
        'timestamp': _time(),
      });
  factory TelnyxV2Fact.iceConnectionState(String handle, String state) =>
      TelnyxV2Fact._({
        'type': 'iceConnectionState',
        'callHandle': handle,
        'state': state,
        'timestamp': _time(),
      });
  factory TelnyxV2Fact.callTiming(
    String handle,
    String field,
    double elapsedMs, {
    bool complete = false,
  }) =>
      TelnyxV2Fact._({
        'type': 'callTiming',
        'callHandle': handle,
        'field': field,
        'elapsedMs': elapsedMs,
        'complete': complete,
        'timestamp': _time(),
      });
  factory TelnyxV2Fact.socketStarting(String url) => TelnyxV2Fact._({
        'type': 'socketStarting',
        'url': url,
        'timestamp': _time(),
      });
  factory TelnyxV2Fact.socketOpened(String url) => TelnyxV2Fact._({
        'type': 'socketOpened',
        'url': url,
        'timestamp': _time(),
      });
  factory TelnyxV2Fact.socketClosed({
    int? code,
    String? reason,
    required bool failed,
    required bool byClient,
  }) =>
      TelnyxV2Fact._({
        'type': 'socketClosed',
        'code': code,
        'reason': reason,
        'failed': failed,
        'byClient': byClient,
        'timestamp': _time(),
      });
  factory TelnyxV2Fact.signalingFrame(String text, {required bool outbound}) =>
      TelnyxV2Fact._({
        'type': 'signalingFrame',
        'text': text,
        'outbound': outbound,
        'timestamp': _time(),
      });
  factory TelnyxV2Fact.clientReady() =>
      TelnyxV2Fact._({'type': 'clientReady', 'timestamp': _time()});
  factory TelnyxV2Fact.gateway(String state) =>
      TelnyxV2Fact._({'type': 'gateway', 'state': state, 'timestamp': _time()});
  factory TelnyxV2Fact.peerCreated(String handle) =>
      TelnyxV2Fact._({'type': 'peerCreated', 'callHandle': handle});
  factory TelnyxV2Fact.callStarted(
    String handle, {
    required bool outbound,
    required bool trickleIce,
    required bool forceRelay,
    required bool isReattach,
    required int iceServersCount,
    required bool customIceServers,
    String? callerNumber,
    String? callerName,
    String? destinationNumber,
    List<String>? preferredCodecs,
    List<String>? customHeaderNames,
  }) {
    final numbers = <String, String?>{
      'caller_number': _optionalDomain(
        'call_started.caller_number',
        callerNumber,
        max: 1024,
      ),
      'caller_name': _optionalDomain(
        'call_started.caller_name',
        callerName,
        max: 1024,
      ),
      'destination_number': _optionalDomain(
        'call_started.destination_number',
        destinationNumber,
        max: 1024,
      ),
    }..removeWhere((key, value) => value == null);
    final codecs = _boundedTexts(
      'call_started.preferred_codecs',
      preferredCodecs,
    );
    final headerNames = _boundedTexts(
      'call_started.custom_header_names',
      customHeaderNames,
    );
    return TelnyxV2Fact._({
      'type': 'callStarted',
      'callHandle': handle,
      'direction': outbound ? 'outbound' : 'inbound',
      'trickleIce': trickleIce,
      'forceRelay': forceRelay,
      'isReattach': isReattach,
      'audioEnabled': true,
      'videoEnabled': false,
      'iceServersCount': iceServersCount,
      'customIceServers': customIceServers,
      ...numbers,
      if (codecs != null) 'preferred_codecs': codecs,
      if (headerNames != null) 'custom_header_names': headerNames,
      'timestamp': _time(),
    });
  }

  static List<String>? _boundedTexts(String label, List<String>? values) {
    if (values == null) return null;
    if (values.length > 64) {
      throw ArgumentError('$label exceeds 64 entries');
    }
    final bounded = <String>[];
    for (final value in values) {
      if (value.isEmpty) continue;
      if (utf8.encode(value).length > 1024) {
        throw ArgumentError('$label entry exceeds the 1024 byte limit');
      }
      bounded.add(value);
    }
    return bounded.isEmpty ? null : bounded;
  }

  /// A JS session event the KMP 0.2.10 bridge never synthesizes
  /// (`sdk_creation_started`, `session_timings`, `gateway_check_*`): the
  /// JS-shaped [payload] travels as JSON and the Android plugin decodes it with
  /// the strict contract codec. Android only.
  factory TelnyxV2Fact.hostEvent(
    String event,
    Map<String, Object?> payload, {
    String? callHandle,
  }) =>
      TelnyxV2Fact._({
        'type': 'hostEvent',
        'event': event,
        if (callHandle != null) 'call_handle': callHandle,
        'payload': jsonEncode(payload),
        'timestamp': _time(),
      });
  factory TelnyxV2Fact.sdkCreated(double durationMs, {String? timestamp}) =>
      TelnyxV2Fact._({
        'type': 'sdkCreated',
        'durationMs': durationMs,
        'timestamp': timestamp ?? _time(),
      });
  factory TelnyxV2Fact.appState(V2AppState state, {String? timestamp}) =>
      TelnyxV2Fact._({
        'type': 'appState',
        'state': state.name,
        'timestamp': timestamp ?? _time(),
      });
  factory TelnyxV2Fact.callState(
    String callHandle,
    V2CallState state, {
    String? timestamp,
  }) =>
      TelnyxV2Fact._({
        'type': 'callState',
        'callHandle': callHandle,
        'state': state == V2CallState.newCall ? 'new' : state.name,
        'timestamp': timestamp ?? _time(),
      });
  factory TelnyxV2Fact.stats(
    String callHandle,
    Map<String, double> numbers,
    double intervalMs, {
    String? candidatePairId,
    String? timestamp,
  }) {
    if (numbers.length > 256 ||
        !intervalMs.isFinite ||
        intervalMs <= 0 ||
        numbers.values.any((value) => !value.isFinite) ||
        numbers.keys.any(
          (key) => key.length > 128 || utf8.encode(key).length > 128,
        ) ||
        (candidatePairId != null &&
            (candidatePairId.length > 256 ||
                utf8.encode(candidatePairId).length > 256))) {
      throw ArgumentError('Invalid or oversized V2 stats observation');
    }
    return TelnyxV2Fact._({
      'type': 'stats',
      'callHandle': callHandle,
      'numbers': Map<String, double>.unmodifiable(numbers),
      'intervalMs': intervalMs,
      'candidatePairId': candidatePairId,
      'timestamp': timestamp ?? _time(),
    });
  }
  factory TelnyxV2Fact.callEnded(
    String callHandle, {
    required V2CallEndReason reason,
    required V2CallState lastState,
    required bool answered,
    required double durationMs,
    String? timestamp,
  }) =>
      TelnyxV2Fact._({
        'type': 'callEnded',
        'callHandle': callHandle,
        'reason': _reason(reason),
        'lastState': lastState == V2CallState.newCall ? 'new' : lastState.name,
        'answered': answered,
        'durationMs': durationMs,
        'timestamp': timestamp ?? _time(),
      });

  /// Terminal call fact with the JS `call_ended` cause fields. [reason] is the
  /// host's own classification; [initiator] (if known) is reported as
  /// `extra.hangup_initiator` like JS.
  factory TelnyxV2Fact.callEndedWithCause(
    String callHandle, {
    required String reason,
    required String lastState,
    required bool answered,
    required double durationMs,
    String? cause,
    int? causeCode,
    int? sipCode,
    String? sipReason,
    String? initiator,
    String? timestamp,
  }) {
    void bounded(String label, String? value, int max) {
      if (value == null) return;
      if (utf8.encode(value).length > max) {
        throw ArgumentError('$label exceeds the $max byte limit');
      }
    }

    bounded('call_ended.cause', cause, 1024);
    bounded('call_ended.sip_reason', sipReason, 1024);
    bounded('call_ended.initiator', initiator, 1024);
    if (causeCode != null && (causeCode < 0 || causeCode > 65535)) {
      throw ArgumentError('call_ended.cause_code is out of range');
    }
    if (sipCode != null && (sipCode < 0 || sipCode > 65535)) {
      throw ArgumentError('call_ended.sip_code is out of range');
    }
    if (durationMs.isNaN || durationMs.isInfinite || durationMs < 0) {
      throw ArgumentError(
          'call_ended.duration_ms must be a nonnegative number');
    }
    return TelnyxV2Fact._({
      'type': 'callEndedWithCause',
      'call_handle': callHandle,
      'reason': reason,
      'last_state': lastState,
      'answered': answered,
      'duration_ms': durationMs,
      if (cause != null) 'cause': cause,
      if (causeCode != null) 'cause_code': causeCode,
      if (sipCode != null) 'sip_code': sipCode,
      if (sipReason != null) 'sip_reason': sipReason,
      if (initiator != null && initiator.isNotEmpty) 'initiator': initiator,
      'timestamp': timestamp ?? _time(),
    });
  }

  /// One quality warning from the host's detector, mapped to `call_warning`
  /// like JS `CallTelemetry.onWarning`. The native bridge resolves the
  /// canonical warning-code name when [code] is known, else lowercases [name].
  factory TelnyxV2Fact.callWarning(
    String callHandle, {
    required int code,
    String? name,
    String? metric,
    double? value,
    double? threshold,
    String? message,
    String? timestamp,
  }) {
    if (metric != null) {
      if (metric.isEmpty || utf8.encode(metric).length > 256) {
        throw ArgumentError('call_warning.metric is empty or oversized');
      }
    }
    if (name != null && utf8.encode(name).length > 1024) {
      throw ArgumentError('call_warning.name exceeds the 1024 byte limit');
    }
    if (message != null && utf8.encode(message).length > 4096) {
      throw ArgumentError('call_warning.message exceeds the 4096 byte limit');
    }
    if ((value != null && !value.isFinite) ||
        (threshold != null && !threshold.isFinite)) {
      throw ArgumentError('call_warning value and threshold must be finite');
    }
    return TelnyxV2Fact._({
      'type': 'callWarning',
      'call_handle': callHandle,
      'code': code,
      if (name != null && name.isNotEmpty) 'name': name,
      if (metric != null) 'metric': metric,
      if (value != null) 'value': value,
      if (threshold != null) 'threshold': threshold,
      if (message != null && message.isNotEmpty) 'message': message,
      'timestamp': timestamp ?? _time(),
    });
  }

  /// One gathered or received ICE candidate. The SDP candidate line is parsed
  /// by the shared bridge like JS `CallTelemetry`; local-only `url`,
  /// `relay_protocol`, `signaled` and `ice_gathering_state` are reported.
  factory TelnyxV2Fact.iceCandidate(
    String callHandle, {
    required String candidateLine,
    required String side,
    String? relayProtocol,
    String? url,
    bool? signaled,
    double? sinceGatheringStartedMs,
    String? sdpMid,
    int? sdpMLineIndex,
    String? iceGatheringState,
    String? timestamp,
  }) {
    if (candidateLine.isEmpty || utf8.encode(candidateLine).length > 4096) {
      throw ArgumentError(
        'ice_candidate.candidate_line is empty or oversized',
      );
    }
    if (side != 'local' && side != 'remote') {
      throw ArgumentError('ice_candidate.side must be local or remote');
    }
    for (final field in {
      'relay_protocol': relayProtocol,
      'url': url,
      'sdp_mid': sdpMid,
      'ice_gathering_state': iceGatheringState
    }.entries) {
      final value = field.value;
      if (value == null) continue;
      if (value.isEmpty || utf8.encode(value).length > 4096) {
        throw ArgumentError('ice_candidate.${field.key} is empty or oversized');
      }
    }
    if (sinceGatheringStartedMs != null && !sinceGatheringStartedMs.isFinite) {
      throw ArgumentError(
          'ice_candidate.since_gathering_started_ms must be finite');
    }
    return TelnyxV2Fact._({
      'type': 'iceCandidate',
      'call_handle': callHandle,
      'candidate_line': candidateLine,
      'side': side,
      if (relayProtocol != null) 'relay_protocol': relayProtocol,
      if (url != null) 'url': url,
      if (signaled != null) 'signaled': signaled,
      if (sinceGatheringStartedMs != null)
        'since_gathering_started_ms': sinceGatheringStartedMs,
      if (sdpMid != null) 'sdp_mid': sdpMid,
      if (sdpMLineIndex != null && sdpMLineIndex >= 0)
        'sdp_m_line_index': sdpMLineIndex,
      if (iceGatheringState != null) 'ice_gathering_state': iceGatheringState,
      'timestamp': timestamp ?? _time(),
    });
  }

  /// The call's current media snapshot: a contract-shaped `call_media_changed`
  /// payload object (canonical `changed` group names), decoded and validated by
  /// the shared bridge like JS `_checkMedia`. The first snapshot must include
  /// `sending`; later snapshots carry only the groups that changed and never an
  /// empty `changed` list.
  factory TelnyxV2Fact.mediaSnapshot(
    String callHandle,
    Map<String, Object?> payload, {
    String? timestamp,
  }) {
    if (payload.isEmpty) {
      throw ArgumentError('media_snapshot payload is empty');
    }
    if (payload['changed'] is! List ||
        ((payload['changed'] as List).isEmpty &&
            payload['peer_connection_state'] == null)) {
      // The peer connection state change is a typed record with an empty
      // `changed` list, like the native bridge; anything else without a
      // change marker is a bug.
      throw ArgumentError('media_snapshot.changed must be a non-empty list');
    }
    final json = jsonEncode(payload);
    if (utf8.encode(json).length > 16 * 1024) {
      throw ArgumentError('media_snapshot payload exceeds 16 KiB');
    }
    return TelnyxV2Fact._({
      'type': 'mediaSnapshot',
      'call_handle': callHandle,
      'payload': json,
      'timestamp': timestamp ?? _time(),
    });
  }

  /// A call or media error, mapped to the `error` contract event like JS
  /// `onError`: the bridge stages `media` for the 42xxx device codes and
  /// `call` otherwise, and reports the tracked call state under
  /// `extra.call_state`.
  factory TelnyxV2Fact.error(
    String callHandle, {
    String? name,
    required String message,
    String? code,
    bool isFatal = false,
    Map<String, Object?>? details,
    String? timestamp,
  }) {
    if (utf8.encode(message).length > 16 * 1024) {
      throw ArgumentError('error.message exceeds the 16 KiB limit');
    }
    if (code != null && (code.isEmpty || utf8.encode(code).length > 64)) {
      throw ArgumentError('error.code is empty or oversized');
    }
    final detailsJson = details == null ? null : jsonEncode(details);
    if (detailsJson != null && utf8.encode(detailsJson).length > 16 * 1024) {
      throw ArgumentError('error.details exceeds the 16 KiB limit');
    }
    return TelnyxV2Fact._({
      'type': 'error',
      'call_handle': callHandle,
      if (name != null && name.isNotEmpty) 'name': name,
      'message': message,
      if (code != null) 'code': code,
      'is_fatal': isFatal,
      if (detailsJson != null) 'details': detailsJson,
      'timestamp': timestamp ?? _time(),
    });
  }

  /// One SDK log line as one `logs` event; never batched. [level] uses the
  /// wire vocabulary (`trace`, `debug`, `info`, `warn`, `error`).
  factory TelnyxV2Fact.logEntry(String level, String message) {
    if (utf8.encode(message).length > 16 * 1024) {
      throw ArgumentError('log_entry.message exceeds the 16 KiB limit');
    }
    return TelnyxV2Fact._({
      'type': 'logEntry',
      'level': level,
      'message': message,
      'timestamp': _time(),
    });
  }

  /// A network change, mapped to the `network_changed` contract event like JS
  /// `networkSnapshot`: an offline host reports `network_type: "none"`, and an
  /// unrecognized type collapses to `unknown` on the bridge. SDK-wide.
  factory TelnyxV2Fact.networkChanged({
    required String networkType,
    required bool online,
    bool initial = false,
    String? effectiveType,
    double? downlinkMbps,
    String? trigger,
    String? connectionType,
    String? timestamp,
    String? callHandle,
  }) {
    if (networkType.isEmpty || utf8.encode(networkType).length > 256) {
      throw ArgumentError('network_changed.network_type is empty or oversized');
    }
    if (effectiveType != null &&
        effectiveType.isNotEmpty &&
        !const {'slow-2g', '2g', '3g', '4g', '5g'}.contains(effectiveType)) {
      throw ArgumentError(
          'network_changed.effective_type is not a known value');
    }
    if (downlinkMbps != null && !downlinkMbps.isFinite) {
      throw ArgumentError('network_changed.downlink_mbps must be finite');
    }
    return TelnyxV2Fact._({
      'type': 'networkChanged',
      'network_type': networkType,
      'online': online,
      'initial': initial,
      if (effectiveType != null && effectiveType.isNotEmpty)
        'effective_type': effectiveType,
      if (downlinkMbps != null) 'downlink_mbps': downlinkMbps,
      if (trigger != null && trigger.isNotEmpty) 'trigger': trigger,
      if (connectionType != null && connectionType.isNotEmpty)
        'connection_type': connectionType,
      // B1: a copy stamped with one active call (JS shared-event fan-out);
      // only the Android bridge reads it.
      if (callHandle != null) 'call_handle': callHandle,
      'timestamp': timestamp ?? _time(),
    });
  }

  /// One `media_permission` answer for a call's own getUserMedia, like JS
  /// `SessionTelemetry.mediaPermission`: [kind] is `microphone` or `camera`,
  /// [afterRecovery] marks the SDK's retry after a denial, and a denial
  /// carries the platform error ([errorName], [errorMessage]) plus the SDK
  /// code ([errorCode], e.g. 42001). Android bridge only (a contract host
  /// event; KMP 0.2.10 has no factory helper for it).
  factory TelnyxV2Fact.mediaPermission(
    String callHandle, {
    required String kind,
    required bool granted,
    bool afterRecovery = false,
    String? errorName,
    String? errorMessage,
    String? errorCode,
    Map<String, Object?>? extra,
    String? timestamp,
  }) {
    if (kind != 'microphone' && kind != 'camera') {
      throw ArgumentError('media_permission.kind must be microphone or camera');
    }
    if (errorCode != null &&
        (errorCode.isEmpty || utf8.encode(errorCode).length > 64)) {
      throw ArgumentError('media_permission.error.code is empty or oversized');
    }
    final hasError = !granted && errorName != null && errorName.isNotEmpty;
    final extraValue = _extra('media_permission', extra);
    return TelnyxV2Fact._({
      'type': 'mediaPermission',
      'call_handle': callHandle,
      'kind': kind,
      'granted': granted,
      'after_recovery': afterRecovery,
      if (hasError)
        'error': {
          'name': _bounded(errorName, 256),
          'message': _bounded(errorMessage ?? '', 4096),
          if (errorCode != null) 'code': errorCode,
        },
      if (extraValue != null) 'extra': extraValue,
      'timestamp': timestamp ?? _time(),
    });
  }

  /// One signaling connect attempt that failed before the socket opened,
  /// like JS `SessionTelemetry.socketEnded` for a socket without `openedAt`:
  /// `socket_failed` with the coded connect error (SocketError, 45001), the
  /// close code (1006: no close frame), the attempt number and whether the
  /// session will retry; [extra] carries `elapsed_ms`, `online` and
  /// `was_clean`. SDK-wide. Android bridge only (a contract host event; KMP
  /// 0.2.10 has no factory helper for it).
  factory TelnyxV2Fact.socketFailed({
    required int attempt,
    required bool willRetry,
    String errorName = 'SocketError',
    String errorMessage =
        'WebSocket closed before the connection was established',
    String errorCode = '45001',
    int? closeCode = 1006,
    Map<String, Object?>? extra,
    String? callHandle,
    String? timestamp,
  }) {
    if (attempt < 1) {
      throw ArgumentError('socket_failed.attempt must be at least 1');
    }
    if (errorCode.isEmpty || utf8.encode(errorCode).length > 64) {
      throw ArgumentError('socket_failed.error.code is empty or oversized');
    }
    final extraValue = _extra('socket_failed', extra);
    return TelnyxV2Fact._({
      'type': 'socketFailed',
      'attempt': attempt,
      'will_retry': willRetry,
      'error': {
        'name': _bounded(errorName, 256),
        'message': _bounded(errorMessage, 4096),
        'code': errorCode,
      },
      if (closeCode != null) 'close_code': closeCode,
      // Like JS, a socket failure observed while a call is live is stamped
      // with that call; the Android bridge maps it onto the call lease.
      if (callHandle != null) 'call_handle': callHandle,
      if (extraValue != null) 'extra': extraValue,
      'timestamp': timestamp ?? _time(),
    });
  }

  /// Truncates [value] to at most [max] UTF-16 units (ASCII-safe bound).
  static String _bounded(String value, int max) =>
      value.length <= max ? value : value.substring(0, max);

  static String _domain(String label, String? value, {int max = 256}) {
    if (value == null || value.isEmpty) {
      throw ArgumentError('$label is required and must not be empty');
    }
    if (value.length > max || utf8.encode(value).length > max) {
      throw ArgumentError('$label exceeds the $max byte limit');
    }
    return value;
  }

  static String? _optionalDomain(String label, String? value, {int max = 256}) {
    if (value == null) return null;
    if (value.isEmpty ||
        value.length > max ||
        utf8.encode(value).length > max) {
      throw ArgumentError('$label is empty or exceeds the $max byte limit');
    }
    return value;
  }

  static double? _duration(String? context, double? ms) {
    if (ms == null) return null;
    if (ms.isNaN || ms.isInfinite || ms < 0) {
      throw ArgumentError('$context.duration_ms must be a nonnegative number');
    }
    return ms;
  }

  static Map<String, Object?>? _extra(
    String? context,
    Map<String, Object?>? extra,
  ) {
    if (extra == null) return null;
    if (extra.isEmpty) return null;
    final encoded = utf8.encode(jsonEncode(extra));
    if (encoded.length > 16 * 1024) {
      throw ArgumentError('$context.extra exceeds the 16 KiB limit');
    }
    for (final key in extra.keys) {
      if (key.isEmpty || key.length > 128) {
        throw ArgumentError('$context.extra keys must be 1..128 characters');
      }
    }
    return Map<String, Object?>.unmodifiable(extra);
  }

  /// One `push_notification` observation: what happened to a push payload.
  /// Only stages with an `os_callback` or `fcm_callback` observation source may
  /// report `received`; a payload forwarded into the SDK starts at
  /// `processing_started`.
  factory TelnyxV2Fact.pushNotification({
    required String stage,
    required String observationSource,
    TelnyxV2PushContext? push,
    String? outcome,
    String? reason,
    double? durationMs,
    String? appState,
    String? observationId,
    Map<String, Object?>? extra,
  }) =>
      TelnyxV2Fact._(
        pushObservationWire('push_notification', 'pushNotification', {
          'stage': _domain('push_notification.stage', stage),
          'observationSource': _domain(
            'push_notification.observation_source',
            observationSource,
          ),
          'push': push?.toWire(),
          'outcome': _optionalDomain('push_notification.outcome', outcome),
          'reason': _optionalDomain('push_notification.reason', reason),
          'durationMs': _duration('push_notification', durationMs),
          'appState': _optionalDomain('push_notification.app_state', appState),
          'observationId': _optionalDomain(
            'push_notification.observation_id',
            observationId,
            max: 128,
          ),
          'extra': _extra('push_notification', extra),
        }),
      );

  /// One `call_notification` observation: how a call was presented on a
  /// notification surface, and what came of it. `instrumentation` is a
  /// declared capability statement, only meaningful for `configured`.
  factory TelnyxV2Fact.callNotification({
    required String stage,
    required String observationSource,
    TelnyxV2PushContext? push,
    String? surface,
    String? uiOwner,
    bool? customUi,
    String? action,
    String? actionId,
    String? outcome,
    String? reason,
    double? durationMs,
    TelnyxV2NotificationInstrumentation? instrumentation,
    String? observationId,
    Map<String, Object?>? extra,
  }) =>
      TelnyxV2Fact._(
        pushObservationWire('call_notification', 'callNotification', {
          'stage': _domain('call_notification.stage', stage),
          'observationSource': _domain(
            'call_notification.observation_source',
            observationSource,
          ),
          'push': push?.toWire(),
          'surface': _optionalDomain('call_notification.surface', surface),
          'uiOwner': _optionalDomain('call_notification.ui_owner', uiOwner),
          'customUi': customUi,
          'action': _optionalDomain('call_notification.action', action),
          'actionId': _optionalDomain('call_notification.action_id', actionId),
          'outcome': _optionalDomain('call_notification.outcome', outcome),
          'reason': _optionalDomain('call_notification.reason', reason),
          'durationMs': _duration('call_notification', durationMs),
          'instrumentation': instrumentation?.toWire(),
          'observationId': _optionalDomain(
            'call_notification.observation_id',
            observationId,
            max: 128,
          ),
          'extra': _extra('call_notification', extra),
        }),
      );

  /// One `push_attachment` observation: whether the SDK attached the call
  /// invite expected behind a push, and whether the actual signaling invite
  /// matched the push metadata. `attemptId` pairs `started` with `result`.
  factory TelnyxV2Fact.pushAttachment({
    required String stage,
    required String observationSource,
    TelnyxV2PushContext? push,
    String? outcome,
    String? reason,
    double? durationMs,
    String? errorCode,
    String? attemptId,
    String? observationId,
    Map<String, Object?>? extra,
  }) =>
      TelnyxV2Fact._(
        pushObservationWire('push_attachment', 'pushAttachment', {
          'stage': _domain('push_attachment.stage', stage),
          'observationSource': _domain(
            'push_attachment.observation_source',
            observationSource,
          ),
          'push': push?.toWire(),
          'outcome': _optionalDomain('push_attachment.outcome', outcome),
          'reason': _optionalDomain('push_attachment.reason', reason),
          'durationMs': _duration('push_attachment', durationMs),
          'errorCode': _optionalDomain('push_attachment.error_code', errorCode),
          'attemptId': _optionalDomain(
            'push_attachment.attempt_id',
            attemptId,
            max: 128,
          ),
          'observationId': _optionalDomain(
            'push_attachment.observation_id',
            observationId,
            max: 128,
          ),
          'extra': _extra('push_attachment', extra),
        }),
      );

  /// One `call_action` observation: an answer, decline or end requested at the
  /// SDK boundary. The result is the normal call_state and call_ended events.
  factory TelnyxV2Fact.callAction({
    required String action,
    required String observationSource,
    TelnyxV2PushContext? push,
    String? interactionSource,
    String? observationId,
    Map<String, Object?>? extra,
  }) =>
      TelnyxV2Fact._(
        pushObservationWire('call_action', 'callAction', {
          'action': _domain('call_action.action', action),
          'observationSource': _domain(
            'call_action.observation_source',
            observationSource,
          ),
          'push': push?.toWire(),
          'interactionSource': _optionalDomain(
            'call_action.interaction_source',
            interactionSource,
          ),
          'observationId': _optionalDomain(
            'call_action.observation_id',
            observationId,
            max: 128,
          ),
          'extra': _extra('call_action', extra),
        }),
      );

  /// One `push_registration` observation: push credential and registration
  /// state as the SDK observes it. Tokens, token hashes and fingerprints are
  /// never recorded in any field.
  factory TelnyxV2Fact.pushRegistration({
    required String state,
    required String observationSource,
    String? provider,
    String? outcome,
    String? reason,
    String? errorCode,
    String? observationId,
    Map<String, Object?>? extra,
  }) =>
      TelnyxV2Fact._(
        pushObservationWire('push_registration', 'pushRegistration', {
          'state': _domain('push_registration.state', state),
          'observationSource': _domain(
            'push_registration.observation_source',
            observationSource,
          ),
          'provider': _optionalDomain('push_registration.provider', provider),
          'outcome': _optionalDomain('push_registration.outcome', outcome),
          'reason': _optionalDomain('push_registration.reason', reason),
          'errorCode':
              _optionalDomain('push_registration.error_code', errorCode),
          'observationId': _optionalDomain(
            'push_registration.observation_id',
            observationId,
            max: 128,
          ),
          'extra': _extra('push_registration', extra),
        }),
      );

  /// One `push_diagnostic` observation: platform-specific, deliberately scoped
  /// push diagnostics. Only genuinely observed diagnostics are emitted; no
  /// kind, outcome or correlation is ever invented.
  factory TelnyxV2Fact.pushDiagnostic({
    required String kind,
    required String observationSource,
    String? outcome,
    String? reason,
    double? durationMs,
    String? errorCode,
    String? action,
    TelnyxV2PushContext? push,
    String? observationId,
    Map<String, Object?>? extra,
  }) =>
      TelnyxV2Fact._(
        pushObservationWire('push_diagnostic', 'pushDiagnostic', {
          'kind': _domain('push_diagnostic.kind', kind),
          'observationSource': _domain(
            'push_diagnostic.observation_source',
            observationSource,
          ),
          'outcome': _optionalDomain('push_diagnostic.outcome', outcome),
          'reason': _optionalDomain('push_diagnostic.reason', reason),
          'durationMs': _duration('push_diagnostic', durationMs),
          'errorCode': _optionalDomain('push_diagnostic.error_code', errorCode),
          'action': _optionalDomain('push_diagnostic.action', action),
          'push': push?.toWire(),
          'observationId': _optionalDomain(
            'push_diagnostic.observation_id',
            observationId,
            max: 128,
          ),
          'extra': _extra('push_diagnostic', extra),
        }),
      );

  /// Common payload layout for the six native-push families: pinned field
  /// names with unset optional fields omitted, an SDK-stamped call handle when
  /// the observation belongs to a known call, and a UTC callback timestamp
  /// captured before any queueing.
  static Map<String, Object?> pushObservationWire(
    String family,
    String type,
    Map<String, Object?> payload,
  ) {
    if (family == 'push_notification' &&
        payload['stage'] == 'received' &&
        payload['observationSource'] !=
            TelnyxV2PushVocabulary.sourceOsCallback &&
        payload['observationSource'] !=
            TelnyxV2PushVocabulary.sourceFcmCallback) {
      throw ArgumentError(
        'push_notification.received requires an OS delivery callback observation_source, not ${payload['observationSource']}',
      );
    }
    // Contract optional fields are omitted, never null; a measured zero or
    // explicit false stays present.
    final wire = <String, Object?>{
      'type': type,
      'timestamp': _time(),
      ...payload,
    }..removeWhere((key, value) => key != 'type' && value == null);
    return wire;
  }
}

/// Owns no telemetry state or socket. An explicit matching immutable configuration adopts a pre-engine native owner.
final class TelnyxV2Client {
  TelnyxV2Client._(this._session, this._channel);
  final String _session;
  final MethodChannel _channel;
  static const _defaultChannel = MethodChannel('com.telnyx/call_report_v2');
  static Future<TelnyxV2Client> configure({
    required String nativeClientKey,
    required String sdkInstanceId,
    required String sdkVersion,
    required String osVersion,
    String environment = 'production',
    String loginType = 'token',
    bool captureOnly = false,
    bool enabled = true,
    MethodChannel channel = _defaultChannel,
  }) async {
    final session = await channel.invokeMethod<String>('configure', {
      'nativeClientKey': nativeClientKey,
      'sdkInstanceId': sdkInstanceId,
      'sdkVersion': sdkVersion,
      'osVersion': osVersion,
      'environment': environment,
      'loginType': loginType,
      'captureOnly': captureOnly,
      'enabled': enabled,
    }).timeout(const Duration(seconds: 3));
    if (session == null) throw StateError('Native V2 owner returned no handle');
    return TelnyxV2Client._(session, channel);
  }

  Future<T?> _invoke<T>(
    String method, [
    Map<String, Object?> fields = const {},
  ]) =>
      _channel.invokeMethod<T>(method,
          {'session': _session, ...fields}).timeout(const Duration(seconds: 3));

  Future<void> configureSip(
    String login,
    String password, {
    String? timestamp,
  }) =>
      _invoke<void>('configureSip', {
        'login': login,
        'password': password,
        'timestamp': timestamp ?? DateTime.now().toUtc().toIso8601String(),
      });
  Future<void> configureAnonymous(
    String targetType,
    String targetId, {
    String? timestamp,
  }) =>
      _invoke<void>('configureAnonymous', {
        'targetType': targetType,
        'targetId': targetId,
        'timestamp': timestamp ?? DateTime.now().toUtc().toIso8601String(),
      });
  Future<void> configureToken(String token, {String? timestamp}) =>
      _invoke<void>('configureToken', {
        'token': token,
        'timestamp': timestamp ?? DateTime.now().toUtc().toIso8601String(),
      });
  Future<String> beginCall(String callId, {bool replace = false}) async {
    final handle = await _invoke<String>('beginCall', {
      'callId': callId,
      'replace': replace,
    });
    if (handle == null) throw StateError('Native V2 call returned no handle');
    return handle;
  }

  /// Announces the login frame the SDK is about to send: the shared bridge
  /// derives `login_started` (and the resume correlation) from it. [rpcId] is
  /// the JSON-RPC id of that login frame; [resumeSessionId] only when the
  /// login resumes a known signaling session.
  Future<void> nextLogin(String? resumeSessionId, String rpcId) =>
      _invoke<void>('nextLogin', {
        'resumeSessionId': resumeSessionId,
        'rpcId': rpcId,
      });

  Future<void> updateSignalingContext({
    required int? generation,
    required String? voiceSdkId,
    required String? serverSessionId,
    required String loginType,
  }) =>
      _invoke<void>('signalingContext', {
        'generation': generation,
        'voiceSdkId': voiceSdkId,
        'serverSessionId': serverSessionId,
        'loginType': loginType,
      });

  /// The platform's downstream bandwidth estimate in megabits per second,
  /// exactly as the platform reported it; null when the platform has no
  /// source (the observation stays absent, never estimated).
  Future<double?> downlink() async {
    try {
      final value = await _invoke<double>('downlink');
      return value;
    } catch (_) {
      return null;
    }
  }

  /// The recording format of the platform's default WebRTC audio device
  /// module (`sampleRate` Hz, `channelCount`), the source of JS
  /// `input_settings.sample_rate`/`channel_count` where the track settings
  /// carry none; null when the platform has no source.
  Future<Map<String, Object?>?> audioInputFormat() async {
    try {
      final value = await _invoke<Object?>('audioInputFormat');
      if (value is! Map) return null;
      return value.cast<String, Object?>();
    } catch (_) {
      return null;
    }
  }

  /// The platform's microphone/camera permission states, exactly as the
  /// platform reports them; null when the platform has no source.
  Future<Map<String, Object?>?> permissions() async {
    try {
      final value = await _invoke<Object?>('permissions');
      if (value is! Map) return null;
      return value.cast<String, Object?>();
    } catch (_) {
      return null;
    }
  }

  Future<void> submit(List<TelnyxV2Fact> facts) {
    if (facts.length > 100) throw ArgumentError('V2 batch exceeds 100 facts');
    final values = facts.map((fact) => fact._value).toList(growable: false);
    if (utf8.encode(jsonEncode(values)).length > 256 * 1024)
      throw ArgumentError('V2 batch exceeds 256 KiB');
    return _invoke<void>('submit', {'facts': values});
  }

  Future<List<String>> capturedFrames() async =>
      (await _invoke<List<Object?>>('capturedFrames') ?? const [])
          .cast<String>();
  Future<void> suspendTelemetry() => _invoke<void>('suspend');
  Future<void> resumeTelemetry() => _invoke<void>('resume');
  Future<void> shutdown() => _invoke<void>('shutdown');
}
