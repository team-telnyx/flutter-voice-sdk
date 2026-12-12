import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:telnyx_kmp/telnyx_kmp.dart';
import 'package:telnyx_webrtc/config.dart';
import 'package:telnyx_webrtc/model/call_termination_reason.dart';
import 'package:telnyx_webrtc/model/connection_status.dart';
import 'package:telnyx_webrtc/model/network_reason.dart';
import 'package:telnyx_webrtc/model/tx_ice_server.dart';
import 'package:telnyx_webrtc/src/ice_server_resolver.dart' as ice_resolver;
import 'package:telnyx_webrtc/model/verto/receive/update_media_response.dart';
import 'package:telnyx_webrtc/model/verto/send/attach_call_message.dart';
import 'package:telnyx_webrtc/peer/peer.dart'
    if (dart.library.html) 'package:telnyx_webrtc/peer/web/peer.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/gateway_state.dart';
import 'package:telnyx_webrtc/model/socket_method.dart';
import 'package:telnyx_webrtc/model/telnyx_socket_error.dart';
import 'package:telnyx_webrtc/model/verto/receive/receive_bye_message_body.dart';
import 'package:telnyx_webrtc/model/verto/receive/received_message_body.dart';
import 'package:telnyx_webrtc/model/verto/receive/ai_conversation_message.dart';
import 'package:telnyx_webrtc/model/transcript_item.dart';
import 'package:telnyx_webrtc/model/verto/send/gateway_request_message_body.dart';
import 'package:telnyx_webrtc/model/verto/send/login_message_body.dart';
import 'package:telnyx_webrtc/model/verto/send/anonymous_login_message.dart';
import 'package:telnyx_webrtc/model/telnyx_message.dart';
import 'package:telnyx_webrtc/tx_socket.dart'
    if (dart.library.js) 'package:telnyx_webrtc/tx_socket_web.dart';
import 'package:telnyx_webrtc/utils/codec_utils.dart';
import 'package:telnyx_webrtc/utils/constants.dart';
import 'package:telnyx_webrtc/utils/logging/custom_logger.dart';
import 'package:telnyx_webrtc/utils/logging/default_logger.dart';
import 'package:telnyx_webrtc/utils/logging/log_collector.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';
import 'package:telnyx_webrtc/utils/logging/log_redactor.dart';
import 'package:telnyx_webrtc/utils/preference_storage.dart';
import 'package:telnyx_webrtc/services/incoming_push_id_store.dart';
import 'package:telnyx_webrtc/services/pending_push_receipt.dart';
import 'package:telnyx_webrtc/utils/version_utils.dart';
import 'package:telnyx_webrtc/utils/websocket_utils.dart';
import 'package:uuid/uuid.dart';
import 'package:flutter/foundation.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/model/jsonrpc.dart';
import 'package:telnyx_webrtc/model/push_notification.dart';
import 'package:telnyx_webrtc/model/verto/send/pong_message_body.dart';
import 'package:telnyx_webrtc/model/verto/send/ringing_ack_message.dart';
import 'package:telnyx_webrtc/model/verto/send/disable_push_body.dart';
import 'package:telnyx_webrtc/model/region.dart';
import 'package:telnyx_webrtc/model/audio_codec.dart';
import 'package:telnyx_webrtc/model/pending_ice_candidate.dart';
import 'package:telnyx_webrtc/utils/candidate_utils.dart';
import 'package:telnyx_webrtc/model/socket_connection_metrics.dart';
import 'package:telnyx_webrtc/model/tx_server_configuration.dart';
import 'package:telnyx_webrtc/model/audio_constraints.dart';
import 'package:telnyx_webrtc/call_manager.dart';
import 'package:telnyx_webrtc/utils/latency_tracker.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error_codes.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error_event.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error_factory.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_warning.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_warning_codes.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_warning_factory.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_warning_event.dart';
import 'package:telnyx_webrtc/src/recovery/call_recovery_monitor.dart';
import 'package:telnyx_webrtc/src/recovery/ice_restart_support.dart';
import 'package:telnyx_webrtc/src/recovery/recovery_signaling.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';
import 'package:telnyx_webrtc/services/request_timeout_tracker.dart';
import 'package:telnyx_webrtc/services/signaling_health_monitor.dart';
import 'package:telnyx_webrtc/utils/v2_session_timeline.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

/// Callback for when the socket receives a message
typedef OnSocketMessageReceived = void Function(TelnyxMessage message);

/// Callback for when the socket receives an error
@Deprecated(
  'Use TelnyxClient.onTelnyxError or the errors stream instead. '
  'Will be removed in v3.0.0',
)
typedef OnSocketErrorReceived = void Function(TelnyxSocketError message);

/// Callback for structured SDK error events (VSDK-415).
///
/// The [event] is either a [TelnyxErrorEvent] (non-recoverable) or a
/// [TelnyxMediaRecoveryErrorEvent] (recoverable inbound media failure). Use
/// [isMediaRecoveryErrorEvent] to discriminate.
typedef OnTelnyxError = void Function(Object event);

/// Callback for structured SDK warning events (VSDK-415).
typedef OnTelnyxWarning = void Function(TelnyxWarningEvent event);

/// Callback for when transcript updates occur
typedef OnTranscriptUpdate = void Function(List<TranscriptItem> transcript);

/// Callback for when connection state changes
typedef OnConnectionStateChanged = void Function(ConnectionStatus status);

/// Callback for when connection metrics are updated
typedef OnConnectionMetricsUpdate = void Function(
    SocketConnectionMetrics metrics);

/// Provides connectivity change events for [TelnyxClient].
typedef ConnectivityChangesProvider = Stream<List<ConnectivityResult>>
    Function();

String? _nonBlankPushToken(String? token) {
  final trimmed = token?.trim();
  return trimmed != null && trimmed.isNotEmpty ? trimmed : null;
}

@visibleForTesting
String? resolvePushWhenActiveAnsweredDeviceToken({
  required String? explicitAnsweredDeviceToken,
  required Config? activeConfig,
}) {
  final explicitToken = _nonBlankPushToken(explicitAnsweredDeviceToken);
  if (explicitToken != null) return explicitToken;

  if (activeConfig?.pushWhenActive == true) {
    return _nonBlankPushToken(activeConfig?.notificationToken);
  }

  return null;
}

UserVariables _pushUserVariables({
  required String? pushDeviceToken,
  required String pushNotificationProvider,
  bool? pushWhenActive,
  bool? pnLateFanout,
  String? pushNotificationEnvironment,
  String? mobileSdkName,
  String? mobileSdkVersion,
}) {
  return UserVariables(
    pushDeviceToken: pushDeviceToken,
    pushNotificationProvider: pushNotificationProvider,
    pushWhenActive: pushWhenActive,
    pnLateFanout: pnLateFanout,
    pushNotificationEnvironment: pushNotificationEnvironment,
    mobileSdkName: mobileSdkName,
    mobileSdkVersion: mobileSdkVersion,
  );
}

/// How a host-app delivery callback handed a push payload to the SDK. Only
/// these two observation sources may report a `received` stage; everything
/// the SDK forwards itself is reported as `processing_started`.
enum PushObservationSource {
  /// A PushKit/CallKit-delivered payload (iOS VoIP push).
  osCallback,

  /// An FCM-delivered payload (Android `onMessage` or background handler).
  fcmCallback,
}

/// Outcome of taking the pending receipts recorded for one call id: `empty`
/// marks an attempt that found no receipt yet, `consumed` marks receipts that
/// were adopted and replayed.
enum _PushReceiptTake { empty, consumed }

/// One observed push delivery: one `telnyx_telemetry_push_id` carried through
/// every SDK observation of that delivery, from payload processing through the
/// resulting call correlation. Fields the SDK never observed stay null and are
/// omitted from the reported payloads.
class _PushDelivery {
  _PushDelivery({
    required this.pushId,
    this.voiceSdkId,
    this.callId,
    this.provider,
    this.channel,
    this.messageKind,
  }) : attemptId = const Uuid().v4();

  /// Stable per-delivery correlation id shared by every observation.
  final String pushId;
  final String? voiceSdkId;
  final String? callId;
  final String? provider;

  /// Push delivery channel as the platform exposes it (`fcm_data` on
  /// Android, `apns_voip` on iOS) when it is known.
  final String? channel;

  /// What the SDK believes the push is about when it processes it as a call.
  final String? messageKind;

  /// Identity pairing `push_attachment.started` with its `result`.
  final String attemptId;

  DateTime? processingStartedAt;
  DateTime? attachmentStartedAt;
  bool processingResulted = false;
  bool attachmentResulted = false;

  /// One complete correlation context for this delivery. Every observation
  /// that carries a push context must carry all of its fields: `push_id`,
  /// `provider`, `channel` and `message_kind`.
  TelnyxV2PushContext get context => TelnyxV2PushContext(
        pushId: pushId,
        provider: provider,
        channel: channel,
        messageKind: messageKind,
      );
}

/// Represents the main entry point for interacting with the Telnyx RTC SDK.
///
/// This class manages the WebSocket connection to the Telnyx backend, handles
/// user authentication, and facilitates call creation and management. It provides
/// methods to connect, disconnect, send and receive calls, and monitor the
/// connection status.
///
/// Callbacks like [onSocketMessageReceived] and [onSocketErrorReceived] must be
/// implemented to handle events and errors from the socket.
class TelnyxClient {
  /// Callback for when the socket receives a message
  late OnSocketMessageReceived onSocketMessageReceived;

  /// Callback for when the socket receives an error
  @Deprecated(
    'Use onTelnyxError or the errors stream instead. '
    'Will be removed in v3.0.0',
  )
  late OnSocketErrorReceived onSocketErrorReceived;

  /// Optional callback for structured SDK error events (VSDK-415).
  ///
  /// Fires *alongside* the legacy [onSocketErrorReceived] — never instead of
  /// it. Receives a [TelnyxErrorEvent] or a [TelnyxMediaRecoveryErrorEvent].
  /// Only invoked when structured errors are enabled via
  /// [Config.enableStructuredErrors] (default true).
  OnTelnyxError? onTelnyxError;

  /// Optional callback for structured SDK warning events (VSDK-415).
  ///
  /// Only invoked when structured errors are enabled via
  /// [Config.enableStructuredErrors] (default true).
  OnTelnyxWarning? onTelnyxWarning;

  /// Callback for when transcript updates occur
  /// Note: this is only relevant for Assistant AI conversations
  OnTranscriptUpdate? onTranscriptUpdate;

  /// Callback for when connection state changes
  OnConnectionStateChanged? onConnectionStateChanged;

  /// Callback for when connection metrics are updated
  OnConnectionMetricsUpdate? onConnectionMetricsUpdate;

  /// The path to the ringtone file (audio to play when receiving a call)
  String _ringtonePath = '';

  /// The path to the ringback file (audio to play when calling)
  String _ringBackpath = '';

  CustomLogger _logger = DefaultLogger();

  PushMetaData? _pushMetaData;
  bool _isAttaching = false;

  /// True while an automatic recovery reconnect (network loss, socket close,
  /// gateway-failure retry or signaling-health reconnect) is pending. Such
  /// reconnects may reattach the previous session (sessid / attach_call /
  /// voice_sdk_id); an explicit connectWith* call by the app starts a fresh
  /// session instead (VSDK-1197).
  bool _reattachRecovery = false;
  bool _debug = false;

  // Stores the last known connectivity result to detect actual changes.
  List<ConnectivityResult>? _previousConnectivityResult;

  /// Last (type, online) pair reported to the V2 Call Report, so identical
  /// connectivity results are not re-recorded (B2: the offline transition —
  /// online -> offline/none — and its recovery are each emitted once).
  (String, bool)? _previousNetworkFact;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  final ConnectivityChangesProvider _connectivityChanges;

  /// Live connectivity check used to classify socket closes as network-driven
  /// (E4); replaceable for tests.
  Future<List<ConnectivityResult>> Function() _connectivityCheck;
  final Set<Timer> _delayedConnectionTimers = <Timer>{};

  /// Set by an abrupt socket close; the next socket open cycles the native
  /// telemetry transport so records queued while it was dead are flushed (E4).
  bool _telemetryRefreshOnOpen = false;
  int _connectionGeneration = 0;
  String? _v2ServerSessionId;

  // Map to track reconnection timers for each call
  final Map<String?, Timer> _reconnectionTimers = {};

  /// Gap #2 offline recovery loop: while offline with a recovering call the
  /// socket is retried like the JS reconnect (each failure is a V2
  /// `socket_failed`), until the network is back or the call gives up.
  bool _offlineRetryActive = false;
  int _offlineRetryAttempts = 0;
  Timer? _offlineRetryTimer;

  /// Delay before offline reconnect attempt `attempt` (1-based); defaults
  /// to the JS backoff with random jitter. Replaceable for tests.
  @visibleForTesting
  Duration Function(int attempt) offlineReconnectDelayFor =
      (attempt) => offlineReconnectDelay(attempt, math.Random().nextDouble());

  /// JS `BaseSession.reconnectDelay`: `min(1000 * 2^(attempt-1), 30000)` ms
  /// plus `floor(delay * 0.25 * (jitter * 2 - 1))` (±25 %), [jitter] in
  /// [0, 1).
  static Duration offlineReconnectDelay(int attempt, double jitter) {
    final base = math.min(1000 * math.pow(2, attempt - 1), 30000).toInt();
    final offset = (base * 0.25 * (jitter * 2 - 1)).floor();
    return Duration(milliseconds: base + offset);
  }

  // Current widget settings from AI conversation
  WidgetSettings? _currentWidgetSettings;

  // Transcript management
  final List<TranscriptItem> _transcript = [];
  final Map<String, StringBuffer> _assistantResponseBuffers = {};

  /// Default constructor for the TelnyxClient
  TelnyxClient({
    ConnectivityChangesProvider? connectivityChanges,
    Future<List<ConnectivityResult>> Function()? connectivityCheck,
    CallReportV2Options callReportV2 = const CallReportV2Options(),
  })  : _connectivityChanges =
            connectivityChanges ?? (() => Connectivity().onConnectivityChanged),
        _connectivityCheck =
            connectivityCheck ?? Connectivity().checkConnectivity {
    // E4: the socket close handler probes connectivity to classify an
    // unannounced socket close as `closed_by network` in the V2 Call Report.
    txSocket.networkLostProbe = _isNetworkLostNow;
    _wireSocketFailureReporting();
    callReportV2Owner = CallReportV2Owner(
      VersionUtils.getSDKVersion(),
      callReportV2,
      signalingHost: txSocket.hostAddress,
    );
    latencyTracker.onCallMilestone = (id, milestone, elapsedMs) {
      final field = const {
        'answer_initiated': 'answer_called_ms',
        'peer_connection_created': 'peer_created_ms',
        'media_devices_acquired': 'media_devices_acquired_ms',
        'peer_setup_complete': 'peer_setup_complete_ms',
        'sdp_negotiation_started': 'sdp_negotiation_started_ms',
        'local_sdp_created': 'sdp_local_created_ms',
        'local_sdp_set': 'local_description_applied_ms',
        'invite_sent': 'sdp_sent_ms',
        'answer_sent': 'sdp_sent_ms',
        'ice_gathering_started': 'ice_gathering_started_ms',
        'first_ice_candidate': 'first_ice_candidate_ms',
        'first_srflx_relay_candidate': 'first_srflx_or_relay_candidate_ms',
        'ice_gathering_complete': 'all_ice_candidates_gathered_ms',
        'remote_side_ringing': 'remote_ringing_ms',
        'call_answered_by_remote': 'remote_answered_ms',
        'remote_sdp_set': 'remote_description_applied_ms',
        'call_active': 'call_active_ms',
        'ice_checking': 'ice_checking_ms',
        'peer_connecting': 'peer_connecting_ms',
        'ice_connected': 'ice_connected_ms',
        'dtls_connected': 'dtls_connected_ms',
        'first_rtp_received': 'first_packet_received_ms',
      }[milestone];
      if (field != null)
        calls[id]?.callReportV2Binding?.timing(field, elapsedMs);
    };
    onSocketMessageReceived = (TelnyxMessage message) {
      switch (message.socketMethod) {
        case SocketMethod.invite:
          {
            GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
              'TelnyxClient :: onSocketMessageReceived  Override this on client side: ${message.message}',
            );
            break;
          }
        case SocketMethod.bye:
          {
            GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
              'TelnyxClient :: onSocketMessageReceived  Override this on client side: ${message.message}',
            );
            break;
          }
        default:
          GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
            'TelnyxClient :: onSocketMessageReceived  Override this on client side: ${message.message}',
          );
      }
      GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
        'TelnyxClient :: onSocketMessageReceived  Override this on client side: ${message.message}',
      );
    };

    _checkReconnection();
  }

  /// Native reporting owner. It is independent of signaling and keeps V1 reports active.
  late final CallReportV2Owner callReportV2Owner;

  /// The latency tracker instance for this client.
  /// Access via `telnyxClient.latencyTracker` to read metrics or set a listener.
  final LatencyTracker latencyTracker = LatencyTracker();

  /// The current instance of [TxSocket] associated with this client
  TxSocket txSocket = TxSocket(DefaultConfig.socketHostAddress);

  bool _closed = true;
  bool _disposed = false;
  bool _latencyTrackerDisposed = false;
  bool _connected = false;
  ConnectionStatus _connectionStatus = ConnectionStatus.disconnected;

  /// The current session ID related to this client
  String sessid = const Uuid().v4();

  /// The call report ID received from voice-sdk-proxy on REGED.
  /// Used for authenticating call report POST requests after call ends.
  String? callReportId;

  /// The WebSocket host URL for deriving the call report endpoint.
  String? _socketHost;

  /// Gets the WebSocket host URL (used for call report endpoint derivation).
  String? get socketHost => _socketHost;

  /// Gets the voice SDK ID received from the server (used for call report headers).
  String? get voiceSdkId => _pushMetaData?.voiceSdkId;

  Timer? _gatewayResponseTimer;
  bool _waitingForReg = true;
  bool _pendingAnswerFromPush = false;

  /// The device token (FCM/APNS) to include when answering a push notification call.
  /// This is stored when handlePushNotification is called and automatically passed
  /// to acceptCall when auto-answering, allowing the backend to identify which
  /// device answered and dismiss the call on other devices.
  String? _answeredDeviceToken;
  bool _pendingDeclineFromPush = false;
  bool _isCallFromPush = false;
  bool _registered = false;
  int _registrationRetryCounter = 0;

  /// Timer for handling push notification answer timeout
  Timer? _pendingAnswerTimeout;

  /// Override value for push answer timeout (used when set via handlePushNotification)
  int? _pushAnswerTimeoutOverride;

  /// Per-delivery native-push telemetry state, keyed like the owner's push
  /// registry (`v:<voice_sdk_id>` first, then `c:<call_id>`).
  final Map<String, _PushDelivery> _pushDeliveries = {};
  String? _pushRegistrationAnnounced;
  _PushDelivery? _activePushAttachment;

  /// Pending background receipts already taken per call id (`empty` marks an
  /// attempt that found nothing, `consumed` a receipt that was replayed), so
  /// the first report of a call adopts the background isolate's push id once.
  final Map<String, _PushReceiptTake> _takenPushReceipts = {};

  /// Push ids whose background receipts were already replayed by this client,
  /// so a delivery observation set is never submitted twice even when the
  /// store hands the same receipt back (a cross-isolate write racing a
  /// consume, or a concurrent take interleaving with a consume). Keyed by
  /// push id and message kind, so an incoming delivery and its missed-call
  /// removal replay separately. FIFO-capped.
  final Set<String> _replayedPushIds = {};

  /// Whether a pending-receipt replay is running; the flush is not reentrant.
  bool _flushingPendingReceipts = false;

  /// Gets the timeout duration for pending answer from push notification
  /// Precedence: handlePushNotification override → Config value → Default (10 seconds)
  Duration get _pushAnswerTimeoutDuration {
    final timeoutMs = _pushAnswerTimeoutOverride ??
        _storedCredentialConfig?.pushAnswerTimeout ??
        _storedTokenConfig?.pushAnswerTimeout ??
        Constants.pushAnswerTimeout;
    return Duration(milliseconds: timeoutMs);
  }

  /// Push provider as the platform exposes it, when it is known. `fcm` on
  /// Android, `apns` on iOS; unknown platforms report no provider.
  String? get _pushProviderName {
    if (kIsWeb) return null;
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        return 'fcm';
      case TargetPlatform.iOS:
        return 'apns';
      default:
        return null;
    }
  }

  /// Push delivery channel as the platform exposes it: `fcm_data` on
  /// Android, `apns_voip` on iOS (the VoIP push channel); unknown platforms
  /// report no channel.
  String? get _pushChannelName {
    switch (_pushProviderName) {
      case 'fcm':
        return TelnyxV2PushVocabulary.channelFcmData;
      case 'apns':
        return TelnyxV2PushVocabulary.channelApnsVoip;
      default:
        return null;
    }
  }

  String? _pushDeliveryKey(String? voiceSdkId, String? callId) {
    if (voiceSdkId != null && voiceSdkId.trim().isNotEmpty) {
      return 'v:$voiceSdkId';
    }
    if (callId != null && callId.trim().isNotEmpty) {
      return 'c:$callId';
    }
    return null;
  }

  /// True when a push delivery's metadata either matches the observed
  /// signaling call id, or never carried one to compare. A metadata call id
  /// that disagrees with the actual signaling invite is a real, observable
  /// correlation failure.
  bool pushMetaDataMatchesCall(PushMetaData metadata, String? callId) {
    final pushed = metadata.callId;
    if (pushed == null || pushed.isEmpty) return true;
    return callId == pushed;
  }

  _PushDelivery? _deliveryFor({
    String? voiceSdkId,
    String? callId,
    String? messageKind,
  }) {
    final key = _pushDeliveryKey(voiceSdkId, callId);
    if (key == null) return null;
    final existing = _pushDeliveries[key];
    if (existing != null) {
      _registerDeliveryCall(existing);
      return existing;
    }
    final pushId = callReportV2Owner.pushIdFor(
      voiceSdkId: voiceSdkId,
      callId: callId,
    );
    if (pushId == null) return null;
    while (_pushDeliveries.length >= 32) {
      _pushDeliveries.remove(_pushDeliveries.keys.first);
    }
    final delivery = _pushDeliveries[key] = _PushDelivery(
      pushId: pushId,
      voiceSdkId: voiceSdkId,
      callId: callId,
      provider: _pushProviderName,
      channel: _pushChannelName,
      messageKind: messageKind,
    );
    if (messageKind == TelnyxV2PushVocabulary.messageKindIncomingCall) {
      // The incoming delivery's push id is the correlation target for any
      // later missed/answered-elsewhere cleanup push of this call, so it is
      // persisted durably at mint time too (the push id may be one adopted
      // from a background receipt — writing again is idempotent).
      unawaited(
        IncomingPushIdStore.recordIncomingPushId(
          callId: callId,
          pushId: pushId,
        ),
      );
    }
    _registerDeliveryCall(delivery);
    return delivery;
  }

  /// Secondary index from the observed signaling call id back to its
  /// delivery, so SDK boundaries reached after the push handoff (attach,
  /// accept, end) still correlate.
  final Map<String, _PushDelivery> _deliveriesByCall = {};

  void _registerDeliveryCall(_PushDelivery delivery) {
    final callId = delivery.callId;
    if (callId == null || callId.isEmpty) return;
    if (identical(_deliveriesByCall[callId], delivery)) return;
    while (_deliveriesByCall.length >= 32) {
      _deliveriesByCall.remove(_deliveriesByCall.keys.first);
    }
    _deliveriesByCall[callId] = delivery;
  }

  /// Looks up an already-tracked delivery without creating one. Call-driven
  /// SDK boundaries that may be unrelated to any push (accept, reject, end)
  /// never invent a push correlation; when the call belongs to a delivery,
  /// its correlation id is reused.
  _PushDelivery? _pushDeliveryOrNull({String? voiceSdkId, String? callId}) {
    if (callId != null && callId.trim().isNotEmpty) {
      final byCall = _deliveriesByCall[callId];
      if (byCall != null) return byCall;
    }
    final key = _pushDeliveryKey(voiceSdkId, callId);
    if (key == null) return null;
    return _pushDeliveries[key];
  }

  /// Observes an answer, decline or end requested at the SDK API boundary for
  /// [callId], correlated to a push delivery only when one is actually
  /// tracked for the call. The result is the normal call_state and call_ended
  /// events; there is no second state machine.
  void _observeSdkCallAction(
    String action, {
    String? callId,
    PushMetaData? metadata,
  }) {
    final delivery = metadata != null
        ? _deliveryFor(
            voiceSdkId: metadata.voiceSdkId,
            callId: metadata.callId ?? callId,
            messageKind: TelnyxV2PushVocabulary.messageKindIncomingCall,
          )
        : _pushDeliveryOrNull(
            voiceSdkId: _pushMetaData?.voiceSdkId,
            callId: callId,
          );
    if (delivery == null) {
      _submitPushObservation(
        TelnyxV2Fact.callAction(
          action: action,
          observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
          interactionSource: TelnyxV2PushVocabulary.interactionSdkApi,
        ),
        callId: callId,
      );
      return;
    }
    _submitPushObservation(
      TelnyxV2Fact.callAction(
        action: action,
        observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
        push: delivery.context,
        interactionSource: TelnyxV2PushVocabulary.interactionSdkApi,
      ),
      callId: delivery.callId,
    );
  }

  /// Submits one typed push observation, attributing it to [callId]'s live
  /// call lease when that call is currently known to this client.
  void _submitPushObservation(TelnyxV2Fact fact, {String? callId}) {
    callReportV2Owner.pushObservation(
      fact,
      call: callId == null ? null : calls[callId]?.callReportV2Binding,
    );
  }

  /// Marks one receipt as replayed for this client, or returns false when its
  /// delivery was already replayed here: a receipt is replayed exactly once
  /// per push id and message kind, whatever brought it back.
  bool _replayableReceipt(PendingPushReceipt receipt) {
    final key = '${receipt.pushId}|${receipt.messageKind}';
    if (_replayedPushIds.length >= 64) {
      _replayedPushIds.remove(_replayedPushIds.first);
    }
    return _replayedPushIds.add(key);
  }

  /// Consumes the pending background receipts recorded for [callId] so the
  /// delivery correlated to that call carries the push id minted by the FCM
  /// background isolate, and replays the receipts' observations with their
  /// original timestamps. Returns true when a receipt was consumed.
  ///
  /// Report hooks call this before they resolve their push context, so the
  /// first observation reported for a call adopts the background receipt's
  /// push id for everything that follows it. The take deletes each entry
  /// before its observations are submitted, and every receipt is replayed at
  /// most once per client: a receipt whose delivery was already replayed
  /// here is not replayed again, whatever brought it back (a concurrent take,
  /// or a background-isolate write landing after a consume).
  Future<bool> _consumePendingPushReceiptsForCall({
    required String? callId,
    String? voiceSdkId,
    PushMetaData? metadata,
  }) async {
    if (callId == null || callId.isEmpty) return false;
    if (_takenPushReceipts[callId] == _PushReceiptTake.consumed) return false;
    if (_takenPushReceipts.length >= 32) {
      _takenPushReceipts.remove(_takenPushReceipts.keys.first);
    }
    _takenPushReceipts[callId] = _PushReceiptTake.empty;
    List<PendingPushReceipt> receipts;
    try {
      receipts = await PendingPushReceiptStore.takeForCall(callId);
    } catch (_) {
      // A store failure (no platform binding in a test, for instance) must
      // never break push handling; the delivery is minted without a replay.
      return false;
    }
    if (receipts.isEmpty) return false;
    _takenPushReceipts[callId] = _PushReceiptTake.consumed;
    for (final receipt in receipts) {
      _adoptReceiptPushId(receipt, metadata: metadata);
    }
    final delivery = _deliveryFor(
      voiceSdkId: metadata?.voiceSdkId ?? receipts.first.voiceSdkId,
      callId: callId,
      messageKind: TelnyxV2PushVocabulary.messageKindIncomingCall,
    );
    if (delivery == null) return false;
    final incomingPushId = await _incomingPushIdForCleanupReceipts(
      callId,
      receipts,
    );
    for (final receipt in receipts) {
      if (_replayableReceipt(receipt)) {
        _replayPendingPushReceipt(
          receipt,
          delivery,
          incomingPushId: incomingPushId,
        );
      }
    }
    return true;
  }

  /// The incoming push id a cleanup receipt's replay must correlate to, or
  /// null when the call has no cleanup receipts or no recorded mapping.
  Future<String?> _incomingPushIdForCleanupReceipts(
    String? callId,
    List<PendingPushReceipt> receipts,
  ) async {
    if (callId == null || callId.isEmpty) return null;
    final isCleanup = receipts.any(
      (receipt) =>
          receipt.messageKind == TelnyxV2PushVocabulary.messageKindMissedCall ||
          receipt.messageKind ==
              TelnyxV2PushVocabulary.messageKindAnsweredElsewhere,
    );
    if (!isCleanup) return null;
    try {
      return await IncomingPushIdStore.incomingPushIdForCall(callId);
    } catch (_) {
      // A store failure must never break push handling; the replay simply
      // carries no correlated incoming push id.
      return null;
    }
  }

  /// The extra a cleanup receipt's replay carries: the correlated incoming
  /// delivery's push id, omitted when the receipt was recorded under the
  /// incoming delivery's own id.
  Map<String, Object?>? _cleanupReceiptExtra(
    PendingPushReceipt receipt,
    String? incomingPushId,
  ) {
    if (incomingPushId == null || incomingPushId.isEmpty) return null;
    if (receipt.messageKind != TelnyxV2PushVocabulary.messageKindMissedCall &&
        receipt.messageKind !=
            TelnyxV2PushVocabulary.messageKindAnsweredElsewhere) {
      return null;
    }
    if (receipt.pushId == incomingPushId) return null;
    return <String, Object?>{extraIncomingPushIdKey: incomingPushId};
  }

  /// Adopts one background receipt's push id for the delivery correlation
  /// keys. With the push [metadata] at hand the receipt keys are adopted
  /// first, falling back to the metadata keys when they disagree; without it
  /// the receipt is the only identity source, so every key a later report can
  /// resolve through gets the same id.
  void _adoptReceiptPushId(
    PendingPushReceipt receipt, {
    PushMetaData? metadata,
  }) {
    if (receipt.messageKind == TelnyxV2PushVocabulary.messageKindIncomingCall) {
      // The incoming receipt's push id is persisted for its call so a later
      // missed/answered-elsewhere cleanup delivery can correlate to it, even
      // when the receipt itself is consumed before any call handling runs.
      unawaited(
        IncomingPushIdStore.recordIncomingPushId(
          callId: receipt.callId ?? metadata?.callId,
          pushId: receipt.pushId,
        ),
      );
    }
    if (metadata != null) {
      callReportV2Owner.adoptPushId(
        pushId: receipt.pushId,
        voiceSdkId: receipt.voiceSdkId ?? metadata.voiceSdkId,
        callId: receipt.callId ?? metadata.callId,
      );
      final sameIdentity = receipt.voiceSdkId == metadata.voiceSdkId &&
          receipt.callId == metadata.callId;
      if (!sameIdentity) {
        callReportV2Owner.adoptPushId(
          pushId: receipt.pushId,
          voiceSdkId: metadata.voiceSdkId,
          callId: metadata.callId,
        );
      }
      return;
    }
    callReportV2Owner.adoptPushId(
      pushId: receipt.pushId,
      voiceSdkId: receipt.voiceSdkId,
      callId: receipt.callId,
    );
    callReportV2Owner.adoptPushId(
      pushId: receipt.pushId,
      callId: receipt.callId,
    );
    if (receipt.voiceSdkId != null) {
      callReportV2Owner.adoptPushId(
        pushId: receipt.pushId,
        voiceSdkId: receipt.voiceSdkId,
      );
    }
  }

  /// Observes the SDK-forwarded push payload handoff. The payload arrived
  /// through a host callback; the SDK can only observe the handoff itself, so
  /// this is `processing_started` under `sdk_entry`, never a fabricated
  /// `received` stage.
  ///
  /// A pending background receipt (recorded by the FCM background isolate) is
  /// consumed first: its push id is adopted for the delivery and the recorded
  /// `received` / notification-presentation observations are replayed with
  /// their original timestamps, so one background delivery is reported exactly
  /// once with one correlation id end to end.
  Future<void> _observePushProcessingStarted(PushMetaData metadata) async {
    await _consumePendingPushReceiptsForCall(
      callId: metadata.callId,
      voiceSdkId: metadata.voiceSdkId,
      metadata: metadata,
    );
    final delivery = _deliveryFor(
      voiceSdkId: metadata.voiceSdkId,
      callId: metadata.callId,
      messageKind: TelnyxV2PushVocabulary.messageKindIncomingCall,
    );
    if (delivery == null) return;
    if (delivery.processingStartedAt != null) return;
    delivery.processingStartedAt = DateTime.now().toUtc();
    _submitPushObservation(
      TelnyxV2Fact.pushNotification(
        stage: TelnyxV2PushVocabulary.stageProcessingStarted,
        observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
        push: delivery.context,
      ),
    );
  }

  /// Replays one consumed background receipt with its original timestamps:
  /// the `received` FCM-callback observation, the notification presentation
  /// request/result for an incoming call, or the missed-call removal request.
  /// Each fact carries the receipt's own recorded delivery context.
  void _replayPendingPushReceipt(
    PendingPushReceipt receipt,
    _PushDelivery delivery, {
    String? incomingPushId,
  }) {
    final context = TelnyxV2PushContext(
      pushId: receipt.pushId,
      provider: receipt.provider,
      channel: receipt.channel,
      messageKind: receipt.messageKind,
    );
    final extra = _cleanupReceiptExtra(receipt, incomingPushId);
    final receivedAt = receipt.receivedAtIso;
    if (receivedAt != null) {
      _submitPushObservation(
        TelnyxV2Fact.pushNotification(
          stage: TelnyxV2PushVocabulary.stageReceived,
          observationSource: TelnyxV2PushVocabulary.sourceFcmCallback,
          push: context,
          appState: 'background',
          extra: extra,
        ).at(receivedAt),
        callId: delivery.callId,
      );
    }
    final requestedAt = receipt.presentationRequestedAtIso;
    if (requestedAt != null) {
      _submitPushObservation(
        TelnyxV2Fact.callNotification(
          stage: TelnyxV2PushVocabulary.stagePresentationRequested,
          observationSource: TelnyxV2PushVocabulary.sourceNotificationApi,
          surface: TelnyxV2PushVocabulary.surfaceAndroidNotification,
          uiOwner: TelnyxV2PushVocabulary.uiOwnerHostApp,
          push: context,
          extra: extra,
        ).at(requestedAt),
        callId: delivery.callId,
      );
    }
    final resultAt = receipt.presentationResultAtIso;
    if (resultAt != null) {
      _submitPushObservation(
        TelnyxV2Fact.callNotification(
          stage: TelnyxV2PushVocabulary.stagePresentationResult,
          observationSource: TelnyxV2PushVocabulary.sourceNotificationApi,
          surface: TelnyxV2PushVocabulary.surfaceAndroidNotification,
          uiOwner: TelnyxV2PushVocabulary.uiOwnerHostApp,
          outcome: (receipt.presentationSucceeded ?? false)
              ? TelnyxV2PushVocabulary.outcomeSucceeded
              : TelnyxV2PushVocabulary.outcomeFailed,
          durationMs: receipt.presentationDurationMs,
          push: context,
          extra: extra,
        ).at(resultAt),
        callId: delivery.callId,
      );
    }
    final removalAt = receipt.removalRequestedAtIso;
    if (removalAt != null) {
      _submitPushObservation(
        TelnyxV2Fact.callNotification(
          stage: TelnyxV2PushVocabulary.stageRemovalRequested,
          observationSource: TelnyxV2PushVocabulary.sourceNotificationApi,
          surface: TelnyxV2PushVocabulary.surfaceAndroidNotification,
          uiOwner: TelnyxV2PushVocabulary.uiOwnerHostApp,
          reason: receipt.removalReason,
          push: context,
          extra: extra,
        ).at(removalAt),
        callId: delivery.callId,
      );
    }
    final removalResultAt = receipt.removalResultAtIso;
    if (removalResultAt != null) {
      _submitPushObservation(
        TelnyxV2Fact.callNotification(
          stage: TelnyxV2PushVocabulary.stageRemovalResult,
          observationSource: TelnyxV2PushVocabulary.sourceNotificationApi,
          surface: TelnyxV2PushVocabulary.surfaceAndroidNotification,
          uiOwner: TelnyxV2PushVocabulary.uiOwnerHostApp,
          outcome: (receipt.removalSucceeded ?? false)
              ? TelnyxV2PushVocabulary.outcomeSucceeded
              : TelnyxV2PushVocabulary.outcomeFailed,
          durationMs: receipt.removalDurationMs,
          push: context,
          extra: extra,
        ).at(removalResultAt),
        callId: delivery.callId,
      );
    }
  }

  /// Observes the outcome of processing one push payload, with the measured
  /// processing duration when `processing_started` was observed for the same
  /// delivery.
  void _observePushProcessingResult({
    required PushMetaData metadata,
    required String outcome,
    String? reason,
  }) {
    final delivery = _deliveryFor(
      voiceSdkId: metadata.voiceSdkId,
      callId: metadata.callId,
      messageKind: TelnyxV2PushVocabulary.messageKindIncomingCall,
    );
    if (delivery == null) return;
    if (delivery.processingResulted) return;
    delivery.processingResulted = true;
    final startedAt = delivery.processingStartedAt;
    final durationMs = startedAt == null
        ? null
        : DateTime.now()
            .toUtc()
            .difference(startedAt)
            .inMilliseconds
            .clamp(0, 1 << 31)
            .toDouble();
    _submitPushObservation(
      TelnyxV2Fact.pushNotification(
        stage: TelnyxV2PushVocabulary.stageProcessingResult,
        observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
        push: delivery.context,
        outcome: outcome,
        reason: reason,
        durationMs: durationMs,
      ),
    );
  }

  /// Reports the SDK's push registration declaration for the active login
  /// configuration, deduplicated per observed state like the native SDKs.
  void _announcePushRegistration(Config config) {
    final provider = _pushProviderName;
    if (provider == null) return;
    if (config.notificationToken == null || config.notificationToken!.isEmpty) {
      return;
    }
    if (_pushRegistrationAnnounced == 'configured') return;
    _pushRegistrationAnnounced = 'configured';
    _submitPushObservation(
      TelnyxV2Fact.pushRegistration(
        state: TelnyxV2PushVocabulary.registrationConfigured,
        observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
        provider: provider,
      ),
    );
  }

  /// Observes an answer/decline/end requested at the SDK boundary while a push
  /// delivery is being processed. Delegates to the shared SDK-boundary
  /// observation with the delivery metadata so the delivery context travels
  /// with the observation.
  void _observePushCallAction(PushMetaData metadata, String action) {
    _observeSdkCallAction(action, metadata: metadata);
  }

  /// Observes the SDK attaching to the call invite expected behind a push.
  /// Only deliveries the SDK can correlate (a call id in the push metadata)
  /// start an attachment attempt, because only those can be verifiably
  /// resolved against the actual signaling invite. The delivery is retained
  /// so the attempt still resolves after the push-handoff metadata is
  /// consumed by the signaling flow.
  void _observePushAttachmentStarted(PushMetaData metadata) {
    final delivery = _deliveryFor(
      voiceSdkId: metadata.voiceSdkId,
      callId: metadata.callId,
      messageKind: TelnyxV2PushVocabulary.messageKindIncomingCall,
    );
    if (delivery == null || delivery.attachmentResulted) return;
    if (delivery.attachmentStartedAt != null) return;
    delivery.attachmentStartedAt = DateTime.now().toUtc();
    _activePushAttachment = delivery;
    _submitPushObservation(
      TelnyxV2Fact.pushAttachment(
        stage: TelnyxV2PushVocabulary.attachmentStarted,
        observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
        push: delivery.context,
        attemptId: delivery.attemptId,
      ),
    );
  }

  /// Resolves the pending attachment attempt against the actual signaling
  /// call id: a matching id succeeds, a mismatched id is a real observable
  /// correlation failure, and no pending attempt observes nothing.
  void _observePushAttachmentArrival(String? attachedCallId) {
    final delivery = _activePushAttachment;
    if (delivery == null) return;
    final matched = pushMetaDataMatchesCall(
      _pushMetadataOf(delivery),
      attachedCallId,
    );
    _observePushAttachmentResult(
      delivery: delivery,
      outcome: matched ? 'succeeded' : 'failed',
      reason: matched ? null : 'call_id_mismatch',
    );
  }

  /// Observes how an attachment attempt resolved against the actual
  /// signaling invite. `duration` is measured only when both stages were
  /// observed in-process; otherwise the value stays unknown.
  void _observePushAttachmentResult({
    required _PushDelivery delivery,
    required String outcome,
    String? reason,
  }) {
    if (delivery.attachmentResulted) return;
    final startedAt = delivery.attachmentStartedAt;
    if (startedAt == null) return;
    delivery.attachmentResulted = true;
    if (identical(_activePushAttachment, delivery)) {
      _activePushAttachment = null;
    }
    final durationMs = DateTime.now()
        .toUtc()
        .difference(startedAt)
        .inMilliseconds
        .clamp(0, 1 << 31)
        .toDouble();
    _submitPushObservation(
      TelnyxV2Fact.pushAttachment(
        stage: TelnyxV2PushVocabulary.attachmentResult,
        observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
        push: delivery.context,
        outcome: outcome,
        reason: reason,
        durationMs: durationMs,
        attemptId: delivery.attemptId,
      ),
    );
  }

  PushMetaData _pushMetadataOf(_PushDelivery delivery) => PushMetaData.fromJson(
        {'voice_sdk_id': delivery.voiceSdkId, 'call_id': delivery.callId},
      );

  /// Controls whether the client should automatically attempt to reconnect
  /// when the socket connection fails or network connectivity is restored.
  /// This value is set from the CredentialConfig or TokenConfig during login.
  bool _autoReconnectLogin = true;

  /// Tracks the number of connection retry attempts made.
  /// This counter is incremented with each reconnection attempt and reset
  /// when a successful connection is established or when the retry limit is reached.
  int _connectRetryCounter = 0;

  /// The current gateway state for the socket connection
  String gatewayState = GatewayState.idle;

  /// A map of all current calls, with the call ID as the key and the [Call] object as the value.
  Map<String, Call> calls = {};

  /// Manages multi-call state: tracks the current active call and held calls.
  ///
  /// Use [callManager] to decide how to handle an incoming call when there is
  /// already an active call (hold+accept, end+accept, or reject).
  final CallManager callManager = CallManager();

  /// A map of pending ICE candidates, with the call ID as the key and a list of candidates as the value.
  /// These candidates are queued and will be processed after the remote description is set.
  final Map<String, List<PendingIceCandidate>> pendingIceCandidates = {};

  /// The current active calls being handled by the TelnyxClient instance
  /// The Map key is the callId [String] and the value is the [Call] instance
  Map<String, Call> activeCalls() {
    return Map.fromEntries(
      calls.entries.where(
        (entry) =>
            entry.value.callState.isActive ||
            entry.value.callState.isDropped ||
            entry.value.callState.isReconnecting,
      ),
    );
  }

  /// Called when a call state changes to active
  /// This will cancel any reconnection timer for the call
  void onCallStateChangedToActive(String? callId) {
    if (callId != null) {
      GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
        'Call $callId state changed to ACTIVE, cancelling reconnection timer',
      );
      _cancelReconnectionTimer(callId);
    }
    // Persist a narrow recovery marker for the current active calls.
    _persistActiveCallsMarker();
  }

  // ── Structured error/warning surface (VSDK-415) ─────────────────────

  /// Whether structured error/warning callbacks are enabled for the current
  /// session. Set from [Config.enableStructuredErrors] during connect.
  bool _enableStructuredErrors = true;

  /// Whether signaling-health recovery is enabled for the current session:
  /// the per-call recovery monitor and the critical-request timeout
  /// reconnect.
  bool _enableSignalingHealthMonitor = true;

  /// The media-permission recovery configuration retained from [Config].
  MediaPermissionsRecoveryConfig? _mediaPermissionsRecovery;

  /// The media-permission recovery configuration for the current session, or
  /// null when disabled. Consumed by the [Peer.createStream] answer path.
  MediaPermissionsRecoveryConfig? get mediaPermissionsRecovery =>
      _mediaPermissionsRecovery;

  /// Former client-wide signaling-health monitor. Recovery now runs per call,
  /// so this is always `null`.
  @Deprecated(
    'Call recovery is per call and is controlled by '
    'enableSignalingHealthMonitor. Always null; will be removed in the next '
    'major version.',
  )
  // ignore: deprecated_member_use_from_same_package
  SignalingHealthMonitor? get healthMonitor => null;

  /// Internal: whether calls run the per-call recovery monitor.
  bool get isCallRecoveryEnabled => _enableSignalingHealthMonitor;

  /// Internal: true while the client-level reconnect flow owns recovery, so
  /// per-call recovery stays passive.
  bool get isRecoveryReconnecting =>
      _connectionStatus == ConnectionStatus.reconnecting;

  /// Internal: signaling freshness and correlated recovery requests used by
  /// the per-call recovery monitor. Not part of the public API.
  late final RecoverySignaling recoverySignaling = RecoverySignaling(
    send: (message) => txSocket.send(message),
  );

  /// Pending recovery reattach requests by call id; completed `true` when the
  /// backend re-attaches that call.
  final Map<String, Completer<bool>> _recoveryReattachWaiters =
      <String, Completer<bool>>{};
  final Map<String, Timer> _recoveryReattachTimers = <String, Timer>{};

  /// Calls whose recovery reattach should use a one-shot relay-only
  /// replacement, based on live candidate evidence.
  final Set<String> _recoveryRelayOverrides = <String>{};

  /// Signaling methods whose request timeout means the socket is unusable.
  static const Set<String> _criticalSignalingMethods = <String>{
    'telnyx_rtc.modify',
    'telnyx_rtc.bye',
    'telnyx_rtc.ping',
  };

  /// Per-request timeout tracker for critical JSON-RPC methods (VSDK-416).
  /// Active only when the health monitor is enabled; null otherwise.
  RequestTimeoutTracker? _requestTimeoutTracker;

  /// The reconnect policy currently applied to health-triggered recovery.
  @visibleForTesting
  bool get autoReconnectLoginForTest => _autoReconnectLogin;

  // ── Stream-based error/warning surface (VSDK-415) ──────────────────

  /// Controller for error events. Typed as [Object] because both
  /// [TelnyxErrorEvent] and [TelnyxMediaRecoveryErrorEvent] flow through it,
  /// matching the [OnTelnyxError] callback signature.
  late final StreamController<Object> _errorStreamController;
  late final StreamController<TelnyxWarningEvent> _warningStreamController;
  bool _streamControllersInitialized = false;

  void _initStreamControllers() {
    if (_streamControllersInitialized) return;
    _errorStreamController = StreamController<Object>.broadcast(sync: true);
    _warningStreamController = StreamController<TelnyxWarningEvent>.broadcast(
      sync: true,
    );
    _streamControllersInitialized = true;
  }

  /// Structured error stream. Mirrors JS SDK's `client.on('telnyx.error', ...)`.
  ///
  /// Emits both [TelnyxErrorEvent] (non-recoverable) and
  /// [TelnyxMediaRecoveryErrorEvent] (recoverable) instances, matching the
  /// [onTelnyxError] callback. Use [isMediaRecoveryErrorEvent] to
  /// discriminate, or the [fatalErrors] / [recoverableErrors] convenience
  /// getters.
  Stream<Object> get errors {
    _initStreamControllers();
    return _errorStreamController.stream;
  }

  /// Structured warning stream. Mirrors JS SDK's `client.on('telnyx.warning', ...)`.
  ///
  /// Provides a Dart-idiomatic API that composes with StreamBuilder, Riverpod,
  /// and Bloc. Events are emitted alongside the [onTelnyxWarning] callback.
  Stream<TelnyxWarningEvent> get warnings {
    _initStreamControllers();
    return _warningStreamController.stream;
  }

  /// Convenience: terminal (fatal, non-recoverable) errors only.
  Stream<TelnyxErrorEvent> get fatalErrors => errors
      .where((e) => e is TelnyxErrorEvent && e.error.fatal)
      .cast<TelnyxErrorEvent>();

  /// Convenience: recoverable (media permission recovery) errors only.
  Stream<TelnyxMediaRecoveryErrorEvent> get recoverableErrors => errors
      .where((e) => e is TelnyxMediaRecoveryErrorEvent)
      .cast<TelnyxMediaRecoveryErrorEvent>();

  /// Captures the enable flags and recovery config from [config] at connect.
  void _applyStructuredConfig(Config config) {
    // A fresh connect is not an explicit logout — re-enable marker persistence.
    _explicitDisconnectInProgress = false;
    if (config.serverConfiguration != null) {
      _applyTelemetryEnvironment(config.serverConfiguration!.environment);
    }
    // Supersede any in-flight explicit-disconnect clear so it cannot erase the
    // recovery data this new session is about to persist (VSDK-418).
    _recoveryEpoch++;
    _enableStructuredErrors = config.enableStructuredErrors;
    _enableSignalingHealthMonitor = config.enableSignalingHealthMonitor;
    _mediaPermissionsRecovery = config.mediaPermissionsRecovery;

    // Apply autoReconnect immediately (?? true) so the health monitor and
    // reconnect logic never read a prior session's stale value before the
    // login message is sent (VSDK-415/416 adversarial hardening).
    _autoReconnectLogin = config.autoReconnect ?? true;

    // Critical-request timeouts force a socket reconnect. Per-call ICE /
    // signaling recovery lives in each Call's recovery monitor.
    if (_enableSignalingHealthMonitor) {
      _requestTimeoutTracker?.cancelAll();
      _requestTimeoutTracker = RequestTimeoutTracker(
        onTimeout: _onRequestTimeout,
      );
    } else {
      _requestTimeoutTracker?.cancelAll();
      _requestTimeoutTracker = null;
    }
  }

  /// A critical request (modify, bye, ping) that times out while a call is
  /// active means the socket is unusable: force a reconnect.
  void _onRequestTimeout(String method, String requestId, int timeoutMs) {
    GlobalLogger().w(
      'Request timeout: $method (id=$requestId) after ${timeoutMs}ms',
    );
    if (!_criticalSignalingMethods.contains(method)) return;
    if (isConnected() && activeCalls().isNotEmpty) {
      _healthSocketDisconnect();
    }
    emitStructuredErrorCode(
      TelnyxErrorCodes.webSocketError,
      message: 'Signaling request $method timed out after ${timeoutMs}ms',
      originalError: 'request_timeout:$method:$requestId:${timeoutMs}ms',
    );
  }

  /// Test seam: deliver a request timeout as the tracker would.
  @visibleForTesting
  void onRequestTimeoutForTest(
    String method,
    String requestId,
    int timeoutMs,
  ) =>
      _onRequestTimeout(method, requestId, timeoutMs);

  /// Test seam: apply the structured-config flags/recovery from [config]
  /// without opening a socket. Mirrors what the connect paths do.
  @visibleForTesting
  void applyStructuredConfigForTest(Config config) =>
      _applyStructuredConfig(config);

  /// Test seam: build a copy of [config] with the region changed to
  /// [Region.auto], preserving every other Config option. Mirrors the
  /// region-fallback path in [_onClose].
  @visibleForTesting
  Config copyConfigWithAutoRegionForTest(Config config) =>
      _copyConfigWithAutoRegion(config);

  /// Central helper: emit a structured [TelnyxErrorEvent] via [onTelnyxError]
  /// and the [errors] stream.
  ///
  /// Respects the [Config.enableStructuredErrors] flag. Never throws — a
  /// failing app callback must not break SDK internals.
  void emitTelnyxError(TelnyxError error, {String? callId}) {
    // The V2 telemetry surface is independent of the application-facing
    // structured-error flag: SDK errors are reported as coded error facts
    // regardless of whether the app listens.
    callReportV2Owner.callError(error, callId: callId);
    if (!_enableStructuredErrors) return;
    _initStreamControllers();
    final event = TelnyxErrorEvent(
      error: error,
      sessionId: sessid,
      callId: callId,
    );
    // Existing callback
    final cb = onTelnyxError;
    if (cb != null) {
      try {
        cb(event);
      } catch (e) {
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).e('onTelnyxError callback threw: $e');
      }
    }
    // Stream emission
    _errorStreamController.add(event);
  }

  /// Central helper: emit a recoverable [TelnyxMediaRecoveryErrorEvent] via
  /// [onTelnyxError] and the [errors] stream.
  void emitTelnyxMediaRecoveryError(TelnyxMediaRecoveryErrorEvent event) {
    if (!_enableStructuredErrors) return;
    _initStreamControllers();
    // Existing callback
    final cb = onTelnyxError;
    if (cb != null) {
      try {
        cb(event);
      } catch (e) {
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).e('onTelnyxError callback threw: $e');
      }
    }
    // Stream emission
    _errorStreamController.add(event);
  }

  /// Central helper: emit a structured [TelnyxWarningEvent] via
  /// [onTelnyxWarning] and the [warnings] stream. Respects the feature flag
  /// and never throws.
  void emitTelnyxWarning(
    TelnyxWarning warning, {
    String? callId,
    String? reason,
    String? source,
  }) {
    // The V2 telemetry surface is independent of the application-facing
    // structured-error flag: quality warnings are reported as call_warning
    // facts regardless of whether the app listens.
    callReportV2Owner.callWarning(warning, callId: callId);
    if (!_enableStructuredErrors) return;
    _initStreamControllers();
    final event = TelnyxWarningEvent(
      warning: warning,
      reason: reason,
      source: source,
      sessionId: sessid,
      callId: callId,
    );
    // Existing callback
    final cb = onTelnyxWarning;
    if (cb != null) {
      try {
        cb(event);
      } catch (e) {
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).e('onTelnyxWarning callback threw: $e');
      }
    }
    // Stream emission
    _warningStreamController.add(event);
  }

  /// Convenience: build a structured warning from [code] and emit it.
  void emitWarningCode(
    int code, {
    String? callId,
    String? reason,
    String? source,
  }) {
    if (!_enableStructuredErrors) return;
    emitTelnyxWarning(
      createTelnyxWarning(code),
      callId: callId,
      reason: reason,
      source: source,
    );
  }

  /// Convenience: build a structured error from [code] and emit it.
  void emitStructuredErrorCode(
    int code, {
    Object? originalError,
    String? message,
    bool? fatal,
    String? callId,
  }) {
    emitTelnyxError(
      createTelnyxError(
        code,
        originalError: originalError,
        message: message,
        fatal: fatal,
      ),
      callId: callId,
    );
  }

  /// Maps a legacy [TelnyxSocketError] (from a server `error` message) onto a
  /// structured error code and emits it alongside the legacy callback.
  void _emitStructuredForSocketError(TelnyxSocketError error) {
    if (!_enableStructuredErrors) return;
    final int code;
    switch (error.errorCode) {
      case TelnyxErrorConstants.credentialErrorCode:
        code = TelnyxErrorCodes.invalidCredentials;
        break;
      case TelnyxErrorConstants.tokenErrorCode:
        code = TelnyxErrorCodes.authenticationRequired;
        break;
      case TelnyxErrorConstants.gatewayFailedErrorCode:
      case TelnyxErrorConstants.gatewayTimeoutErrorCode:
        code = TelnyxErrorCodes.gatewayFailed;
        break;
      default:
        // An unrecognized server error is NOT necessarily a login failure —
        // map it to a generic code and carry the raw server context (VSDK-415).
        code = TelnyxErrorCodes.unexpectedError;
    }
    emitStructuredErrorCode(
      code,
      message: error.errorMessage,
      originalError: 'server error ${error.errorCode}: ${error.errorMessage}',
    );
  }

  // Signaling recovery.

  /// Signaling recovery authority: force a socket reconnect/reattach when
  /// signaling is unhealthy.
  void _healthSocketDisconnect() {
    GlobalLogger(onReport: callReportV2Owner.consoleLog)
        .i('Signaling unhealthy, forcing socket reconnect');
    emitTelnyxWarning(
      createTelnyxWarning(TelnyxWarningCodes.signalingRecoveryRequired),
      reason: 'Signaling unhealthy — reconnecting socket',
      source: 'health_monitor',
    );
    if (_autoReconnectLogin) {
      _reconnectToSocket();
    } else {
      _closeSocketSafely();
    }
  }

  Duration get _recoveryReattachTimeout => Duration(
        milliseconds: _storedCredentialConfig?.reconnectionTimeout ??
            _storedTokenConfig?.reconnectionTimeout ??
            Constants.reconnectionTimeout,
      );

  /// Internal: per-call recovery fallback. Forces one socket
  /// reconnect so the backend re-attaches [callId]; completes `true` when the
  /// ATTACH for [callId] arrives, `false` when reconnecting is not allowed,
  /// the attach does not arrive within the reconnection timeout, or the
  /// client is disconnected first.
  Future<bool> requestRecoveryReattach(String callId) {
    final existing = _recoveryReattachWaiters[callId];
    if (existing != null) return existing.future;
    if (_isTornDown || !_autoReconnectLogin) {
      // No reattach will follow, so evidence armed for it must not outlive
      // this refusal (Android arms the override only for an accepted one).
      _recoveryRelayOverrides.remove(callId);
      return Future.value(false);
    }

    final waiter = Completer<bool>();
    _recoveryReattachWaiters[callId] = waiter;
    _recoveryReattachTimers[callId] = Timer(_recoveryReattachTimeout, () {
      GlobalLogger().w('Recovery reattach timed out for call $callId');
      _completeRecoveryReattach(callId, false);
    });

    emitTelnyxWarning(
      createTelnyxWarning(TelnyxWarningCodes.signalingRecoveryRequired),
      callId: callId,
      reason: 'Call recovery fallback — reconnecting to reattach the call',
      source: 'call_recovery',
    );
    if (!isRecoveryReconnecting) {
      _reconnectToSocket();
    }
    return waiter.future;
  }

  /// Internal: records the selected candidate pair captured when [callId]'s
  /// recovery fell back to reattach. A failed direct VPN path arms a
  /// one-shot relay-only override for the replacement call; anything else
  /// clears it (fail closed). The global config is never changed.
  void recordRecoveryCandidateEvidence(
    String callId,
    CandidateEvidence evidence,
  ) {
    if (shouldForceRelayForEvidence(evidence)) {
      GlobalLogger(onReport: callReportV2Owner.consoleLog).w(
        'Call recovery: direct VPN path failed, replacement call for '
        '$callId will use relay-only ICE once',
      );
      _recoveryRelayOverrides.add(callId);
    } else {
      _recoveryRelayOverrides.remove(callId);
    }
  }

  /// Consumes the one-shot relay override for [callId]. Only the ATTACH for
  /// the call whose recovery armed it receives it (call ids are unique per
  /// call), whichever flow triggered that ATTACH.
  bool _consumeRecoveryRelayOverride(String? callId) =>
      callId != null && _recoveryRelayOverrides.remove(callId);

  /// Internal: drops recovery state kept for [callId] once the call is torn
  /// down, so a relay override cannot outlive its call (Android
  /// `removeFromCalls`).
  void discardCallRecoveryState(String? callId) {
    if (callId == null) return;
    _recoveryRelayOverrides.remove(callId);
  }

  /// Test seam: whether a relay override is armed for [callId].
  @visibleForTesting
  bool hasRecoveryRelayOverrideForTest(String callId) =>
      _recoveryRelayOverrides.contains(callId);

  /// Completes the recovery reattach waiter for [callId], if any. Returns
  /// whether a waiter existed.
  bool _completeRecoveryReattach(String callId, bool reattached) {
    if (!reattached) _recoveryRelayOverrides.remove(callId);
    _recoveryReattachTimers.remove(callId)?.cancel();
    final waiter = _recoveryReattachWaiters.remove(callId);
    if (waiter == null) return false;
    if (!waiter.isCompleted) waiter.complete(reattached);
    return true;
  }

  /// Stops all recovery work on explicit disconnect / disposal.
  void _resetCallRecovery() {
    for (final call in calls.values) {
      call.disposeRecovery();
    }
    for (final callId in _recoveryReattachWaiters.keys.toList()) {
      _completeRecoveryReattach(callId, false);
    }
    _recoveryRelayOverrides.clear();
    recoverySignaling.reset();
  }

  /// Peer-connection ICE failure entry point.
  ///
  /// Called by both the native and web [Peer] implementations. Emits a
  /// structured `peerConnectionFailed` warning. When recovery is enabled the
  /// call's recovery monitor (fed every ICE state by the peer) is the sole
  /// authority, so nothing else runs here. When disabled, the legacy
  /// self-heal applies: a direct ICE restart, but only when the failure
  /// followed a disconnect ([afterDisconnect]).
  void handlePeerIceConnectionFailed(
    String callId, {
    required bool afterDisconnect,
  }) {
    emitWarningCode(
      TelnyxWarningCodes.peerConnectionFailed,
      callId: callId,
      reason: 'ICE connection failed',
      source: 'peer_failure',
    );
    if (isCallRecoveryEnabled) {
      // The call's recovery monitor owns recovery. Do NOT also renegotiate
      // directly (would double-restart).
      return;
    }
    // Legacy self-heal when the monitor is disabled: direct ICE restart, but
    // only when the failure followed a disconnect.
    if (afterDisconnect) {
      calls[callId]?.startLegacyIceRenegotiation();
    }
  }

  /// Peer-connection state failure entry point.
  ///
  /// Emits a structured `peerConnectionFailed` warning. Recovery is owned by
  /// the call's recovery monitor, which the peer feeds directly. Shared by
  /// native and web peers.
  void handlePeerConnectionFailed(String callId) {
    emitWarningCode(
      TelnyxWarningCodes.peerConnectionFailed,
      callId: callId,
      reason: 'Peer connection failed',
      source: 'peer_failure',
    );
  }

  // ── Reconnect / session persistence (VSDK-418) ──────────────────────

  /// Whether an explicit user disconnect/logout is in progress. When true,
  /// active-call marker persistence is suppressed so an explicit clear is not
  /// immediately re-populated. Internal network recovery does NOT set this.
  bool _explicitDisconnectInProgress = false;

  // ── Token expiry warning (VSDK-397) ─────────────────────────────────

  /// Timer for the TOKEN_EXPIRING_SOON warning. Set after tokenLogin when
  /// the login token is a JWT, fired 120 s before expiry. Mirrors JS
  /// BaseSession._tokenExpiryTimeout.
  Timer? _tokenExpiryTimer;
  static const int _tokenExpiryWarningSeconds = 120;

  /// Monotonic epoch bumped on every connect (in [_applyStructuredConfig]).
  ///
  /// An explicit disconnect captures the current epoch and hands it to
  /// [_clearPersistedRecovery]; if a rapid subsequent connect bumps the epoch
  /// before the (asynchronous) clear runs, the clear is superseded and skipped
  /// so it cannot erase the new session's freshly persisted recovery data
  /// (VSDK-418).
  int _recoveryEpoch = 0;

  /// Test-only awaitable that gates [_clearPersistedRecovery] so a deterministic
  /// test can hold an in-flight clear open while a reconnect persists new data.
  /// Null in production (zero overhead).
  @visibleForTesting
  Future<void>? recoveryClearGate;

  /// The recovery marker read at startup, awaiting reattachment after login.
  StoredActiveCalls? _pendingReattach;

  /// The startup recovery marker awaiting reattachment (inspection/testing).
  StoredActiveCalls? get pendingReattach => _pendingReattach;

  /// Defensively read a fresh persisted reconnect session id for URL
  /// injection (VSDK-418; restored on the URL per the VSDK-1319 review —
  /// voice-sdk-proxy routes reconnect/reattach on the `voice_sdk_id` query
  /// param). The value is never INFO-logged and LogCollector redaction keeps
  /// it out of collected logs and call reports. Returns null (leaving the
  /// URL unchanged) on any storage failure or when nothing fresh is stored.
  Future<String?> _resolveReconnectVoiceSdkId() async {
    try {
      return await ReconnectTokenStore.getReconnectSessionId();
    } catch (e) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).w('Failed to read reconnect session id: $e');
      return null;
    }
  }

  /// Whether the current connect is a real reattach of an existing session
  /// (push answer, automatic recovery reconnect with something live to
  /// recover, or a cold start backed by a persisted recovery marker) rather
  /// than a fresh login (VSDK-1197).
  ///
  /// Reattachment requires an explicit recovery signal — a live push answer
  /// or the automatic recovery reconnect flag — plus valid recoverable
  /// call/session evidence (a persisted recovery marker with live calls).
  /// Freshness of the persisted identity only bounds the recovery window; a
  /// timestamp written by every successful REGED is never, on its own,
  /// evidence of a session to reattach (PR #355 review).
  Future<bool> _isReattachConnect() async {
    // A live push answer is an explicit recovery signal on its own.
    if (_isCallFromPush) return true;
    // An automatic recovery reconnect reattaches only when a call is live
    // in memory (VSDK-1197 review: freshness alone is not intent).
    if (_reattachRecovery && calls.isNotEmpty) return true;
    try {
      // Cold start / explicit connect: reattach only when a persisted
      // recovery marker shows live calls to restore.
      final marker = await ReconnectTokenStore.getActiveCallsRecoveryMarker();
      if (marker == null || marker.calls.isEmpty) return false;
      // Freshness only bounds the recovery window (VSDK-1197).
      return await ReconnectTokenStore.isReconnectSessionIdFresh();
    } catch (e) {
      GlobalLogger().w('Failed to check reconnect recovery evidence: $e');
      return false;
    }
  }

  /// Drop the persisted reconnect identity (voice_sdk_id / session id) and
  /// any in-memory push metadata when the caller pins a different region than
  /// the stored one (VSDK-1128 parity): a stale identity would otherwise
  /// re-anchor the new session on the previous region's b2bua-rtc
  /// regardless of the configured region (VSDK-1197).
  Future<void> _dropReconnectIdentityIfRegionChanged(Config config) async {
    try {
      final storedRegion = await ReconnectTokenStore.getReconnectRegion();
      final currentRegion = config.region.value;
      final isLivePushAnswer = _isCallFromPush;
      if (storedRegion != null && storedRegion == currentRegion) return;
      // Legacy identities persisted before the region key existed (and every
      // region change) are dropped deliberately: an identity with an unknown
      // pinned region must not re-anchor the new session on an old gateway
      // (VSDK-1128 parity, PR #355 review).
      await ReconnectTokenStore.clearReconnectIdentity();
      // A genuine push answer keeps its parked gateway: the push carries the
      // live voice_sdk_id the backend expects on the next connection.
      if (!isLivePushAnswer) {
        _pushMetaData = null;
      }
      GlobalLogger().i(
        'Pinned region changed/unknown ($storedRegion -> $currentRegion): '
        'dropped stored reconnect voice_sdk_id/session id (VSDK-1128 parity)',
      );
    } catch (e) {
      GlobalLogger().w('Failed to check persisted reconnect region: $e');
    }
  }

  /// Persist the server-provided voice_sdk_id, current session id, and a
  /// timestamp after a successful registration/login (VSDK-418).
  Future<void> _persistReconnectSession({String? voiceSdkIdOverride}) async {
    try {
      final serverVoiceSdkId = voiceSdkIdOverride ?? voiceSdkId;
      if (serverVoiceSdkId != null && serverVoiceSdkId.isNotEmpty) {
        await ReconnectTokenStore.setReconnectToken(serverVoiceSdkId);
      }
      await ReconnectTokenStore.setReconnectSessionId(sessid);
      final activeConfig = _storedCredentialConfig ?? _storedTokenConfig;
      if (activeConfig != null) {
        await ReconnectTokenStore.setReconnectRegion(activeConfig.region.value);
      }
    } catch (e) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).w('Failed to persist reconnect session: $e');
    }
  }

  /// Test/inspection seam for [_persistReconnectSession].
  @visibleForTesting
  Future<void> persistReconnectSessionForTest() => _persistReconnectSession();

  /// Inspection seam for the in-memory push metadata (VSDK-1197 tests):
  /// verifies the identity is dropped when push handling ends.
  @visibleForTesting
  PushMetaData? get pushMetadataForTest => _pushMetaData;

  /// Test seam for the live push-answer intent flag (VSDK-1197 tests).
  @visibleForTesting
  bool get isCallFromPushForTest => _isCallFromPush;

  /// Build a narrow projection of the current active calls — only the call ID
  /// and custom headers. Never credentials, access tokens, SDP, ICE/TURN data,
  /// media streams, peer objects, or arbitrary call state (VSDK-418 security).
  List<StoredActiveCall> _activeCallProjection() {
    return activeCalls()
        .values
        .where((c) => c.callId != null)
        .map(
          (c) => StoredActiveCall(
            id: c.callId!,
            customHeaders: [Map<String, String>.from(c.customHeaders)],
          ),
        )
        .toList();
  }

  /// Persist (or clear when empty) the active-calls recovery marker (VSDK-418).
  void _persistActiveCallsMarker() {
    if (_explicitDisconnectInProgress) return;
    final projection = _activeCallProjection();
    final currentSessid = sessid;
    unawaited(() async {
      try {
        if (projection.isEmpty) {
          await ReconnectTokenStore.clearActiveCallsRecoveryMarker();
        } else {
          await ReconnectTokenStore.setActiveCallsRecoveryMarker(
            projection,
            currentSessid,
          );
        }
      } catch (e) {
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).w('Failed to persist active-calls marker: $e');
      }
    }());
  }

  /// Whether the cold-start recovery marker has been auto-loaded for this
  /// client instance. Reset only by constructing a new client.
  bool _startupRecoveryMarkerLoaded = false;

  /// Auto-load the persisted active-calls recovery marker exactly once per
  /// client lifetime (cold start), before the first registration completes.
  ///
  /// This makes [_attemptPendingReattach] reachable after REGED on a real
  /// connect path without the app having to invoke
  /// [readRecoveryMarkerAtStartup] manually (VSDK-418). Subsequent in-session
  /// reconnects are no-ops so the client never reattaches against markers it
  /// persisted itself during the current session.
  Future<void> _ensureStartupRecoveryMarkerLoaded() async {
    if (_startupRecoveryMarkerLoaded) return;
    _startupRecoveryMarkerLoaded = true;
    await readRecoveryMarkerAtStartup();
  }

  /// Read a fresh active-calls recovery marker at startup and stash it for a
  /// reattachment attempt once login completes (VSDK-418).
  Future<StoredActiveCalls?> readRecoveryMarkerAtStartup() async {
    try {
      _pendingReattach =
          await ReconnectTokenStore.getActiveCallsRecoveryMarker();
      return _pendingReattach;
    } catch (e) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).w('Failed to read recovery marker at startup: $e');
      return null;
    }
  }

  /// Attempt reattachment for a pending startup marker after login.
  ///
  /// The Flutter SDK reattaches through the existing `attach_call` login flow
  /// (see [SocketMethod.attach]); there is no bespoke Verto reattach RPC. This
  /// method therefore correlates the persisted call IDs against the calls the
  /// backend re-established for the current session: matched calls get their
  /// [Call.recoveredCallId] set; unmatched calls surface a structured
  /// `SESSION_NOT_REATTACHED` (48501) error. The stale marker is always cleared.
  Future<void> _attemptPendingReattach() async {
    final marker = _pendingReattach;
    if (marker == null) return;
    _pendingReattach = null;

    for (final stored in marker.calls) {
      final reestablished = calls[stored.id];
      if (reestablished != null) {
        reestablished.recoveredCallId = stored.id;
      } else {
        emitStructuredErrorCode(
          TelnyxErrorCodes.sessionNotReattached,
          message:
              'Session/call ${stored.id} was not reattached by the backend',
          callId: stored.id,
        );
      }
    }

    try {
      await ReconnectTokenStore.clearActiveCallsRecoveryMarker();
    } catch (e) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).w('Failed to clear stale recovery marker: $e');
    }
  }

  /// Test/inspection seam for [_attemptPendingReattach].
  @visibleForTesting
  Future<void> attemptPendingReattachForTest() => _attemptPendingReattach();

  /// Clear all persisted recovery data. Called on explicit user
  /// disconnect/logout only — never from internal network recovery.
  Future<void> _clearPersistedRecovery(int epoch) async {
    try {
      // Test-only delay hook (null in production).
      final gate = recoveryClearGate;
      if (gate != null) await gate;
      // Superseded by a newer connect → skip so we don't erase its fresh data.
      if (epoch != _recoveryEpoch) return;
      await ReconnectTokenStore.clearAll();
    } catch (e) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).w('Failed to clear persisted recovery data: $e');
    }
  }

  // For instances where the SDP is not contained within ANSWER, but received early via a MEDIA message
  bool _earlySDP = false;

  /// Build the host address with region support
  ///
  /// The reconnect identity (voice_sdk_id) rides on the URL query so
  /// voice-sdk-proxy can route reconnect/reattach (VSDK-1319 review), but it
  /// is never INFO-logged and LogCollector redaction keeps the value out of
  /// collected logs and uploaded call reports.
  String _buildHostAddress(Config config, {String? voiceSdkId}) {
    // Use the configured server URL instead of hardcoded default
    String baseHost = _serverConfiguration.socketUrl;

    // If region is not AUTO, prepend the region to the host
    if (config.region != Region.auto) {
      // Extract the base host from the WebSocket URL
      final uri = Uri.parse(_serverConfiguration.socketUrl);
      final hostWithoutProtocol = uri.host;
      final regionHost = '${config.region.value}.$hostWithoutProtocol';

      // Rebuild the WebSocket URL with the region
      baseHost = '${uri.scheme}://$regionHost:${uri.port}';

      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).i('Using region-specific host: $baseHost');
    }

    // Add voice SDK ID if provided. Only the URL carries it — it is never
    // INFO-logged and stays out of collected logs and call reports via
    // LogCollector redaction (VSDK-1319 review).
    if (voiceSdkId != null) {
      final uri = Uri.parse(baseHost);
      final newUri = uri.replace(queryParameters: {'voice_sdk_id': voiceSdkId});
      baseHost = newUri.toString();
    }

    return baseHost;
  }

  /// Returns [hostAddress] with its `voice_sdk_id` query parameter removed —
  /// for log lines and stored report metadata only. The routing param stays
  /// on the URL used to connect (VSDK-1319 review) but is never INFO-logged
  /// and never reaches uploaded call reports. Falls back to [hostAddress]
  /// when it cannot be parsed as a URI.
  String _logSafeHostAddress(String hostAddress) {
    return LogCollector.stripVoiceSdkIdFromUrl(hostAddress);
  }

  CredentialConfig? _storedCredentialConfig;

  TokenConfig? _storedTokenConfig;

  // Track current config for region fallback
  Config? _currentConfig;
  bool _isRegionFallbackAttempt = false;

  /// The stored [CredentialConfig] for the client - if no stored credential is present, this will be null
  CredentialConfig? get storedCredential => _storedCredentialConfig;

  /// The stored [TokenConfig] for the client - if no stored token is present, this will be null
  TokenConfig? get storedToken => _storedTokenConfig;

  /// Active login configuration used to derive immutable SDK identity.
  Config? get activeConfig => _storedCredentialConfig ?? _storedTokenConfig;

  /// The current widget settings from AI conversation
  WidgetSettings? get currentWidgetSettings => _currentWidgetSettings;

  /// Returns the forceRelayCandidate setting from the current config
  bool getForceRelayCandidate() {
    final config = _storedCredentialConfig ?? _storedTokenConfig;
    return config?.forceRelayCandidate ?? false;
  }

  /// The current server configuration for TURN/STUN servers.
  /// Defaults to production servers.
  TxServerConfiguration _serverConfiguration =
      TxServerConfiguration.production();

  /// Gets the current server configuration.
  TxServerConfiguration get serverConfiguration => _serverConfiguration;

  /// Sets the server configuration for TURN/STUN servers.
  ///
  /// This should be called before connecting to the socket.
  /// Use [TxServerConfiguration.production()] for production servers
  /// or [TxServerConfiguration.development()] for development servers.
  ///
  /// Example:
  /// ```dart
  /// telnyxClient.setServerConfiguration(TxServerConfiguration.development());
  /// ```
  void setServerConfiguration(TxServerConfiguration configuration) {
    _serverConfiguration = configuration;
    _applyTelemetryEnvironment(configuration.environment);
    GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
      'TelnyxClient :: Server configuration updated: ${configuration.socketUrl}',
    );
  }

  /// Keeps the V2 telemetry environment aligned with the signaling
  /// environment: an explicit DEV server selection must never be reported to
  /// the production telemetry environment, and the reverse.
  void _applyTelemetryEnvironment(WebRTCEnvironment environment) {
    callReportV2Owner.setEnvironment(
      environment == WebRTCEnvironment.development
          ? 'development'
          : 'production',
    );
  }

  /// Gets the effective ICE servers for WebRTC peer connections.
  ///
  /// Priority order:
  /// 1. Custom ICE servers from Config (iceServers property)
  /// 2. ICE servers from serverConfiguration (webRTCIceServers property)
  /// 3. Default ICE servers from serverConfiguration
  int get reportingIceServersCount => _getEffectiveIceServers().length;

  /// The effective ICE servers the calls of this client use (defaults
  /// included), as the V2 `call_started` extra reports them.
  List<TxIceServer> get effectiveIceServers => _getEffectiveIceServers();

  bool get reportingCustomIceServers =>
      (_storedCredentialConfig ?? _storedTokenConfig)?.iceServers?.isNotEmpty ==
      true;

  /// V2 Call Report connect chain start (JS SessionTelemetry): the first
  /// connect reports `sdk_creation_started` with the SDK options and the
  /// redacted client options; every connect opens a `session_timings` chain.
  /// Telemetry never breaks the connect.
  void _reportV2ConnectStarted(Config config) {
    try {
      final iceServers = ice_resolver.resolveEffectiveIceServers(
        configIceServers: config.iceServers,
        serverConfig: config.serverConfiguration,
        defaultServerConfig: _serverConfiguration,
      );
      callReportV2Owner
        ..sdkCreationStarted(
          v2SdkOptions(
            config,
            iceServers,
            pushProvider:
                defaultTargetPlatform == TargetPlatform.iOS ? 'apns' : 'fcm',
          ),
          v2RawClientOptions(v2ClientOptionsOf(config)),
        )
        ..connectCalled();
    } catch (error) {
      GlobalLogger(onReport: callReportV2Owner.consoleLog)
          .d('V2 sdk_creation_started skipped: $error');
    }
  }

  List<TxIceServer> _getEffectiveIceServers() {
    final config = _storedCredentialConfig ?? _storedTokenConfig;
    return ice_resolver.resolveEffectiveIceServers(
      configIceServers: config?.iceServers,
      serverConfig: config?.serverConfiguration,
      defaultServerConfig: _serverConfiguration,
    );
  }

  /// Returns whether or not the client is connected to the socket connection
  bool isConnected() {
    return _connected;
  }

  /// Returns the current connection status
  ConnectionStatus getConnectionStatus() {
    return _connectionStatus;
  }

  /// Returns whether or not debug is enabled for the client
  bool isDebug() {
    return _debug;
  }

  /// Returns whether autoReconnect is enabled for the client
  /// When enabled, the client will automatically attempt to reconnect
  /// when the socket connection fails or network connectivity is restored
  bool isAutoReconnectEnabled() {
    return _autoReconnectLogin;
  }

  /// Returns the current connection retry counter
  /// This shows how many reconnection attempts have been made
  int getConnectionRetryCount() {
    return _connectRetryCounter;
  }

  /// Returns the current Gateway state for the socket connection
  String getGatewayStatus() {
    return gatewayState;
  }

  bool get _isTornDown => _closed || _disposed;

  bool _isActiveConnectionGeneration(int generation) {
    return !_isTornDown && generation == _connectionGeneration;
  }

  void _invalidateConnectionGeneration() {
    _connectionGeneration++;
    _v2ServerSessionId = null;
    _cancelDelayedConnectionTimers();
    _isAttaching = false;
  }

  Timer _scheduleConnectionTimer(
    Duration duration,
    void Function() callback, {
    int? generation,
  }) {
    final timerGeneration = generation ?? _connectionGeneration;
    late final Timer timer;
    timer = Timer(duration, () {
      _delayedConnectionTimers.remove(timer);
      if (!_isActiveConnectionGeneration(timerGeneration)) {
        return;
      }

      callback();
    });
    _delayedConnectionTimers.add(timer);
    return timer;
  }

  void _cancelDelayedConnectionTimers() {
    for (final timer in _delayedConnectionTimers) {
      timer.cancel();
    }
    _delayedConnectionTimers.clear();
  }

  bool _prepareForConnection() {
    if (_disposed) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).w('TelnyxClient is disposed and cannot reconnect');
      return false;
    }
    _invalidateConnectionGeneration();
    _invalidateGatewayResponseTimer();
    _closed = false;
    _checkReconnection();
    _reportInitialNetwork();
    return true;
  }

  /// The connectivity stream only reports changes, so the first connect asks
  /// for the current network once and reports it (`initial`) ahead of the
  /// socket facts; the stream's first matching report is then deduplicated.
  void _reportInitialNetwork() {
    if (_previousNetworkFact != null) return;
    callReportV2Owner.initialNetwork(() async {
      if (_previousNetworkFact != null) return null;
      final List<ConnectivityResult> results;
      try {
        results = await _connectivityCheck().timeout(
          const Duration(milliseconds: 1500),
        );
      } catch (_) {
        return null;
      }
      if (_previousNetworkFact != null) return null;
      final fact = _networkFactFor(results);
      _previousNetworkFact = fact;
      return fact;
    });
  }

  void _checkReconnection() {
    if (_disposed || _connectivitySubscription != null) return;

    _connectivitySubscription = _connectivityChanges().listen((
      List<ConnectivityResult> connectivityResult,
    ) {
      if (_isTornDown) return;

      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).i('Connectivity changed: ${connectivityResult.join(", ")}');

      _submitNetworkFact(connectivityResult);

      // On the first emission, just store the initial state and do nothing.
      // This prevents treating the initial status report as a connectivity change.
      if (_previousConnectivityResult == null) {
        _previousConnectivityResult = connectivityResult;
        if (connectivityResult.contains(ConnectivityResult.none)) {
          // The first report of no connectivity IS the loss itself, not an
          // initial status report (E4: airplane mode flipped right after the
          // listener was registered): handle it like any other network loss.
          GlobalLogger(
            onReport: callReportV2Owner.consoleLog,
          ).i('No available network types');
          _handleNetworkLost();
        }
        return;
      }

      // Use sets for comparison as the order of results is not guaranteed.
      final currentSet = Set.of(connectivityResult);
      final previousSet = Set.of(_previousConnectivityResult!);

      // If the connectivity state hasn't changed, there's nothing to do.
      if (setEquals(currentSet, previousSet)) {
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).i('Connectivity state is the same as before, ignoring.');
        return;
      }

      // Update the state for the next change detection.
      _previousConnectivityResult = connectivityResult;

      if (_isAttaching) return;

      if (connectivityResult.contains(ConnectivityResult.none)) {
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).i('No available network types');
        _handleNetworkLost();
        return;
      }

      if (connectivityResult.contains(ConnectivityResult.mobile) ||
          connectivityResult.contains(ConnectivityResult.wifi)) {
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).i('Network available: ${connectivityResult.join(", ")}');
        if (!_isAttaching) {
          _handleNetworkReconnection(NetworkReason.networkSwitch);
        }
      }
    });
  }

  void _cancelConnectivitySubscription() {
    final subscription = _connectivitySubscription;
    if (subscription == null) return;

    unawaited(subscription.cancel());
    _connectivitySubscription = null;
    _previousConnectivityResult = null;
    _previousNetworkFact = null;
  }

  /// Maps a connectivity report to the single V2 `network_changed` fact it
  /// represents and records the transition (B2): an offline report is
  /// `network_type: none, online: false` and a recovery names its trigger, so
  /// the offline transition is emitted like the online side. Deduplicated on
  /// the (type, online) pair; the first observation is marked `initial`.
  void _submitNetworkFact(List<ConnectivityResult> connectivityResult) {
    final (type, online) = _networkFactFor(connectivityResult);
    final previous = _previousNetworkFact;
    if (previous == (type, online)) return;
    _previousNetworkFact = (type, online);
    final trigger = previous == null
        ? 'initial'
        : previous.$2 && !online
            ? 'offline'
            : !previous.$2 && online
                ? 'online'
                : 'connection_change';
    callReportV2Owner.networkChanged(
      networkType: type,
      online: online,
      initial: previous == null,
      trigger: trigger,
    );
  }

  /// Classifies a connectivity report as one (network_type, online) pair for
  /// the V2 Call Report: none/offline, else the best available access type.
  (String, bool) _networkFactFor(List<ConnectivityResult> connectivityResult) {
    if (connectivityResult.contains(ConnectivityResult.none)) {
      return ('none', false);
    }
    if (connectivityResult.contains(ConnectivityResult.wifi)) {
      return ('wifi', true);
    }
    if (connectivityResult.contains(ConnectivityResult.mobile)) {
      return ('cellular', true);
    }
    if (connectivityResult.contains(ConnectivityResult.ethernet)) {
      return ('ethernet', true);
    }
    return ('unknown', true);
  }

  void _closeSocketSafely() {
    try {
      txSocket.close();
    } catch (error) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).e('close() | error closing the WebSocket: $error');
    }
  }

  /// Adopts the server's session id from a login (`logged in`) or gateway
  /// state result, like JS 2.28.2 (`this.sessionid = response.sessid`) and
  /// native Android (`onLoginSuccessful`). The locally generated id is only
  /// a placeholder: a recovery login must present the server's session id
  /// with `attach_call`, otherwise the server opens a new session, reattaches
  /// nothing and the live call never recovers media (OVN-XPV-1 B4).
  void _adoptServerSessionId(Map<dynamic, dynamic> serverResult) {
    final serverSessid = serverResult['sessid'];
    if (serverSessid is! String || serverSessid.isEmpty) return;
    final params = serverResult['params'];
    final isLogin = serverResult['message'] == 'logged in';
    final isGatewayState = params is Map && params['state'] is String;
    if (!isLogin && !isGatewayState) return;
    if (sessid == serverSessid) return;
    GlobalLogger(onReport: callReportV2Owner.consoleLog)
        .i('Adopting server session id');
    sessid = serverSessid;
  }

  /// Reports whether the device currently has no network connectivity, used by
  /// [TxSocket] to classify an unannounced signaling socket close as
  /// `closed_by network` in the V2 Call Report (E4). Prefers a live
  /// connectivity check and falls back to the last reported state.
  Future<bool> _isNetworkLostNow() async {
    try {
      final results = await _connectivityCheck().timeout(
        const Duration(seconds: 2),
        onTimeout: () =>
            _previousConnectivityResult ?? const <ConnectivityResult>[],
      );
      return results.contains(ConnectivityResult.none);
    } catch (_) {
      return (_previousConnectivityResult ?? const <ConnectivityResult>[])
          .contains(ConnectivityResult.none);
    }
  }

  /// E5: reports a failed `getUserMedia` (or otherwise failed media setup) on
  /// [callId] as a coded V2 `error` ([errorCode], default 42003
  /// MEDIA_GET_USER_MEDIA_FAILED; the media classifier passes 42001 for a
  /// denied permission), surfaces it through the structured [onTelnyxError]
  /// path, and tears the call down locally so it does not dangle in the
  /// `new`/`connecting` state without ever reaching signaling.
  void failCallForMediaSetupError(
    String? callId,
    Object error, {
    int errorCode = TelnyxErrorCodes.mediaGetUserMediaFailed,
  }) {
    emitStructuredErrorCode(
      errorCode,
      originalError: error,
      callId: callId,
    );
    final call = callId == null ? null : calls[callId];
    if (call == null) return;
    call.failLocallyForMediaSetupError();
  }

  /// E5: tears [callId] down locally after a failed media setup without
  /// emitting another fact (idempotent); used by the async invite/answer
  /// paths when the coded error has already been reported.
  void endCallForMediaSetupError(String? callId) {
    final call = callId == null ? null : calls[callId];
    if (call == null) return;
    if (call.callState.isDone || call.callState.isDropped) return;
    if (call.callState == CallState.error) return;
    call.failLocallyForMediaSetupError();
  }

  /// Set the custom logger for the SDK
  void setCustomLogger(CustomLogger logger) {
    _logger = logger;
    GlobalLogger.logger = logger;
  }

  /// Set or adjust the log level for the SDK
  void setLogLevel(LogLevel level) {
    _logger.setLogLevel(level);
  }

  /// Get the custom logger for the SDK
  CustomLogger get logger => _logger;

  /// Gets the current conversation transcript
  List<TranscriptItem> get transcript => List.unmodifiable(_transcript);

  /// Clears the conversation transcript
  void clearTranscript() {
    _transcript.clear();
    _assistantResponseBuffers.clear();
    onTranscriptUpdate?.call(_transcript);
  }

  /// Returns a list of audio codecs supported by WebRTC for this device.
  ///
  /// This method queries the native WebRTC RTP sender capabilities API to retrieve
  /// the actual audio codecs supported by the WebRTC library. This lightweight query
  /// uses the platform's built-in codec discovery without creating any peer connections.
  /// The returned codec list matches exactly what WebRTC will use during actual calls.
  ///
  /// **Common codecs** returned include: Opus, PCMU, PCMA, G722, RED, CN, and telephone-event.
  ///
  /// **Usage**:
  /// - Call this method **before** initiating a call to get the list of supported WebRTC codecs
  /// - Use the returned list to construct your preferred codec order
  /// - Pass your preferences to [newInvite] or [acceptCall] via the `preferredCodecs` parameter
  ///
  /// Returns a [Future<List<AudioCodec>>] containing the audio codecs supported by the device.
  /// Returns an empty list if codec detection fails.
  ///
  /// Example:
  /// ```dart
  /// // Query supported codecs before making a call
  /// final supportedCodecs = await telnyxClient.getSupportedAudioCodecs();
  /// print('WebRTC supports: ${supportedCodecs.map((c) => c.mimeType)}');
  ///
  /// // Prefer Opus, then PCMU as fallback
  /// final preferredCodecs = supportedCodecs.where(
  ///   (c) => c.mimeType == 'audio/opus' || c.mimeType == 'audio/PCMU'
  /// ).toList();
  ///
  /// // Use in call
  /// final call = telnyxClient.newInvite(
  ///   'John',
  ///   '+1234567890',
  ///   'sip:destination',
  ///   'state',
  ///   preferredCodecs: preferredCodecs,
  /// );
  /// ```
  Future<List<AudioCodec>> getSupportedAudioCodecs() async {
    try {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).d('Querying WebRTC audio codecs via RTP capabilities');
      // Convert to AudioCodec list
      final codecs = await CodecUtils.getSupportedAudioCodecs();

      GlobalLogger(onReport: callReportV2Owner.consoleLog).d(
        'Retrieved ${codecs.length} audio codecs: ${codecs.map((c) => c.mimeType).toList()}',
      );

      return codecs;
    } catch (e) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).e('Error retrieving supported audio codecs: $e');
      return [];
    }
  }

  /// Helper method to update connection state and notify listener
  void _updateConnectionState(bool connected) {
    if (_connected != connected) {
      _connected = connected;
      _updateConnectionStatus();
    }
  }

  /// Updates the connection status based on current connection and registration states
  void _updateConnectionStatus() {
    ConnectionStatus newStatus;

    if (!_connected) {
      newStatus = ConnectionStatus.disconnected;
    } else if (_connected && !_registered) {
      newStatus = ConnectionStatus.connected;
    } else {
      newStatus = ConnectionStatus.clientReady;
    }

    if (_connectionStatus != newStatus) {
      _connectionStatus = newStatus;
      onConnectionStateChanged?.call(_connectionStatus);
      if (newStatus == ConnectionStatus.clientReady) {
        // A login completed: flush any pending background receipt no call
        // consumed (for example a missed call the main isolate never
        // handled), so the delivery observations are reported even when no
        // call handling runs.
        unawaited(replayPendingPushReceipts());
      }
    }
  }

  void _handleNetworkLost() {
    _updateConnectionState(false);
    // Confirmed offline: JS emits NETWORK_OFFLINE (48001) on the browser
    // `offline` event and native Android on the confirmed drop.
    emitStructuredErrorCode(
      TelnyxErrorCodes.networkOffline,
      message: 'Device is offline',
    );
    for (var call in activeCalls().values) {
      call.callHandler.changeState(
        CallState.dropped.withNetworkReason(NetworkReason.networkLost),
      );
      // Start a reconnection timeout timer for this call
      _startReconnectionTimer(call);
    }
    _startOfflineRecoveryLoop();
  }

  /// Injects the connectivity and retry state [TxSocket] stamps on a V2
  /// `socket_failed` (JS `navigator.onLine` and `hasAutoReconnect()`).
  void _wireSocketFailureReporting() {
    txSocket
      ..onlineNow = (() => !(_previousConnectivityResult ?? const [])
          .contains(ConnectivityResult.none))
      ..socketFailureWillRetry = (() => _offlineRetryActive);
  }

  /// Gap #2: JS keeps reconnecting while offline (each attempt that never
  /// opens is a `socket_failed`). With auto-reconnect and a call to recover,
  /// retry the socket on the JS backoff until the network is back, the call
  /// gives up, or the client reconnects/tears down. The connection
  /// generation is not bumped, so the reconnection timers still give up.
  void _startOfflineRecoveryLoop() {
    if (_offlineRetryActive || !_autoReconnectLogin || _isTornDown) return;
    if (activeCalls().isEmpty) return;
    _offlineRetryActive = true;
    _offlineRetryAttempts = 0;
    _scheduleOfflineRetry(_connectionGeneration);
  }

  void _scheduleOfflineRetry(int generation) {
    _offlineRetryTimer?.cancel();
    _offlineRetryTimer = Timer(
      offlineReconnectDelayFor(_offlineRetryAttempts + 1),
      () => _offlineRetry(generation),
    );
  }

  void _offlineRetry(int generation) {
    _offlineRetryTimer = null;
    if (!_offlineRetryActive) return;
    if (_isTornDown ||
        !_isActiveConnectionGeneration(generation) ||
        activeCalls().isEmpty) {
      _stopOfflineRecoveryLoop();
      return;
    }
    // The previous socket has not closed yet: nothing to reconnect.
    if (txSocket.isOpen) {
      _scheduleOfflineRetry(generation);
      return;
    }
    _offlineRetryAttempts++;
    txSocket
      ..onOpen = () {
        if (!_offlineRetryActive) return;
        // Reachable again: hand over to the regular network-back recovery.
        _handleNetworkReconnection(NetworkReason.networkSwitch);
      }
      ..onMessage = (_) {}
      ..onClose = (int code, String reason) {
        if (!_offlineRetryActive) return;
        // A failed reconnect attempt is a WebSocket error in JS (`ws.onerror`
        // -> WEBSOCKET_ERROR 45002) and native (OkHttp onFailure).
        emitStructuredErrorCode(
          TelnyxErrorCodes.webSocketError,
          message: 'WebSocket connect failed [$code, $reason]',
        );
        _scheduleOfflineRetry(generation);
      }
      ..connect();
  }

  void _stopOfflineRecoveryLoop() {
    _offlineRetryActive = false;
    _offlineRetryTimer?.cancel();
    _offlineRetryTimer = null;
  }

  void _handleNetworkReconnection(NetworkReason reason) {
    _stopOfflineRecoveryLoop();
    // Check for autoReconnect is enabled before attempting network reconnection
    if (!_autoReconnectLogin) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).i('AutoReconnect is disabled, not attempting network reconnection');
      for (var call in activeCalls().values) {
        if (call.callState.isDropped || call.callState.isReconnecting) {
          call.markRecoveryExhaustedForReporting();
        }
        call.callHandler.changeState(
          CallState.dropped.withNetworkReason(NetworkReason.networkLost),
        );
        call.endCall();
      }
      return;
    }

    GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
      'Handling network reconnection (reason: $reason, autoReconnect: $_autoReconnectLogin)',
    );
    // The client reconnect owns recovery for a path change. The
    // replacement call runs on the new path, so relay evidence captured on
    // the old one is retired (iOS resets it on every reconnect).
    for (final call in calls.values) {
      call.recoveryMonitor?.onNetworkPathChanged();
    }
    _recoveryRelayOverrides.clear();
    _reconnectToSocket();

    for (var call in activeCalls().values) {
      if (call.callState.isDropped) {
        call.callHandler.changeState(
          CallState.reconnecting.withNetworkReason(reason),
        );

        // Start a reconnection timeout timer for this call
        _startReconnectionTimer(call);
      }
    }
  }

  /// Starts a reconnection timer for a call
  /// If the call is still in RECONNECTING state after the timeout,
  /// it will be marked as DROPPED
  void _startReconnectionTimer(Call call) {
    // Cancel any existing timer for this call
    _cancelReconnectionTimer(call.callId);

    GlobalLogger(
      onReport: callReportV2Owner.consoleLog,
    ).i('Starting reconnection timer for call ${call.callId}');
    final connectionGeneration = _connectionGeneration;

    // Create a new timer
    _reconnectionTimers[call.callId] = Timer(
      Duration(
        milliseconds: _storedCredentialConfig?.reconnectionTimeout ??
            _storedTokenConfig?.reconnectionTimeout ??
            Constants.reconnectionTimeout,
      ),
      () {
        if (!_isActiveConnectionGeneration(connectionGeneration)) return;

        // Check if the call is still in the reconnecting state
        if (calls.containsKey(call.callId)) {
          GlobalLogger(
            onReport: callReportV2Owner.consoleLog,
          ).i('Reconnection timeout for call ${call.callId}');

          // Recovery gave up: the recovering call ends `network_lost` with
          // the RECOVERY_ON_TIMER_EXPIRE cause (not a local hangup).
          if (call.callState.isDropped || call.callState.isReconnecting) {
            call.markRecoveryExhaustedForReporting();
          }

          // Change the call state to dropped
          call.callHandler.changeState(
            CallState.dropped.withNetworkReason(NetworkReason.networkLost),
          );

          // End the call
          call.endCall();
        }
        // Remove the timer from the map
        _reconnectionTimers.remove(call.callId);
        if (activeCalls().isEmpty) _stopOfflineRecoveryLoop();
      },
    );
  }

  /// Cancels the reconnection timer for a call
  void _cancelReconnectionTimer(String? callId) {
    if (callId != null && _reconnectionTimers.containsKey(callId)) {
      _reconnectionTimers[callId]?.cancel();
      _reconnectionTimers.remove(callId);
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).i('Cancelled reconnection timer for call $callId');
    }
  }

  void _cancelReconnectionTimers() {
    _stopOfflineRecoveryLoop();
    for (final timer in _reconnectionTimers.values) {
      timer.cancel();
    }
    _reconnectionTimers.clear();
  }

  /// Starts the timeout timer for pending answer from push notification
  void _startPendingAnswerTimeout() {
    // Cancel any existing timeout
    _cancelPendingAnswerTimeout();

    GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
      'Starting pending answer timeout (${_pushAnswerTimeoutDuration.inSeconds}s)',
    );

    _pendingAnswerTimeout = Timer(_pushAnswerTimeoutDuration, () {
      if (_isTornDown) return;

      _handlePendingAnswerTimeout();
    });
  }

  /// Cancels the pending answer timeout timer
  void _cancelPendingAnswerTimeout() {
    if (_pendingAnswerTimeout != null) {
      _pendingAnswerTimeout?.cancel();
      _pendingAnswerTimeout = null;
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).i('Cancelled pending answer timeout');
    }
  }

  void _disposeLatencyTracker() {
    if (_latencyTrackerDisposed) return;

    latencyTracker.dispose();
    _latencyTrackerDisposed = true;
  }

  /// Processes and queues the ICE candidate for the specified call.
  ///
  /// [callId] The ID of the call this candidate belongs to
  /// [sdpMid] The SDP media identifier
  /// [sdpMLineIndex] The SDP media line index
  /// [candidateString] The normalized candidate string
  void _processAndQueueCandidate(
    String callId,
    String sdpMid,
    int sdpMLineIndex,
    String candidateString,
  ) {
    final call = calls[callId];
    if (call != null) {
      // Create pending ICE candidate and queue it instead of immediately adding
      // Note: We don't enhance the candidate string here because remoteIceParameters
      // won't be available until after the remote description is set in onAnswerReceived
      final pendingCandidate = PendingIceCandidate(
        callId: callId,
        sdpMid: sdpMid,
        sdpMLineIndex: sdpMLineIndex,
        candidateString: candidateString,
        enhancedCandidateString:
            candidateString, // Store original for now, will enhance later
      );

      // Add to pending candidates map
      final candidates = pendingIceCandidates.putIfAbsent(callId, () => [])
        ..add(pendingCandidate);
      GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
        'Queued ICE candidate for call $callId. Total queued: ${candidates.length}',
      );
    } else {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).w('No call found for ID: $callId');
    }
  }

  /// Processes any queued ICE candidates after remote description is set.
  ///
  /// [callId] The ID of the call whose candidates should be processed
  void _processQueuedIceCandidates(String callId) {
    final call = calls[callId];
    if (call == null) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).w('No call found for ID: $callId when processing queued candidates');
      return;
    }

    final candidates = pendingIceCandidates[callId];
    if (candidates == null || candidates.isEmpty) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).i('No queued ICE candidates to process for call $callId');
      return;
    }

    GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
      'Processing ${candidates.length} queued ICE candidates for call $callId',
    );

    // Process each queued candidate
    for (final candidate in candidates) {
      try {
        if (call.peerConnection != null) {
          call.peerConnection!.handleRemoteCandidate(
            candidate.callId,
            candidate.enhancedCandidateString,
            candidate.sdpMid,
            candidate.sdpMLineIndex,
          );
          GlobalLogger(
            onReport: callReportV2Owner.consoleLog,
          ).i('Successfully processed queued candidate for call $callId');
        } else {
          GlobalLogger(onReport: callReportV2Owner.consoleLog).w(
            'Peer connection is null for call $callId, cannot process candidate',
          );
        }
      } catch (e) {
        GlobalLogger(onReport: callReportV2Owner.consoleLog).e(
          'Error processing queued candidate for call $callId: ${e.toString()}',
        );
      }
    }

    // Clear the processed candidates
    pendingIceCandidates.remove(callId);
    GlobalLogger(
      onReport: callReportV2Owner.consoleLog,
    ).i('Cleared processed candidates for call $callId');
  }

  /// Handles the timeout when no INVITE is received after accepting from push
  void _handlePendingAnswerTimeout() {
    if (_isTornDown) return;

    GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
      'Pending answer timeout expired - no INVITE received within ${_pushAnswerTimeoutDuration.inSeconds} seconds',
    );

    final pendingAttachment = _activePushAttachment;
    if (pendingAttachment != null) {
      _observePushAttachmentResult(
        delivery: pendingAttachment,
        outcome: 'failed',
        reason: 'invite_timeout',
      );
    }

    // Reset the pending answer flag
    _pendingAnswerFromPush = false;

    // Create termination reason for originator cancel
    final terminationReason = CallTerminationReason(
      cause: 'ORIGINATOR_CANCEL',
      causeCode: 487,
      sipCode: 487,
      sipReason: 'Request Terminated',
    );

    // Use call ID from push metadata, or generate a timeout-specific ID
    final callId = _pushMetaData?.callId ?? 'timeout-${const Uuid().v4()}';

    final byeMessage = ReceiveByeMessage(
      jsonrpc: JsonRPCConstant.jsonrpc,
      id: 0,
      method: SocketMethod.bye,
      params: ReceiveByeParams(
        callID: callId,
        sipCode: terminationReason.sipCode,
        causeCode: terminationReason.causeCode,
        cause: terminationReason.cause,
        sipReason: terminationReason.sipReason,
      ),
    );

    final byeMessageJson = jsonEncode(byeMessage.toJson());
    GlobalLogger(
      onReport: callReportV2Owner.consoleLog,
    ).i('Sending BYE message due to pending answer timeout: $byeMessageJson');

    final receivedMessage = ReceivedMessage(
      jsonrpc: JsonRPCConstant.jsonrpc,
      id: byeMessage.id,
      method: byeMessage.method,
      byeParams: byeMessage.params,
    );

    // Send the BYE message through the normal message flow
    final message = TelnyxMessage(
      socketMethod: SocketMethod.bye,
      message: receivedMessage,
    );
    onSocketMessageReceived.call(message);

    // Clear the timeout timer reference
    _pendingAnswerTimeout = null;

    // Push handling ended without an answered call: drop the in-memory push
    // identity and push intent so a later fresh login never reuses the push's
    // voice_sdk_id (VSDK-1197, PR #355 review).
    _isCallFromPush = false;
    _pushMetaData = null;

    GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
      'Pending answer timeout handled - call terminated with ORIGINATOR_CANCEL',
    );
  }

  /// Handles an incoming push notification to initiate a call flow.
  ///
  /// This method connects the client and logs in using the provided configuration,
  /// preparing it to receive an incoming call invitation. It should be called when
  /// your application receives a push notification from Telnyx.
  ///
  /// **Note:** Do not call [connectWithCredential] or [connectWithToken] separately
  /// if you are using this method, as it handles the connection process internally.
  ///
  /// - [pushMetaData]: The metadata received from the push notification.
  /// - [credentialConfig]: The credential configuration for login (if using credentials).
  /// - [tokenConfig]: The token configuration for login (if using a token).
  Future<void> handlePushNotification(
    PushMetaData pushMetaData,
    CredentialConfig? credentialConfig,
    TokenConfig? tokenConfig,
  ) async {
    GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
      'TelnyxClient.handlePushNotification: Called. PushMetaData: ${jsonEncode(pushMetaData.toJson())}',
    );

    await _observePushProcessingStarted(pushMetaData);

    if (credentialConfig == null && tokenConfig == null) {
      // Without a config the socket would open but never log in, so the
      // server never re-delivers the parked INVITE and (for an answer) the
      // pending-answer timeout later ends the call. Fail loudly instead.
      GlobalLogger(onReport: callReportV2Owner.consoleLog).e(
        'TelnyxClient.handlePushNotification: no CredentialConfig or '
        'TokenConfig provided - cannot log in to handle push for call '
        '${pushMetaData.callId}; ignoring it',
      );
      _observePushProcessingResult(
        metadata: pushMetaData,
        outcome: TelnyxV2PushVocabulary.outcomeRejected,
        reason: 'missing_login_config',
      );
      return;
    }

    if (pushMetaData.isDecline == true) {
      // The call is being declined: consume the stored push handoff for this
      // call so a later launch cannot re-handle the already-declined
      // delivery. Both isolates share this decline path.
      await clearPushMetaDataForCall(pushMetaData.callId);
      GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
        'TelnyxClient.handlePushNotification: Decline case - using simplified decline logic with decline_push parameter',
      );
      _observePushProcessingResult(metadata: pushMetaData, outcome: 'accepted');
      _observePushCallAction(pushMetaData, 'decline');
      // For decline, we use a simplified approach: connect, login with decline_push=true, then disconnect
      _connectWithCallBack(pushMetaData, () {
        if (credentialConfig != null) {
          _credentialLoginWithDecline(credentialConfig);
        } else if (tokenConfig != null) {
          _tokenLoginWithDecline(tokenConfig);
        }
      });
      return;
    }

    // For accept and normal cases, use the existing logic
    _isCallFromPush = true;
    if (pushMetaData.callId != null) {
      _observePushAttachmentStarted(pushMetaData);
    }
    if (pushMetaData.isAnswer == true) {
      GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
        'TelnyxClient.handlePushNotification: _pendingAnswerFromPush will be set to true',
      );
      _pendingAnswerFromPush = true;
      // Store the device token for use when auto-answering
      // This allows the backend to dismiss the call on other devices
      _answeredDeviceToken =
          credentialConfig?.notificationToken ?? tokenConfig?.notificationToken;
      GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
        'TelnyxClient.handlePushNotification: Stored answeredDeviceToken: ${_answeredDeviceToken != null ? "[present]" : "null"}',
      );
      // Start the timeout timer for pending answer
      _startPendingAnswerTimeout();
    } else {
      GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
        'TelnyxClient.handlePushNotification: _pendingAnswerFromPush remains false',
      );
    }
    _observePushProcessingResult(metadata: pushMetaData, outcome: 'accepted');

    _connectWithCallBack(pushMetaData, () {
      if (credentialConfig != null) {
        credentialLogin(credentialConfig);
      } else if (tokenConfig != null) {
        tokenLogin(tokenConfig);
      }
    });
  }

  /// Internal method for credential login with decline_push parameter
  void _credentialLoginWithDecline(CredentialConfig config) {
    GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
      'TelnyxClient._credentialLoginWithDecline: Sending login with decline_push=true',
    );
    final uuid = const Uuid().v4();
    // Resume the V2 telemetry transport for this login exactly like the
    // regular credentialLogin does: the app's pause-disconnect suspended it,
    // and without this the decline's frames (push events, call_action
    // decline, socket_closed) queue against a suspended sender and are
    // dropped by the post-decline disconnect (W22-FL-PUSHDECLINE).
    // nextLogin precedes configureSip because login_started is emitted BY
    // the configure call (KMP API C3).
    callReportV2Owner
      ..nextLogin(null, uuid)
      ..configureSip(config.sipUser, config.sipPassword);
    _reportPushDeclineEnded();
    final user = config.sipUser;
    final password = config.sipPassword;
    final notificationToken = config.notificationToken;
    UserVariables? notificationParams;

    notificationParams = _pushUserVariables(
      pushDeviceToken: notificationToken,
      pushNotificationProvider:
          defaultTargetPlatform == TargetPlatform.android ? 'android' : 'ios',
      // Only emit login-level opt-in flags when the caller has explicitly
      // set pushWhenActive to true; preserve the legacy wire payload shape
      // for callers who never set the flag (Android/iOS opt-in parity).
      pushWhenActive: config.pushWhenActive ? true : null,
      pnLateFanout: config.pushWhenActive ? true : null,
      // VSUP-278: forward the configurable APNs/FCM environment so release
      // builds signed with a development entitlement advertise the correct
      // push_notification_environment on the wire.
      pushNotificationEnvironment: config.pushNotificationEnvironment,
      mobileSdkName: config.effectiveSdkName,
      mobileSdkVersion: config.effectiveSdkVersion,
    );

    final loginParams = LoginParams(
      sdkInstanceId: callReportV2Owner.sdkInstanceId,
      login: user,
      passwd: password,
      loginParams: {'decline_push': 'true'},
      sessionId: sessid,
      userVariables: notificationParams,
      userAgent: VersionUtils.getUserAgent(),
      mobileSdkName: config.effectiveSdkName,
      mobileSdkVersion: config.effectiveSdkVersion,
    );
    final loginMessage = LoginMessage(
      id: uuid,
      method: SocketMethod.login,
      params: loginParams,
      jsonrpc: JsonRPCConstant.jsonrpc,
    );

    final String jsonLoginMessage = jsonEncode(loginMessage);
    txSocket.send(jsonLoginMessage);

    // Disconnect after sending the decline login message. The decline is
    // applied by the server from the login message itself, but the V2
    // telemetry queue (push events, call_action decline, call_ended rejected,
    // socket_closed) is drained asynchronously: disconnect() suspends the
    // telemetry owner first and a subsequent shutdown rejects and clears
    // whatever is still queued, so a bare disconnect 1 s after open drops the
    // decline's terminal frames (W17-FL-PUSHDECLINE, call
    // 892f7242-fbea-410d-a12f-18cc75714216: device seq 45-82 emitted, backend
    // instance 77945a0d stopped at 41). Wait for a bounded flush, then go.
    _scheduleConnectionTimer(const Duration(milliseconds: 1000), () async {
      GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
        'TelnyxClient._credentialLoginWithDecline: Disconnecting after decline login',
      );
      await awaitCallReportV2Flush();
      disconnect();
    });
  }

  /// Reports the pushed call that is being declined from the notification as
  /// an inbound V2 call that ended `rejected` (CALL_REJECTED) before answer.
  /// The decline-push path never creates a [Call], so without this the
  /// callee leg has only push events: no callee call record on the backend
  /// (direction "") and no `call_ended` (W22-FL-PUSHDECLINE, parity with
  /// native Android/iOS). Queued after the login's transport configure, so it
  /// is drained by the bounded flush before the decline disconnect.
  void _reportPushDeclineEnded() {
    final metadata = _pushMetaData;
    final callId = metadata?.callId;
    if (metadata == null || callId == null || callId.isEmpty) return;
    final v2 = callReportV2Owner.beginCall(
      callId,
      outbound: false,
      iceServersCount: 0,
      customIceServers: false,
      callerNumber: metadata.callerNumber,
      callerName: metadata.callerName,
    );
    if (!v2.beginEnd()) return;
    v2.ended(
      reason: 'local_hangup',
      lastState: CallState.ringing,
      answered: false,
      durationMs: 0,
      termination: const CallTerminationReason(
        cause: 'CALL_REJECTED',
        causeCode: 21,
      ),
      initiator: 'push:decline',
    );
  }

  /// Internal method for token login with decline_push parameter
  void _tokenLoginWithDecline(TokenConfig config) {
    GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
      'TelnyxClient._tokenLoginWithDecline: Sending login with decline_push=true',
    );
    final uuid = const Uuid().v4();
    // See _credentialLoginWithDecline: resume the V2 telemetry transport.
    // nextLogin precedes configureToken because login_started is emitted BY
    // the configure call (KMP API C3).
    callReportV2Owner
      ..nextLogin(null, uuid)
      ..configureToken(config.sipToken);
    _reportPushDeclineEnded();
    final token = config.sipToken;
    final notificationToken = config.notificationToken;
    UserVariables? notificationParams;

    notificationParams = _pushUserVariables(
      pushDeviceToken: notificationToken,
      pushNotificationProvider:
          defaultTargetPlatform == TargetPlatform.android ? 'android' : 'ios',
      // Only emit login-level opt-in flags when the caller has explicitly
      // set pushWhenActive to true; preserve the legacy wire payload shape
      // for callers who never set the flag (Android/iOS opt-in parity).
      pushWhenActive: config.pushWhenActive ? true : null,
      pnLateFanout: config.pushWhenActive ? true : null,
      // VSUP-278: forward the configurable APNs/FCM environment so release
      // builds signed with a development entitlement advertise the correct
      // push_notification_environment on the wire.
      pushNotificationEnvironment: config.pushNotificationEnvironment,
      mobileSdkName: config.effectiveSdkName,
      mobileSdkVersion: config.effectiveSdkVersion,
    );

    final loginParams = LoginParams(
      sdkInstanceId: callReportV2Owner.sdkInstanceId,
      loginToken: token,
      loginParams: {'decline_push': 'true'},
      userVariables: notificationParams,
      sessionId: sessid,
      userAgent: VersionUtils.getUserAgent(),
      mobileSdkName: config.effectiveSdkName,
      mobileSdkVersion: config.effectiveSdkVersion,
    );
    final loginMessage = LoginMessage(
      id: uuid,
      method: SocketMethod.login,
      params: loginParams,
      jsonrpc: JsonRPCConstant.jsonrpc,
    );

    final String jsonLoginMessage = jsonEncode(loginMessage);
    txSocket.send(jsonLoginMessage);

    // Disconnect after sending the decline login message, after a bounded V2
    // flush: same reasoning as _credentialLoginWithDecline — disconnect()
    // suspends the telemetry owner and a shutdown rejects the still-queued
    // decline's terminal frames, so the flush must complete first.
    _scheduleConnectionTimer(const Duration(milliseconds: 1000), () async {
      GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
        'TelnyxClient._tokenLoginWithDecline: Disconnecting after decline login',
      );
      await awaitCallReportV2Flush();
      disconnect();
    });
  }

  /// How long a stored push handoff stays processable at launch. The stored
  /// metadata exists so one isolate can hand a push to another (background
  /// accept intent, launch handling); once it ages out, the call invite it
  /// pointed at is no longer joinable.
  static const Duration pushMetadataStaleAfter = Duration(seconds: 60);

  /// Sets the push metadata for the client and saves it to the shared preferences
  /// The [isAnswer] flag is used to determine if the push notification indicates that we should answer the pending invite
  /// The [isDecline] flag is used to determine if the push notification indicates that we should decline the pending invite
  static void setPushMetaData(
    Map<String, dynamic> pushMetaData, {
    bool isAnswer = false,
    bool isDecline = false,
  }) {
    final Map<String, dynamic> metaData = jsonDecode(pushMetaData['metadata']);
    metaData['isAnswer'] = isAnswer;
    metaData['isDecline'] = isDecline;
    metaData['push_received_at_ms'] = DateTime.now().millisecondsSinceEpoch;
    PreferencesStorage.saveMetadata(jsonEncode(metaData));
  }

  /// Gets the push metadata for the client, or null when the stored handoff is
  /// missing or older than [pushMetadataStaleAfter]: the call invite it
  /// pointed at is no longer joinable, so it is dropped (and cleared) instead
  /// of being re-handled at launch.
  static Future<Map<String, dynamic>?> getPushData() async {
    final pushData = await PreferencesStorage.getMetaData();
    if (pushData == null) return null;
    final receivedAtMs = pushData['push_received_at_ms'];
    if (receivedAtMs is int) {
      final ageMs = DateTime.now().millisecondsSinceEpoch - receivedAtMs;
      if (ageMs > pushMetadataStaleAfter.inMilliseconds) {
        GlobalLogger().i(
          'Ignoring stored push metadata older than '
          '${pushMetadataStaleAfter.inSeconds}s (age: ${ageMs}ms)',
        );
        clearPushMetaData();
        return null;
      }
    }
    return pushData;
  }

  /// Records the receipt of one push delivery observed by the FCM background
  /// isolate.
  ///
  /// The FCM background isolate sees the OS delivery callback but owns no
  /// reporting client, so it records the delivery id, the receipt time and the
  /// notification presentation timing; the main isolate replays the
  /// observation through its reporting owner when [handlePushNotification]
  /// first processes that call's push. Only ids and timestamps are persisted.
  /// Set [provider]/[channel] to the delivery service (`'fcm'` / `'fcm_data'`)
  /// and [messageKind] to what the push is about (`'incoming_call'` /
  /// `'missed_call'`); the missed-call push carries its
  /// [removalRequestedAt]/[removalReason]/[removalResultAt] instead of
  /// presentation timing. Pass an already-pending delivery's push id so the
  /// removal stays correlated to that delivery.
  static Future<void> recordBackgroundPushReceipt({
    required String pushId,
    String? voiceSdkId,
    String? callId,
    String? messageKind,
    String? provider,
    String? channel,
    DateTime? receivedAt,
    DateTime? presentationRequestedAt,
    DateTime? presentationResultAt,
    bool? presentationSucceeded,
    double? presentationDurationMs,
    DateTime? removalRequestedAt,
    String? removalReason,
    DateTime? removalResultAt,
    bool? removalSucceeded,
    double? removalDurationMs,
  }) async {
    final kind = messageKind ?? TelnyxV2PushVocabulary.messageKindIncomingCall;
    if (kind == TelnyxV2PushVocabulary.messageKindIncomingCall) {
      // The mapping is persisted before the receipt: a cleanup push that
      // correlates to this delivery must find its incoming push id even when
      // the process dies between the two writes.
      await IncomingPushIdStore.recordIncomingPushId(
        callId: callId,
        pushId: pushId,
      );
    }
    return PendingPushReceiptStore.record(
      PendingPushReceipt(
        pushId: pushId,
        voiceSdkId: voiceSdkId,
        callId: callId,
        messageKind: kind,
        provider: provider,
        channel: channel,
        receivedAtIso: receivedAt?.toUtc().toIso8601String(),
        presentationRequestedAtIso:
            presentationRequestedAt?.toUtc().toIso8601String(),
        presentationResultAtIso:
            presentationResultAt?.toUtc().toIso8601String(),
        presentationSucceeded: presentationSucceeded,
        presentationDurationMs: presentationDurationMs,
        removalRequestedAtIso: removalRequestedAt?.toUtc().toIso8601String(),
        removalReason: removalReason,
        removalResultAtIso: removalResultAt?.toUtc().toIso8601String(),
        removalSucceeded: removalSucceeded,
        removalDurationMs: removalDurationMs,
        recordedAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  /// The push id of the pending incoming-call receipt for [callId], without
  /// consuming anything, or null when none is pending. Lets the background
  /// isolate record a missed-call removal under the delivery's id.
  static Future<String?> pendingIncomingPushIdForCall(String? callId) {
    return PendingPushReceiptStore.pendingIncomingPushIdForCall(callId);
  }

  /// Replays every pending background receipt no call has consumed: the
  /// delivery observations (received, notification presentation, missed-call
  /// removal) recorded by the FCM background isolate while no call handling
  /// ran. Entries are grouped by call id so each call's observations share one
  /// correlation id; every entry is deleted before its observations are
  /// submitted.
  ///
  /// Hosts call this on the next CallKit event, app resume, or FCM message
  /// observed by the main isolate, and the SDK also flushes pending entries
  /// when a login reaches `clientReady`.
  Future<void> replayPendingPushReceipts() async {
    if (_flushingPendingReceipts) return;
    _flushingPendingReceipts = true;
    try {
      final Map<String, List<PendingPushReceipt>> pending;
      try {
        pending = await PendingPushReceiptStore.takeAll();
      } catch (_) {
        // A store failure (no platform binding in a test, for instance) must
        // never break push handling; nothing is replayed.
        return;
      }
      if (pending.isEmpty) return;
      for (final callId in pending.keys) {
        final receipts = pending[callId]!;
        final hasIncoming = receipts.any(
          (receipt) =>
              receipt.messageKind ==
              TelnyxV2PushVocabulary.messageKindIncomingCall,
        );
        // Adopt the background isolate's push id before any delivery is
        // resolved: resolving first would mint a fresh id that adoption can
        // no longer replace, splitting one delivery across two push ids.
        for (final receipt in receipts) {
          _adoptReceiptPushId(receipt);
        }
        final delivery = _deliveryFor(
          voiceSdkId: receipts.first.voiceSdkId,
          callId: callId,
          messageKind: hasIncoming
              ? TelnyxV2PushVocabulary.messageKindIncomingCall
              : receipts.first.messageKind,
        );
        if (delivery == null) continue;
        final incomingPushId = await _incomingPushIdForCleanupReceipts(
          callId,
          receipts,
        );
        for (final receipt in receipts) {
          if (_replayableReceipt(receipt)) {
            _replayPendingPushReceipt(
              receipt,
              delivery,
              incomingPushId: incomingPushId,
            );
          }
        }
      }
    } finally {
      _flushingPendingReceipts = false;
    }
  }

  /// Clears the push metadata for the client
  static void clearPushMetaData() {
    PreferencesStorage.saveMetadata('');
  }

  /// Consumes the stored push handoff when it belongs to [callId], or holds
  /// no call id at all; a stored handoff for a different call is kept. A
  /// decline consumes the handoff for that delivery only, so a later launch
  /// cannot re-handle the already-declined call while another call's pending
  /// accept intent survives.
  static Future<bool> clearPushMetaDataForCall(String? callId) async {
    final stored = await PreferencesStorage.getMetaData();
    if (stored == null) return false;
    final storedCallId = stored['call_id'];
    final matches = callId == null ||
        callId.isEmpty ||
        storedCallId == null ||
        storedCallId == callId;
    if (!matches) {
      PreferencesStorage.saveMetadata(jsonEncode(stored));
      return false;
    }
    PreferencesStorage.saveMetadata('');
    return true;
  }

  /// Create a socket connection for
  /// communication with the Telnyx backend
  void _connectWithCallBack(
    PushMetaData? pushMetaData,
    OnOpenCallback openCallback,
  ) {
    if (!_prepareForConnection()) return;
    final connectionGeneration = _connectionGeneration;

    GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
      'TelnyxClient._connectWithCallBack: Called. PushMetaData: ${pushMetaData?.toJson()}',
    );
    if (pushMetaData != null) {
      _pushMetaData = pushMetaData;
    }
    try {
      // voice_sdk_id stays on the URL so voice-sdk-proxy can route
      // reconnect/reattach (VSDK-1319 review) but is never INFO-logged;
      // LogCollector redaction keeps the value out of collected logs and
      // call reports.
      final String? voiceSdkId = pushMetaData?.voiceSdkId;
      if (voiceSdkId != null) {
        txSocket.hostAddress =
            '${_serverConfiguration.socketUrl}?voice_sdk_id=$voiceSdkId';
        GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
          'TelnyxClient._connectWithCallBack: connecting to WebSocket with reconnect routing',
        );
      } else {
        txSocket.hostAddress = _serverConfiguration.socketUrl;
        GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
          'TelnyxClient._connectWithCallBack: connecting to WebSocket $_serverConfiguration.socketUrl',
        );
      }
      _wireSocketFailureReporting();
      txSocket
        ..callReportV2Owner = callReportV2Owner
        ..onOpen = () {
          if (!_isActiveConnectionGeneration(connectionGeneration)) {
            return;
          }
          _closed = false;
          _updateConnectionState(true);
          GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
            'TelnyxClient._connectWithCallBack (via _onOpen): Web Socket is now connected',
          );
          _onOpen();
          openCallback.call();
        }
        ..onMessage = (dynamic data) {
          if (!_isActiveConnectionGeneration(connectionGeneration)) return;
          _onMessage(data);
        }
        ..onClose = (int closeCode, String closeReason) {
          if (!_isActiveConnectionGeneration(connectionGeneration)) return;
          GlobalLogger(
            onReport: callReportV2Owner.consoleLog,
          ).i('Closed [$closeCode, $closeReason]!');
          _updateConnectionState(false);
          final wasClean = WebSocketUtils.isCleanClose(closeCode, closeReason);
          _onClose(wasClean, closeCode, closeReason);
        }
        ..onPing = (SocketConnectionMetrics metrics) {
          if (!_isActiveConnectionGeneration(connectionGeneration)) return;
          onConnectionMetricsUpdate?.call(metrics);
        }
        ..connect();
    } catch (e, string) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).e('${e.toString()} :: $string');
      _updateConnectionState(false);
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).e('WebSocket $_serverConfiguration.socketUrl error: $e');
    }
  }

  /// Wires the [txSocket] callbacks for the given [connectionGeneration] and
  /// opens the connection to [hostAddress]. Shared by the token and credential
  /// connect paths. [onOpenLogin] performs the appropriate login once open;
  /// [updateStateOnClose] preserves the historical per-path close behavior.
  void _wireSocketAndConnect({
    required int connectionGeneration,
    required String hostAddress,
    required void Function() onOpenLogin,
    required String onOpenLogTag,
    required bool updateStateOnClose,
  }) {
    txSocket.hostAddress = hostAddress;
    // The call-report host (and the INFO connect log) must not carry the
    // reconnect-identity query (VSDK-1319 review): the routing param stays
    // on the URL itself, never in reports or logs.
    _socketHost = _logSafeHostAddress(hostAddress);
    GlobalLogger(
      onReport: callReportV2Owner.consoleLog,
    ).i('connecting to WebSocket ${_logSafeHostAddress(hostAddress)}');
    _wireSocketFailureReporting();
    txSocket
      ..callReportV2Owner = callReportV2Owner
      ..onOpen = () {
        if (!_isActiveConnectionGeneration(connectionGeneration)) {
          return;
        }
        _closed = false;
        _updateConnectionState(true);
        _isRegionFallbackAttempt =
            false; // Reset fallback flag on successful connection
        GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
          '$onOpenLogTag (via _onOpen): Web Socket is now '
          'connected',
        );
        latencyTracker.markRegistrationMilestone(
          LatencyTracker.milestoneSocketConnected,
        );
        _onOpen();
        onOpenLogin();
      }
      ..onMessage = (dynamic data) {
        if (!_isActiveConnectionGeneration(connectionGeneration)) return;
        _onMessage(data);
      }
      ..onClose = (int closeCode, String closeReason) {
        if (!_isActiveConnectionGeneration(connectionGeneration)) return;
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).i('Closed [$closeCode, $closeReason]!');
        if (updateStateOnClose) {
          _updateConnectionState(false);
        }
        final wasClean = WebSocketUtils.isCleanClose(closeCode, closeReason);
        _onClose(wasClean, closeCode, closeReason);
      }
      ..onPing = (SocketConnectionMetrics metrics) {
        if (!_isActiveConnectionGeneration(connectionGeneration)) return;
        onConnectionMetricsUpdate?.call(metrics);
      }
      ..connect();
  }

  /// Connects to the WebSocket using the provided [tokenConfig]
  void connectWithToken(TokenConfig tokenConfig) {
    if (!_prepareForConnection()) return;
    final connectionGeneration = _connectionGeneration;

    // Store current config for potential fallback
    _currentConfig = tokenConfig;
    _applyStructuredConfig(tokenConfig);
    _reportV2ConnectStarted(tokenConfig);
    // Auto-load the cold-start recovery marker so reattach can fire after REGED
    // without the app calling readRecoveryMarkerAtStartup manually (VSDK-418).
    unawaited(_ensureStartupRecoveryMarkerLoaded());

    // Start registration latency tracking
    latencyTracker.startRegistrationTracking();

    // First check if there is a custom logger set within the config - if so, we set it here
    _logger = tokenConfig.customLogger ?? DefaultLogger();
    GlobalLogger.logger = _logger;
    GlobalLogger(
      onReport: callReportV2Owner.consoleLog,
    ).i('TelnyxClient.connectWithToken: Attempting to connect.');

    // Now that a logger is set, we can set the log level
    _logger
      ..setLogLevel(tokenConfig.logLevel)
      ..log(LogLevel.info, 'connect()')
      ..log(
        LogLevel.info,
        'connecting to WebSocket $_serverConfiguration.socketUrl',
      );
    // Defensively read a fresh persisted reconnect session id (VSDK-418) and
    // inject it as voice_sdk_id before the initial connection — but only for
    // a real reattach (push answer, recovery reconnect, or a cold start
    // inside the 90 s window). Fresh logins stay clean so the configured
    // region decides the gateway (VSDK-1197). The URL param is never
    // INFO-logged and is stripped from collected logs and uploaded call
    // reports (VSDK-1319 review).
    unawaited(() async {
      await _dropReconnectIdentityIfRegionChanged(tokenConfig);
      final String? resolvedVoiceSdkId = await _isReattachConnect()
          ? (_pushMetaData?.voiceSdkId ?? await _resolveReconnectVoiceSdkId())
          : null;
      if (!_isActiveConnectionGeneration(connectionGeneration)) return;
      try {
        final hostAddress = _buildHostAddress(
          tokenConfig,
          voiceSdkId: resolvedVoiceSdkId,
        );
        _wireSocketAndConnect(
          connectionGeneration: connectionGeneration,
          hostAddress: hostAddress,
          onOpenLogin: () => tokenLogin(tokenConfig),
          onOpenLogTag: 'TelnyxClient.connectWithToken',
          updateStateOnClose: true,
        );
      } catch (e) {
        GlobalLogger(onReport: callReportV2Owner.consoleLog).e(e.toString());
        _updateConnectionState(false);
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).e('WebSocket $_serverConfiguration.socketUrl error: $e');
        // Structured WebSocket connect failure (VSDK-415).
        emitStructuredErrorCode(
          TelnyxErrorCodes.webSocketConnectionFailed,
          originalError: e,
        );
      }
    }());
  }

  /// Connects to the WebSocket using the provided [CredentialConfig]
  void connectWithCredential(CredentialConfig credentialConfig) {
    if (!_prepareForConnection()) return;
    final connectionGeneration = _connectionGeneration;

    // Store current config for potential fallback
    _currentConfig = credentialConfig;
    _applyStructuredConfig(credentialConfig);
    _reportV2ConnectStarted(credentialConfig);
    // Auto-load the cold-start recovery marker so reattach can fire after REGED
    // without the app calling readRecoveryMarkerAtStartup manually (VSDK-418).
    unawaited(_ensureStartupRecoveryMarkerLoaded());

    // Start registration latency tracking
    latencyTracker.startRegistrationTracking();

    // First check if there is a custom logger set within the config - if so, we set it here
    // Use custom logger if provided or fallback to default.
    _logger = credentialConfig.customLogger ?? DefaultLogger();
    GlobalLogger.logger = _logger;
    GlobalLogger(
      onReport: callReportV2Owner.consoleLog,
    ).i('TelnyxClient.connectWithCredential: Attempting to connect.');

    // Now that a logger is set, we can set the log level
    _logger
      ..setLogLevel(credentialConfig.logLevel)
      ..log(LogLevel.info, 'connect()');
    // Defensively read a fresh persisted reconnect session id (VSDK-418) and
    // inject it as voice_sdk_id before the initial connection — but only for
    // a real reattach (push answer, recovery reconnect, or a cold start
    // inside the 90 s window). Fresh logins stay clean so the configured
    // region decides the gateway (VSDK-1197). The URL param is never
    // INFO-logged and is stripped from collected logs and uploaded call
    // reports (VSDK-1319 review).
    unawaited(() async {
      await _dropReconnectIdentityIfRegionChanged(credentialConfig);
      final String? resolvedVoiceSdkId = await _isReattachConnect()
          ? (_pushMetaData?.voiceSdkId ?? await _resolveReconnectVoiceSdkId())
          : null;
      if (!_isActiveConnectionGeneration(connectionGeneration)) return;
      try {
        final hostAddress = _buildHostAddress(
          credentialConfig,
          voiceSdkId: resolvedVoiceSdkId,
        );
        _wireSocketAndConnect(
          connectionGeneration: connectionGeneration,
          hostAddress: hostAddress,
          onOpenLogin: () => credentialLogin(credentialConfig),
          onOpenLogTag: 'TelnyxClient.connectWithCredential',
          updateStateOnClose: false,
        );
      } catch (e) {
        GlobalLogger(onReport: callReportV2Owner.consoleLog).e(e.toString());
        _updateConnectionState(false);
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).e('WebSocket $_serverConfiguration.socketUrl error: $e');
        // Structured WebSocket connect failure (VSDK-415).
        emitStructuredErrorCode(
          TelnyxErrorCodes.webSocketConnectionFailed,
          originalError: e,
        );
      }
    }());
  }

  @Deprecated(
    'Use connect with token or credential login i.e connectWithCredential(..) or connectWithToken(..)',
  )

  /// Connects to the WebSocket with a previously provided [Config]
  void connect() {
    GlobalLogger(onReport: callReportV2Owner.consoleLog).i('connect()');
    if (isConnected()) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).i('WebSocket $_serverConfiguration.socketUrl is already connected');
      return;
    }
    if (!_prepareForConnection()) return;
    final connectionGeneration = _connectionGeneration;

    // Reapply the structured-error / health-monitor / media-recovery config
    // from the stored config so a bare reconnect stays consistent with the
    // last connectWith* call (VSDK-415/416/418).
    if (_currentConfig != null) {
      _applyStructuredConfig(_currentConfig!);
    }

    GlobalLogger(
      onReport: callReportV2Owner.consoleLog,
    ).i('connecting to WebSocket $_serverConfiguration.socketUrl');
    try {
      if (_pushMetaData != null) {
        // voice_sdk_id stays on the URL for proxy routing (VSDK-1319 review)
        // but is never INFO-logged; LogCollector redaction keeps the value
        // out of collected logs and call reports.
        txSocket.hostAddress =
            '${_serverConfiguration.socketUrl}?voice_sdk_id=${_pushMetaData?.voiceSdkId}';
        GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
          'connecting to WebSocket with reconnect routing',
        );
      } else {
        txSocket.hostAddress = _serverConfiguration.socketUrl;
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).i('connecting to WebSocket $_serverConfiguration.socketUrl');
      }
      _wireSocketFailureReporting();
      txSocket
        ..callReportV2Owner = callReportV2Owner
        ..onOpen = () {
          if (!_isActiveConnectionGeneration(connectionGeneration)) {
            return;
          }
          _closed = false;
          _updateConnectionState(true);
          GlobalLogger(
            onReport: callReportV2Owner.consoleLog,
          ).i('Web Socket is now connected');
          _onOpen();
        }
        ..onMessage = (dynamic data) {
          if (!_isActiveConnectionGeneration(connectionGeneration)) return;
          _onMessage(data);
        }
        ..onClose = (int closeCode, String closeReason) {
          if (!_isActiveConnectionGeneration(connectionGeneration)) return;
          GlobalLogger(
            onReport: callReportV2Owner.consoleLog,
          ).i('Closed [$closeCode, $closeReason]!');
          _updateConnectionState(false);
          final bool wasClean = WebSocketUtils.isCleanClose(
            closeCode,
            closeReason,
          );
          _onClose(wasClean, closeCode, closeReason);
        }
        ..onPing = (SocketConnectionMetrics metrics) {
          if (!_isActiveConnectionGeneration(connectionGeneration)) return;
          onConnectionMetricsUpdate?.call(metrics);
        }
        ..connect();
    } catch (e) {
      GlobalLogger(onReport: callReportV2Owner.consoleLog).e(e.toString());
      _updateConnectionState(false);
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).e('WebSocket $_serverConfiguration.socketUrl error: $e');
    }
  }

  /// Reconnects to the socket using stored configuration
  /// This method is used for both network-based reconnections and gateway failures
  /// It respects the autoReconnect settings and provides better logging
  void _reconnectToSocket() {
    if (_isTornDown) return;
    final connectionGeneration = _connectionGeneration;

    // Recovery reconnects reuse the same session so the backend can reattach
    // it via voice_sdk_id / attach_call; an app-initiated connectWith* must
    // not inherit the flag (VSDK-1197).
    _reattachRecovery = true;

    // Set reconnecting status
    if (_connectionStatus != ConnectionStatus.reconnecting) {
      _connectionStatus = ConnectionStatus.reconnecting;
      onConnectionStateChanged?.call(_connectionStatus);
    }

    GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
      'Reconnecting to socket (autoReconnect: $_autoReconnectLogin, retryCount: $_connectRetryCounter)',
    );

    _isAttaching = true;
    _scheduleConnectionTimer(
      Duration(milliseconds: Constants.gatewayResponseDelay),
      () {
        _isAttaching = false;
      },
      generation: connectionGeneration,
    );

    _closeSocketSafely();

    // Delay to allow connection with exponential backoff for retries
    final delayMs = _connectRetryCounter > 0
        ? Constants.reconnectTimer * (1 << (_connectRetryCounter - 1))
        : 1000;

    _scheduleConnectionTimer(Duration(milliseconds: delayMs), () {
      if (_storedCredentialConfig != null) {
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).i('Reconnecting with credential config');
        connectWithCredential(_storedCredentialConfig!);
      } else if (_storedTokenConfig != null) {
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).i('Reconnecting with token config');
        connectWithToken(_storedTokenConfig!);
      } else {
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).e('No stored configuration available for socket reconnection');
        final error = TelnyxSocketError(
          errorCode: TelnyxErrorConstants.gatewayFailedErrorCode,
          errorMessage:
              'No stored configuration available for socket reconnection',
        );
        onSocketErrorReceived(error);
      }
    }, generation: connectionGeneration);
  }

  /// The current instance of [Call] associated with this client. Can be used
  /// to call call related functions such as hold/mute
  Call? _call;

  // Public getter to lazily initialize and return the value.
  @Deprecated(
    'telnyxClient.call is deprecated, use telnyxClient.invite() or  telnyxClient.accept()',
  )

  /// The current instance of [Call] associated with this client.
  ///
  /// This is deprecated. Use [newInvite] to create a new call or
  /// [acceptCall] to answer an incoming one. For existing calls, retrieve them
  /// from the [calls] map using their call ID.
  Call get call {
    // If _call is null, initialize it with the default value.
    _call ??= _createCall();
    return _call!;
  }

  void _callEnded() {
    GlobalLogger(onReport: callReportV2Owner.consoleLog).i('Call Ended');
    _call = null;
  }

  /// Creates an instance of [Call] that can be used to create invitations or
  /// perform common call related functions such as ending the call or placing
  /// yourself on hold/mute.
  Call _createCall() {
    // Create a placeholder for the CallHandler
    late CallHandler callHandler;

    // Create the Call object
    _call = Call(
      txSocket,
      this,
      sessid,
      _ringtonePath,
      _ringBackpath,
      callHandler = CallHandler((state) {
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).i('Call state not overridden :Call State Changed to $state');
      }, null),
      // Pass null initially
      _callEnded,
      _debug,
    );

    // Set the call property of CallHandler
    callHandler.call = _call!;

    return _call!;
  }

  /// Uses the provided [config] to send a credential login message to the Telnyx backend.
  /// If successful, the gateway registration process will start.
  ///
  /// May return a [TelnyxSocketError] in the case of an authentication error
  @Deprecated('Use connectWithCredential(..) instead')
  void credentialLogin(CredentialConfig config) {
    _announcePushRegistration(config);
    _storedCredentialConfig = config;
    // Only start registration tracking if not already started by connectWithCredential
    if (!latencyTracker.isTrackingRegistration) {
      latencyTracker.startRegistrationTracking();
    }
    // Standalone entry point: when this client is torn down (fresh or after
    // disconnect), prepare and bind the explicit attempt BEFORE capturing its
    // generation, so the helper's generation check accepts the login it was
    // captured for (PR #355 review: a standalone deprecated login on an
    // initially disconnected client opened no socket). Preparing here also
    // supersedes any obsolete pending continuation, keeping the
    // logout-resurrection and superseded-credential guards intact.
    if (_isTornDown && !_prepareForConnection()) {
      return;
    }
    unawaited(_doCredentialLogin(config, _connectionGeneration));
  }

  /// Body of the deprecated [credentialLogin]. Kept as a private async helper
  /// so the reconnect-identity checks (VSDK-1197) can be awaited without
  /// changing the deprecated public API's `void` signature. The V2 transport
  /// configure runs here (not in [credentialLogin]) because nextLogin must be
  /// announced BEFORE the configure that emits login_started, and the resume
  /// decision needs the reattach check computed below.
  Future<void> _doCredentialLogin(
      CredentialConfig config, int connectionGeneration) async {
    latencyTracker.markRegistrationMilestone(LatencyTracker.milestoneLoginSent);
    final uuid = const Uuid().v4();
    final user = config.sipUser;
    final password = config.sipPassword;
    final fcmToken = config.notificationToken;
    _ringBackpath = config.ringbackPath ?? '';
    _ringtonePath = config.ringTonePath ?? '';
    _debug = config.debug;
    UserVariables? notificationParams;
    _autoReconnectLogin = config.autoReconnect ?? true;

    if (defaultTargetPlatform == TargetPlatform.android) {
      notificationParams = _pushUserVariables(
        pushDeviceToken: fcmToken,
        pushNotificationProvider: 'android',
        // Only emit login-level opt-in flags when the caller has explicitly
        // set pushWhenActive to true; preserve the legacy wire payload shape
        // for callers who never set the flag (Android/iOS opt-in parity).
        pushWhenActive: config.pushWhenActive ? true : null,
        pnLateFanout: config.pushWhenActive ? true : null,
        // VSUP-278: forward the configurable APNs/FCM environment so release
        // builds signed with a development entitlement advertise the correct
        // push_notification_environment on the wire.
        pushNotificationEnvironment: config.pushNotificationEnvironment,
        mobileSdkName: config.effectiveSdkName,
        mobileSdkVersion: config.effectiveSdkVersion,
      );
    } else if (defaultTargetPlatform == TargetPlatform.iOS) {
      notificationParams = _pushUserVariables(
        pushDeviceToken: fcmToken,
        pushNotificationProvider: 'ios',
        // Only emit login-level opt-in flags when the caller has explicitly
        // set pushWhenActive to true; preserve the legacy wire payload shape
        // for callers who never set the flag (Android/iOS opt-in parity).
        pushWhenActive: config.pushWhenActive ? true : null,
        pnLateFanout: config.pushWhenActive ? true : null,
        // VSUP-278: forward the configurable APNs/FCM environment so release
        // builds signed with a development entitlement advertise the correct
        // push_notification_environment on the wire.
        pushNotificationEnvironment: config.pushNotificationEnvironment,
        mobileSdkName: config.effectiveSdkName,
        mobileSdkVersion: config.effectiveSdkVersion,
      );
    }

    await _dropReconnectIdentityIfRegionChanged(config);
    if (!_isActiveConnectionGeneration(connectionGeneration)) {
      // Superseded while awaiting: the connection this login belonged to was
      // torn down or replaced, so the continuation must not run (PR #355
      // review: a stale async login continuation can open a second socket or
      // replay stale credentials).
      return;
    }
    final bool reattach = await _isReattachConnect();
    if (!_isActiveConnectionGeneration(connectionGeneration)) {
      return;
    }
    final String? storedVoiceSdkId = reattach
        ? (_pushMetaData?.voiceSdkId ?? await _resolveReconnectVoiceSdkId())
        : null;
    if (!_isActiveConnectionGeneration(connectionGeneration)) {
      return;
    }
    if (!reattach) {
      // Fresh session: make sure no stale reconnect identity leaks into the
      // login or the connection URL (VSDK-1197).
      try {
        await ReconnectTokenStore.clearReconnectIdentity();
      } catch (e) {
        GlobalLogger().w('Failed to clear reconnect identity: $e');
      }
      _pushMetaData = null;
    }
    if (!_isActiveConnectionGeneration(connectionGeneration)) {
      return;
    }

    final loginParams = LoginParams(
      sdkInstanceId: callReportV2Owner.sdkInstanceId,
      login: user,
      passwd: password,
      loginParams: reattach ? {'attach_call': 'true'} : null,
      sessionId: reattach ? sessid : null,
      userVariables: notificationParams,
      userAgent: VersionUtils.getUserAgent(),
      mobileSdkName: config.effectiveSdkName,
      mobileSdkVersion: config.effectiveSdkVersion,
    );
    final loginMessage = LoginMessage(
      id: uuid,
      method: SocketMethod.login,
      params: loginParams,
      jsonrpc: JsonRPCConstant.jsonrpc,
    );

    final String jsonLoginMessage = jsonEncode(loginMessage);
    // JS login_started: nextLogin is announced BEFORE the configure call
    // that emits login_started (KMP API C3), with the rpc id of the frame
    // that is about to be sent.
    callReportV2Owner
      ..nextLogin(reattach ? sessid : null, uuid)
      ..configureSip(config.sipUser, config.sipPassword);
    if (isConnected()) {
      txSocket.send(jsonLoginMessage);
    } else {
      _connectWithCallBack(
        reattach
            ? (_pushMetaData ??
                (storedVoiceSdkId != null
                    ? PushMetaData(voiceSdkId: storedVoiceSdkId)
                    : null))
            : null,
        () {
          txSocket.send(jsonLoginMessage);
        },
      );
    }
    // The reattach decision is consumed: recovery reconnects reattach the
    // live session once, and later explicit connects start fresh
    // (VSDK-1197, PR #355 review).
    _reattachRecovery = false;
  }

  /// Uses the provided [config] to send a token login message to the Telnyx backend.
  /// If successful, the gateway registration process will start.
  ///
  /// May return a [TelnyxSocketError] in the case of an authentication error
  @Deprecated('Use connectWithToken(..) instead')
  void tokenLogin(TokenConfig config) {
    _announcePushRegistration(config);
    _storedTokenConfig = config;
    // Only start registration tracking if not already started by connectWithToken
    if (!latencyTracker.isTrackingRegistration) {
      latencyTracker.startRegistrationTracking();
    }
    // Standalone entry point: same prepare-before-capture contract as
    // [credentialLogin] — a direct tokenLogin on a fresh or disconnected
    // client must bind a live connection generation of its own (PR #355
    // review), while a superseded continuation keeps being rejected.
    if (_isTornDown && !_prepareForConnection()) {
      return;
    }
    unawaited(_doTokenLogin(config, _connectionGeneration));
  }

  /// Body of the deprecated [tokenLogin]. Kept as a private async helper
  /// so the reconnect-identity checks (VSDK-1197) can be awaited without
  /// changing the deprecated public API's `void` signature. The V2 transport
  /// configure runs here (not in [tokenLogin]) because nextLogin must be
  /// announced BEFORE the configure that emits login_started, and the resume
  /// decision needs the reattach check computed below.
  Future<void> _doTokenLogin(
      TokenConfig config, int connectionGeneration) async {
    latencyTracker.markRegistrationMilestone(LatencyTracker.milestoneLoginSent);
    final uuid = const Uuid().v4();
    final token = config.sipToken;
    // Schedule TOKEN_EXPIRING_SOON warning if the token is a JWT (VSDK-397).
    // Runs before the first await so the immediate-emission path stays
    // synchronous with tokenLogin() as callers expect.
    _checkTokenExpiry(config.sipToken);
    final fcmToken = config.notificationToken;
    _ringBackpath = config.ringbackPath ?? '';
    _ringtonePath = config.ringTonePath ?? '';
    _debug = config.debug;
    UserVariables? notificationParams;
    _autoReconnectLogin = config.autoReconnect ?? true;

    if (defaultTargetPlatform == TargetPlatform.android) {
      notificationParams = _pushUserVariables(
        pushDeviceToken: fcmToken,
        pushNotificationProvider: 'android',
        // Only emit login-level opt-in flags when the caller has explicitly
        // set pushWhenActive to true; preserve the legacy wire payload shape
        // for callers who never set the flag (Android/iOS opt-in parity).
        pushWhenActive: config.pushWhenActive ? true : null,
        pnLateFanout: config.pushWhenActive ? true : null,
        // VSUP-278: forward the configurable APNs/FCM environment so release
        // builds signed with a development entitlement advertise the correct
        // push_notification_environment on the wire.
        pushNotificationEnvironment: config.pushNotificationEnvironment,
        mobileSdkName: config.effectiveSdkName,
        mobileSdkVersion: config.effectiveSdkVersion,
      );
    } else if (defaultTargetPlatform == TargetPlatform.iOS) {
      notificationParams = _pushUserVariables(
        pushDeviceToken: fcmToken,
        pushNotificationProvider: 'ios',
        // Only emit login-level opt-in flags when the caller has explicitly
        // set pushWhenActive to true; preserve the legacy wire payload shape
        // for callers who never set the flag (Android/iOS opt-in parity).
        pushWhenActive: config.pushWhenActive ? true : null,
        pnLateFanout: config.pushWhenActive ? true : null,
        // VSUP-278: forward the configurable APNs/FCM environment so release
        // builds signed with a development entitlement advertise the correct
        // push_notification_environment on the wire.
        pushNotificationEnvironment: config.pushNotificationEnvironment,
        mobileSdkName: config.effectiveSdkName,
        mobileSdkVersion: config.effectiveSdkVersion,
      );
    }

    await _dropReconnectIdentityIfRegionChanged(config);
    if (!_isActiveConnectionGeneration(connectionGeneration)) {
      // Superseded while awaiting: the connection this login belonged to was
      // torn down or replaced, so the continuation must not run (PR #355
      // review: a stale async login continuation can open a second socket or
      // replay stale credentials).
      return;
    }
    final bool reattach = await _isReattachConnect();
    if (!_isActiveConnectionGeneration(connectionGeneration)) {
      return;
    }
    final String? storedVoiceSdkId = reattach
        ? (_pushMetaData?.voiceSdkId ?? await _resolveReconnectVoiceSdkId())
        : null;
    if (!_isActiveConnectionGeneration(connectionGeneration)) {
      return;
    }
    if (!reattach) {
      // Fresh session: make sure no stale reconnect identity leaks into the
      // login or the connection URL (VSDK-1197).
      try {
        await ReconnectTokenStore.clearReconnectIdentity();
      } catch (e) {
        GlobalLogger().w('Failed to clear reconnect identity: $e');
      }
      _pushMetaData = null;
    }
    if (!_isActiveConnectionGeneration(connectionGeneration)) {
      return;
    }

    final loginParams = LoginParams(
      sdkInstanceId: callReportV2Owner.sdkInstanceId,
      loginToken: token,
      loginParams: reattach ? {'attach_call': 'true'} : null,
      userVariables: notificationParams,
      sessionId: reattach ? sessid : null,
      userAgent: VersionUtils.getUserAgent(),
      mobileSdkName: config.effectiveSdkName,
      mobileSdkVersion: config.effectiveSdkVersion,
    );
    final loginMessage = LoginMessage(
      id: uuid,
      method: SocketMethod.login,
      params: loginParams,
      jsonrpc: JsonRPCConstant.jsonrpc,
    );

    final String jsonLoginMessage = jsonEncode(loginMessage);
    GlobalLogger(
      onReport: callReportV2Owner.consoleLog,
    ).i(LogRedactor.redact('Token Login Message $jsonLoginMessage'));
    // JS login_started: nextLogin is announced BEFORE the configure call
    // that emits login_started (KMP API C3), with the rpc id of the frame
    // that is about to be sent.
    callReportV2Owner
      ..nextLogin(reattach ? sessid : null, uuid)
      ..configureToken(config.sipToken);
    if (isConnected()) {
      txSocket.send(jsonLoginMessage);
    } else {
      _connectWithCallBack(
        reattach
            ? (_pushMetaData ??
                (storedVoiceSdkId != null
                    ? PushMetaData(voiceSdkId: storedVoiceSdkId)
                    : null))
            : null,
        () {
          txSocket.send(jsonLoginMessage);
        },
      );
    }
    // The reattach decision is consumed: recovery reconnects reattach the
    // live session once, and later explicit connects start fresh
    // (VSDK-1197, PR #355 review).
    _reattachRecovery = false;
  }

  /// Decodes the JWT [token] and schedules a [TelnyxWarningCodes.tokenExpiringSoon]
  /// warning 120 s before expiry. If already within 120 s of expiry, emits
  /// immediately. Non-JWT tokens are skipped silently.
  ///
  /// Mirrors JS BaseSession._checkTokenExpiry() (VSDK-397).
  ///
  /// Note: The warning is advisory, not authoritative — the server is the
  /// source of truth for token validity. On mobile, device clock skew (NTP
  /// not synced, manual time change, timezone jumps) can cause the warning
  /// to fire early/late. This matches the JS implementation which has the
  /// same caveat with Date.now() (AFK review N1).
  void _checkTokenExpiry(String? token) {
    _clearTokenExpiryTimer();
    if (token == null || token.isEmpty) return;

    try {
      final parts = token.split('.');
      if (parts.length != 3) return; // not a JWT

      // JWT payload is base64url-encoded.
      String payload = parts[1];
      // Pad to a multiple of 4 for base64 decode.
      payload += '=' * ((4 - payload.length % 4) % 4);
      final decoded = utf8.decode(base64Url.decode(payload));
      final json = jsonDecode(decoded) as Map<String, dynamic>;
      final exp = json['exp'];
      if (exp is! num) return;

      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final secondsUntilExpiry = exp.toInt() - nowSec;

      if (secondsUntilExpiry <= 0) {
        // Already expired — login will fail and error handler will fire.
        return;
      } else if (secondsUntilExpiry <= _tokenExpiryWarningSeconds) {
        // Expiring very soon — emit immediately.
        _emitTokenExpiryWarning();
      } else {
        // Schedule warning for 120 s before expiry.
        final delayMs =
            (secondsUntilExpiry - _tokenExpiryWarningSeconds) * 1000;
        _tokenExpiryTimer = Timer(
          Duration(milliseconds: delayMs),
          _emitTokenExpiryWarning,
        );
      }
    } catch (e) {
      // Not a valid JWT — skip silently.
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).d('login_token is not a decodable JWT, skipping expiry check: $e');
    }
  }

  void _emitTokenExpiryWarning() {
    emitWarningCode(
      TelnyxWarningCodes.tokenExpiringSoon,
      reason: 'JWT token expiring soon',
      source: 'auth',
    );
  }

  void _clearTokenExpiryTimer() {
    _tokenExpiryTimer?.cancel();
    _tokenExpiryTimer = null;
  }

  /// Performs an anonymous login to the Telnyx backend for AI assistant connections.
  ///
  /// This method allows connecting to AI assistants without traditional authentication.
  /// It takes the target ID, target type (defaults to 'ai_assistant'), and optional
  /// target version ID.
  ///
  /// Note: Any call, no matter the destination, after this login will be directed to the AI agent specified by the target ID.
  ///
  /// Parameters:
  /// - [targetId]: The ID of the target (e.g., assistant ID)
  /// - [targetType]: The type of target (defaults to 'ai_assistant')
  /// - [targetVersionId]: Optional version ID of the target
  /// - [conversationId]: Optional conversation ID to join an existing conversation
  /// - [userVariables]: Optional user variables to include
  /// - [reconnection]: Whether this is a reconnection attempt (defaults to false)
  ///
  /// Throws [ArgumentError] if [conversationId] is provided but empty.
  Future<void> anonymousLogin({
    required String targetId,
    String targetType = 'ai_assistant',
    String? targetVersionId,
    String? conversationId,
    Map<String, dynamic>? userVariables,
    bool reconnection = false,
    LogLevel logLevel = LogLevel.none,
  }) async {
    final uuid = const Uuid().v4();
    // nextLogin precedes configureAnonymous because login_started is
    // emitted BY the configure call (KMP API C3); the same rpc id travels
    // on the anonymous login frame.
    callReportV2Owner.nextLogin(null, uuid);
    callReportV2Owner
      ..configureAnonymous(
        targetType: targetType,
        targetId: targetId,
      )
      ..connectCalled();
    // Validate conversationId if provided
    if (conversationId != null && conversationId.trim().isEmpty) {
      throw ArgumentError('conversationId cannot be empty when provided');
    }

    setLogLevel(logLevel);

    final versionData = VersionUtils.getSDKVersion();
    final userAgentData = VersionUtils.getUserAgent();

    final userAgent = UserAgent(sdkVersion: versionData, data: userAgentData);

    // Mobile SDK identity (VSDK-769). Inject `mobile_sdk_name` /
    // `mobile_sdk_version` into the userVariables map so the SDK always
    // identifies itself on the wire. Callers may still set their own identity
    // by passing these keys — explicit caller keys win over SDK defaults.
    final mergedUserVariables = <String, dynamic>{
      'mobile_sdk_name': 'webrtc-flutter',
      'mobile_sdk_version': VersionUtils.getSDKVersion(),
      if (userVariables != null) ...userVariables,
    };

    final anonymousLoginParams = AnonymousLoginParams(
      targetType: targetType,
      targetId: targetId,
      targetVersionId: targetVersionId,
      conversationId: conversationId,
      userVariables: mergedUserVariables,
      reconnection: reconnection,
      userAgent: userAgent,
      sessionId: sessid,
      mobileSdkName: 'webrtc-flutter',
      mobileSdkVersion: VersionUtils.getSDKVersion(),
    );

    final anonymousLoginMessage = AnonymousLoginMessage(
      id: uuid,
      method: SocketMethod.anonymousLogin,
      params: anonymousLoginParams,
      jsonrpc: JsonRPCConstant.jsonrpc,
    );

    final String jsonAnonymousLoginMessage = jsonEncode(anonymousLoginMessage);
    GlobalLogger(
      onReport: callReportV2Owner.consoleLog,
    ).i('Anonymous Login Message $jsonAnonymousLoginMessage');

    if (isConnected()) {
      txSocket.send(jsonAnonymousLoginMessage);
    } else {
      _connectWithCallBack(null, () {
        txSocket.send(jsonAnonymousLoginMessage);
      });
    }
  }

  /// Disables push notifications for the currently authenticated user.
  ///
  /// This method requires a user to be logged in via [connectWithCredential] or
  /// [connectWithToken] and have a `notificationToken` provided in the config.
  /// It sends a request to the Telnyx backend to stop sending push notifications
  /// to the associated device token.
  void disablePushNotifications() {
    final config = _storedCredentialConfig ?? _storedTokenConfig;
    if (config != null && config.notificationToken != null) {
      final uuid = const Uuid().v4();
      final disablePushParams = DisablePushParams(
        user: config is CredentialConfig ? config.sipUser : null,
        loginToken: config is TokenConfig ? config.sipToken : null,
        userVariables: PushUserVariables(
          pushNotificationToken: config.notificationToken!,
          pushNotificationProvider:
              defaultTargetPlatform == TargetPlatform.android
                  ? 'android'
                  : 'ios',
        ),
      );
      final disablePushMessage = DisablePushMessage(
        id: uuid,
        method: SocketMethod.disablePush,
        params: disablePushParams,
        jsonrpc: JsonRPCConstant.jsonrpc,
      );

      final String jsonDisablePushMessage = jsonEncode(disablePushMessage);
      txSocket.send(jsonDisablePushMessage);
    } else {
      GlobalLogger(onReport: callReportV2Owner.consoleLog).e(
        'No user or associated notification token found - we cannot disable push notifications',
      );
    }
  }

  /// Creates and sends a new call invitation.
  ///
  /// This method initiates an outgoing call to a [destinationNumber] (which can be
  /// a SIP URI or a phone number).
  ///
  /// - [callerName]: The name to be displayed to the callee.
  /// - [callerNumber]: The phone number or SIP URI of the caller.
  /// - [destinationNumber]: The phone number or SIP URI to call.
  /// - [clientState]: A custom string that can be used to store and retrieve state
  ///   between applications. It is passed to the remote party.
  /// - [customHeaders]: Optional custom SIP headers to add to the INVITE message.
  /// - [preferredCodecs]: Optional list of preferred audio codecs in order of preference.
  ///   If any codec in the list is not supported by the platform or remote party,
  ///   the system will automatically fall back to a supported codec.
  /// - [debug]: Enables detailed logging for this specific call if set to true.
  /// - [useTrickleIce]: When true, enables trickle ICE for the call. Trickle ICE allows
  ///   ICE candidates to be sent incrementally as they are discovered, rather than
  ///   waiting for all candidates to be gathered before sending the SDP. This can
  ///   significantly reduce call setup time. Defaults to false.
  /// - [mutedMicOnStart]: When true, starts the call with the microphone muted.
  ///   Defaults to false.
  /// - [audioConstraints]: Optional audio constraints for the call.
  ///
  /// Returns a [Call] object representing the new outgoing call.
  Call newInvite(
    String callerName,
    String callerNumber,
    String destinationNumber,
    String clientState, {
    Map<String, String> customHeaders = const {},
    List<AudioCodec>? preferredCodecs,
    bool debug = false,
    bool useTrickleIce = false,
    bool mutedMicOnStart = false,
    AudioConstraints? audioConstraints,
  }) {
    final Call inviteCall = _createCall()
      ..sessionCallerName = callerName
      ..sessionCallerNumber = callerNumber
      ..sessionDestinationNumber = destinationNumber
      ..sessionClientState = clientState
      ..customHeaders = Map.from(customHeaders)
      ..reportingPreferredCodecs = preferredCodecs
      ..reportingCustomHeaders = Map.from(customHeaders);
    inviteCall.reportingTrickleIce = useTrickleIce;
    inviteCall.reportingMutedMicOnStart = mutedMicOnStart;
    inviteCall.reportingDebug = debug;
    inviteCall.callId = const Uuid().v4();
    final base64State = base64.encode(utf8.encode(clientState));
    updateCall(inviteCall);
    // The outbound call's SIP identity is known from creation.
    inviteCall.reportV2Identifiers();

    // Start latency tracking for outbound call
    latencyTracker.startCallTracking(
      inviteCall.callId!,
      isOutbound: true,
      useTrickleIce: useTrickleIce,
    );

    final effectiveIceServers = _getEffectiveIceServers();

    // Create the peer connection with debug enabled if requested
    inviteCall.peerConnection = Peer(
      inviteCall.txSocket,
      debug || _debug,
      this,
      getForceRelayCandidate(),
      useTrickleIce,
      audioConstraints,
      mutedMicOnStart,
      effectiveIceServers,
    );
    // Apply call report config from stored config
    final callReportConfig = _storedCredentialConfig ?? _storedTokenConfig;
    inviteCall.peerConnection?.setCallReportConfig(
      callReportInterval: callReportConfig?.callReportInterval ?? 5000,
      callReportLogLevel: callReportConfig?.callReportLogLevel ?? 'debug',
      callReportMaxLogEntries:
          callReportConfig?.callReportMaxLogEntries ?? 1000,
    );
    // Build and cache ClientSummary for call reports
    if (callReportConfig != null) {
      inviteCall.peerConnection?.setClientSummary(
        ClientSummary.fromConfig(
          config: callReportConfig,
          iceServers: effectiveIceServers,
          host: _socketHost,
          useTrickleIce: useTrickleIce,
          mutedMicOnStart: mutedMicOnStart,
          audioConstraints: audioConstraints,
        ),
      );
    }
    // Convert AudioCodec objects to Map format for the peer connection
    List<Map<String, dynamic>>? codecMaps;
    if (preferredCodecs != null && preferredCodecs.isNotEmpty) {
      codecMaps = preferredCodecs.map((codec) => codec.toJson()).toList();
    }

    inviteCall.peerConnection?.invite(
      callerName,
      callerNumber,
      destinationNumber,
      base64State,
      inviteCall.callId!,
      inviteCall.sessid,
      customHeaders,
      preferredCodecs: codecMaps,
    );

    if (debug) {
      inviteCall.initCallMetrics();
    } //play ringback tone
    inviteCall.playAudio(_ringBackpath);
    inviteCall.callHandler.changeState(CallState.newCall);
    // JS parity: the call is `requesting` from the moment the invite is
    // sent (the state itself is not part of the public state machine).
    inviteCall.callReportV2Binding?.wireState(V2CallState.requesting);

    // Register the outbound call with CallManager and set as current.
    callManager
      ..registerCall(inviteCall)
      ..setCurrentCall(inviteCall);

    return inviteCall;
  }

  /// Accepts an incoming call.
  ///
  /// This method should be called in response to an `invite` event received via
  /// the [onSocketMessageReceived] callback.
  ///
  /// - [invite]: The [IncomingInviteParams] object from the received invite message.
  /// - [callerName]: The name of the user accepting the call.
  /// - [callerNumber]: The number or SIP URI of the user accepting the call.
  /// - [clientState]: A custom string for application-specific state.
  /// - [isAttach]: Set to true if this is a call being re-attached (e.g., after network reconnection).
  /// - [customHeaders]: Optional custom SIP headers to add to the response.
  /// - [debug]: Enables detailed logging for this specific call if set to true.
  /// - [useTrickleIce]: When true, enables trickle ICE for the call. Trickle ICE allows
  ///   ICE candidates to be sent incrementally as they are discovered, rather than
  ///   waiting for all candidates to be gathered before sending the SDP. This can
  ///   significantly reduce call setup time. Defaults to false.
  /// - [mutedMicOnStart]: When true, starts the call with the microphone muted.
  ///   Defaults to false.
  /// - [audioConstraints]: Optional audio constraints for the call.
  /// - [answeredDeviceToken]: Optional device token (FCM/APNS) to include when
  ///   answering a push notification call. This allows the backend to identify
  ///   which device answered the call. If omitted but the active login config
  ///   has [Config.pushWhenActive] set to `true` and a non-empty
  ///   [Config.notificationToken] is configured, the SDK will auto-populate this
  ///   from the stored push token so the answer payload includes
  ///   `answered_device_token`.
  ///
  /// Returns the [Call] object associated with the accepted call.
  Call acceptCall(
    IncomingInviteParams invite,
    String callerName,
    String callerNumber,
    String clientState, {
    bool isAttach = false,
    Map<String, String> customHeaders = const {},
    bool debug = false,
    bool useTrickleIce = false,
    bool mutedMicOnStart = false,
    AudioConstraints? audioConstraints,
    String? answeredDeviceToken,
    bool forceRelayCandidateForRecovery = false,
  }) {
    // Auto-populate answeredDeviceToken from the stored push token when
    // push-when-active is enabled on the active login config. The explicit
    // parameter always wins when non-blank so callers retain override control.
    // Blank and whitespace-only values are ignored so the wire payload never
    // carries an unusable `answered_device_token`.
    final resolvedAnsweredDeviceToken =
        resolvePushWhenActiveAnsweredDeviceToken(
      explicitAnsweredDeviceToken: answeredDeviceToken,
      activeConfig: _storedCredentialConfig ?? _storedTokenConfig,
    );
    if (answeredDeviceToken != resolvedAnsweredDeviceToken &&
        resolvedAnsweredDeviceToken != null) {
      GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
        'TelnyxClient.acceptCall: pushWhenActive enabled, '
        'auto-populated answeredDeviceToken from stored config',
      );
    }
    answeredDeviceToken = resolvedAnsweredDeviceToken;

    _observeSdkCallAction('answer', callId: invite.callID);

    final Call answerCall = getCallOrNull(invite.callID!) ?? _createCall();
    if (identical(answerCall.callId, null)) {
      answerCall
        ..reportingCallerName = invite.callerIdName
        ..reportingCallerNumber = invite.callerIdNumber
        ..reportingDestinationNumber = invite.calleeIdNumber;
    }
    answerCall
      ..reportingMutedMicOnStart = mutedMicOnStart
      ..reportingDebug = debug
      ..callId = invite.callID
      ..sessionCallerName = callerName
      ..sessionCallerNumber = callerNumber
      ..callState = CallState.connecting
      ..sessionDestinationNumber = invite.callerIdNumber ?? '-1'
      ..sessionClientState = clientState;

    final destinationNum = invite.callerIdNumber;
    answerCall
      ..telnyxSessionId ??= invite.telnyxSessionId
      ..telnyxLegId ??= invite.telnyxLegId
      ..resolvedDatacenter ??= invite.variables?.freeSWITCHSwitchname ??
          invite.variables?.freeSWITCHHostname;

    // JS parity: the accept began (the call rings) and the signaling
    // identifiers the invite carried are now known.
    answerCall.callReportV2Binding?.answering();
    answerCall.reportV2Identifiers();

    // Start latency tracking for inbound call
    latencyTracker
      ..startCallTracking(
        answerCall.callId!,
        isOutbound: false,
        useTrickleIce: useTrickleIce,
      )
      ..markAnswerInitiated(answerCall.callId!);

    final effectiveIceServers = _getEffectiveIceServers();

    // Create the peer connection
    answerCall.peerConnection = Peer(
      txSocket,
      debug || _debug,
      this,
      forceRelayCandidateForRecovery || getForceRelayCandidate(),
      useTrickleIce,
      audioConstraints,
      mutedMicOnStart,
      effectiveIceServers,
    );
    // Apply call report config from stored config
    final answerCallReportConfig =
        _storedCredentialConfig ?? _storedTokenConfig;
    answerCall.peerConnection?.setCallReportConfig(
      callReportInterval: answerCallReportConfig?.callReportInterval ?? 5000,
      callReportLogLevel: answerCallReportConfig?.callReportLogLevel ?? 'debug',
      callReportMaxLogEntries:
          answerCallReportConfig?.callReportMaxLogEntries ?? 1000,
    );
    // Build and cache ClientSummary for call reports
    if (answerCallReportConfig != null) {
      answerCall.peerConnection?.setClientSummary(
        ClientSummary.fromConfig(
          config: answerCallReportConfig,
          iceServers: effectiveIceServers,
          host: _socketHost,
          useTrickleIce: useTrickleIce,
          mutedMicOnStart: mutedMicOnStart,
          audioConstraints: audioConstraints,
        ),
      );
    }
    answerCall.peerConnection?.setResolvedCallReportConnection(
      dc: answerCall.resolvedDatacenter,
    );
    answerCall.peerConnection?.setCallReportIdentifiers(
      sessionId: answerCall.telnyxSessionId,
      legId: answerCall.telnyxLegId,
    );

    // Set up the session with the callback if debug is enabled
    answerCall.peerConnection?.accept(
      callerName,
      callerNumber,
      destinationNum!,
      clientState,
      answerCall.callId!,
      invite,
      customHeaders,
      isAttach,
      answeredDeviceToken: answeredDeviceToken,
    );
    answerCall.callHandler.changeState(CallState.connecting);
    if (debug) {
      answerCall.initCallMetrics();
    }
    answerCall.stopAudio();
    if (answerCall.callId != null) {
      updateCall(answerCall);
    }

    // Register the accepted call with CallManager and set it as the current
    // active call. If there was a previous currentCall it should already have
    // been put on hold by holdCurrentAndAcceptIncoming before this point.
    callManager
      ..registerCall(answerCall)
      ..setCurrentCall(answerCall);

    // Push handling ends here too: drop the in-memory push identity so a
    // later fresh login never reuses the push's voice_sdk_id (VSDK-1197).
    _pushMetaData = null;
    clearPushMetaData();
    return answerCall;
  }

  /// Provides the current [Call] instance associated with the [callId] otherwise returns null
  Call? getCallOrNull(String callId) {
    if (calls.containsKey(callId)) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).d('Invite Call found');
      return calls[callId];
    }
    GlobalLogger(
      onReport: callReportV2Owner.consoleLog,
    ).d('Invite Call not found');
    return null;
  }

  /// Update the [Call] instance associated with the [callId]
  void updateCall(Call call) {
    if (calls.containsKey(call.callId)) {
      calls[call.callId!] = call;
    } else {
      calls[call.callId!] = call;
    }
  }

  // ===========================================================================
  // Multi-call convenience methods
  // ===========================================================================

  /// Holds the current active call (if any) and accepts the incoming call
  /// identified by [incomingCallId].
  ///
  /// Use this when the user wants to put the current call on hold and answer
  /// an incoming call. The current call will be placed on hold via
  /// [Call.onHoldUnholdPressed] and the incoming call will be accepted.
  ///
  /// Returns the accepted [Call].
  ///
  /// **Example:**
  /// ```dart
  /// telnyxClient.onSocketMessageReceived = (message) {
  ///   if (message.socketMethod == SocketMethod.invite) {
  ///     if (telnyxClient.callManager.hasActiveCall) {
  ///       telnyxClient.holdCurrentAndAcceptIncoming(
  ///         incomingCallId,
  ///         inviteParams,
  ///         callerName,
  ///         callerNumber,
  ///         clientState,
  ///       );
  ///     } else {
  ///       telnyxClient.acceptCall(...);
  ///     }
  ///   }
  /// };
  /// ```
  Call holdCurrentAndAcceptIncoming(
    String incomingCallId,
    IncomingInviteParams invite,
    String callerName,
    String callerNumber,
    String clientState, {
    Map<String, String> customHeaders = const {},
    bool debug = false,
    bool useTrickleIce = false,
    bool mutedMicOnStart = false,
    AudioConstraints? audioConstraints,
    String? answeredDeviceToken,
  }) {
    return callManager.holdCurrentAndAcceptIncoming(
      incomingCallId,
      (callId) => acceptCall(
        invite,
        callerName,
        callerNumber,
        clientState,
        customHeaders: customHeaders,
        debug: debug,
        useTrickleIce: useTrickleIce,
        mutedMicOnStart: mutedMicOnStart,
        audioConstraints: audioConstraints,
        answeredDeviceToken: answeredDeviceToken,
      ),
    );
  }

  /// Ends the current active call and accepts the incoming call identified by
  /// [incomingCallId].
  ///
  /// Use this when the user wants to hang up the current call and answer an
  /// incoming call.
  ///
  /// Returns the accepted [Call].
  Call endCurrentAndAcceptIncoming(
    String incomingCallId,
    IncomingInviteParams invite,
    String callerName,
    String callerNumber,
    String clientState, {
    Map<String, String> customHeaders = const {},
    bool debug = false,
    bool useTrickleIce = false,
    bool mutedMicOnStart = false,
    AudioConstraints? audioConstraints,
    String? answeredDeviceToken,
  }) {
    return callManager.endCurrentAndAcceptIncoming(
      incomingCallId,
      endCall: (callId) {
        final call = calls[callId];
        call?.endCall();
      },
      acceptCall: (callId) => acceptCall(
        invite,
        callerName,
        callerNumber,
        clientState,
        customHeaders: customHeaders,
        debug: debug,
        useTrickleIce: useTrickleIce,
        mutedMicOnStart: mutedMicOnStart,
        audioConstraints: audioConstraints,
        answeredDeviceToken: answeredDeviceToken,
      ),
    );
  }

  /// Rejects an incoming call by sending BYE with USER_BUSY cause.
  ///
  /// Use this to decline an incoming call without affecting the current active
  /// call (if any). The call must be in [CallState.ringing] state.
  void rejectCall(String callId) {
    final call = calls[callId];
    if (call == null) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).w('rejectCall: Call not found for ID: $callId');
      return;
    }
    _observeSdkCallAction('decline', callId: callId);
    call.endCall(reportSdkCallAction: false);
    callManager.onIncomingCallRejected(callId);
  }

  /// Closes the socket connection and provides a callback upon completion.
  ///
  /// This method logs the user out and terminates the WebSocket connection.
  /// The [closeCallback] is invoked when the disconnection is complete.
  void disconnectWithCallBack(OnCloseCallback? closeCallback) {
    callReportV2Owner.suspendTelemetry();
    _invalidateConnectionGeneration();
    _invalidateGatewayResponseTimer();
    _resetGatewayCounters();
    _cancelPendingAnswerTimeout();
    _cancelReconnectionTimers();
    _cancelConnectivitySubscription();
    // Teardown also ends push handling and any pending recovery intent: drop
    // the in-memory push identity and flags so the next login starts clean
    // (VSDK-1197, PR #355 review).
    _isCallFromPush = false;
    _reattachRecovery = false;
    _pushMetaData = null;
    clearPushMetaData();
    GlobalLogger(onReport: callReportV2Owner.consoleLog).i('disconnect()');
    // Explicit user disconnect/logout clears all persisted recovery data
    // (VSDK-418) and stops the signaling-health monitor (VSDK-416).
    _explicitDisconnectInProgress = true;
    _resetCallRecovery();
    _clearTokenExpiryTimer();
    unawaited(_clearPersistedRecovery(_recoveryEpoch));
    if (_closed) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).i('WebSocket is already closed');
      closeCallback?.call(0, 'Client send disconnect');
      return;
    }
    // Don't wait for the WebSocket 'close' event, do it now.
    _closed = true;
    _updateConnectionState(false);
    _registered = false;
    _updateConnectionStatus();
    _closeSocketSafely();
    Future.delayed(const Duration(milliseconds: 100), () {
      if (!_disposed) {
        closeCallback?.call(0, 'Client send disconnect');
      }
    });
  }

  /// Closes the socket connection, effectively logging the user out.
  void disconnect() {
    callReportV2Owner.suspendTelemetry();
    final pendingAttachment = _activePushAttachment;
    if (pendingAttachment != null) {
      _observePushAttachmentResult(
        delivery: pendingAttachment,
        outcome: 'cancelled',
        reason: 'explicit_disconnect',
      );
    }
    _invalidateConnectionGeneration();
    _invalidateGatewayResponseTimer();
    _resetGatewayCounters();
    _cancelPendingAnswerTimeout();
    _cancelReconnectionTimers();
    _cancelConnectivitySubscription();
    // Teardown also ends push handling and any pending recovery intent: drop
    // the in-memory push identity and flags so the next login starts clean
    // (VSDK-1197, PR #355 review).
    _isCallFromPush = false;
    _reattachRecovery = false;
    _pushMetaData = null;
    clearPushMetaData();
    GlobalLogger(onReport: callReportV2Owner.consoleLog).i('disconnect()');
    // Explicit user disconnect/logout clears all persisted recovery data
    // (VSDK-418) and stops the signaling-health monitor (VSDK-416).
    _explicitDisconnectInProgress = true;
    _resetCallRecovery();
    _clearTokenExpiryTimer();
    unawaited(_clearPersistedRecovery(_recoveryEpoch));
    if (_closed) return;
    // Don't wait for the WebSocket 'close' event, do it now.
    _closed = true;
    _updateConnectionState(false);
    _registered = false;
    _updateConnectionStatus();
    _onClose(true, 0, 'Client send disconnect');
    _closeSocketSafely();
  }

  // ===========================================================================
  // Optional native-push reporting hooks (Call Report V2)
  // ===========================================================================

  /// Resolves a host-provided ui owner to a wire-safe value and keeps the
  /// original in `extra.ui_owner_detail` when it had to be collapsed. The
  /// shared protobuf vocabulary only knows `telnyx_common`, `host_app` and
  /// `system_callkit`; a host surface presented through its own plugin (for
  /// example `flutter_callkit_incoming`) is owned by the host app.
  static (String, Map<String, Object?>?) _resolveUiOwnerExtras(
    String uiOwner,
    Map<String, Object?>? extra,
  ) {
    final resolved = TelnyxV2PushVocabulary.resolveUiOwner(uiOwner);
    if (resolved == uiOwner) return (uiOwner, extra);
    return (
      TelnyxV2PushVocabulary.uiOwnerHostApp,
      <String, Object?>{
        ...?extra,
        TelnyxV2PushVocabulary.extraUiOwnerDetail: uiOwner,
      },
    );
  }

  /// Reports a push payload handed over by a genuine OS delivery callback.
  ///
  /// Only an OS delivery callback (PushKit delegate on iOS, the FCM service
  /// callback on Android) may observe a push as `received`; the SDK itself
  /// observes its own forwarding as `processing_started`. Call this when your
  /// app first sees the push payload, before it is forwarded to the SDK.
  ///
  /// - [source]: where the payload was received. Use [PushObservationSource.osCallback]
  ///   for PushKit/CallKit-delivered payloads and
  ///   [PushObservationSource.fcmCallback] for FCM-delivered ones.
  /// - [voiceSdkId], [callId]: correlation keys from the push metadata. The
  ///   SDK keeps one stable `telnyx_telemetry_push_id` per delivery for the
  ///   keys it sees; observations with neither key are reported without a
  ///   push context rather than a fabricated one.
  /// - [messageKind]: what the push appears to be about, for example
  ///   `'incoming_call'`. Unknown kinds stay null.
  /// - [provider]: the delivery service, `'fcm'` or `'apns'`, only when your
  ///   app knows it. Unset values are omitted from the observation.
  /// - [appState]: the app state at receipt (`'foreground'` / `'background'`)
  ///   when the app can tell; omit otherwise.
  /// - [extra]: additional safe, unmodeled facts as a JSON object. Never raw
  ///   push payloads, tokens, credentials or caller PII.
  Future<void> reportPushNotificationReceived({
    required PushObservationSource source,
    String? voiceSdkId,
    String? callId,
    String? messageKind,
    String? provider,
    String? channel,
    String? appState,
    Map<String, Object?>? extra,
  }) async {
    await _consumePendingPushReceiptsForCall(
      callId: callId,
      voiceSdkId: voiceSdkId,
    );
    final (push, mergedExtra) = await _completeReportedPushContext(
      voiceSdkId: voiceSdkId,
      callId: callId,
      messageKind: messageKind,
      provider: provider,
      channel: channel,
      extra: extra,
    );
    callReportV2Owner.pushObservation(
      TelnyxV2Fact.pushNotification(
        stage: TelnyxV2PushVocabulary.stageReceived,
        observationSource: source == PushObservationSource.fcmCallback
            ? TelnyxV2PushVocabulary.sourceFcmCallback
            : TelnyxV2PushVocabulary.sourceOsCallback,
        push: push,
        appState: appState,
        extra: mergedExtra,
      ),
    );
  }

  /// Reports that a call notification surface was configured, and what it
  /// instruments. A capability statement, never proof a notification exists.
  ///
  /// - [receipt], [presentation], [actions], [dismissal]: declared
  ///   instrumentation coverage per observation point (`'instrumented'`,
  ///   `'host_reported'`, `'unavailable'`, `'unknown'`). Values the host does
  ///   not declare stay unset.
  void reportCallNotificationConfigured({
    required String surface,
    required String uiOwner,
    required String receipt,
    required String presentation,
    required String actions,
    required String dismissal,
    Map<String, Object?>? extra,
  }) {
    final (owner, ownerExtras) = _resolveUiOwnerExtras(uiOwner, extra);
    callReportV2Owner.pushObservation(
      TelnyxV2Fact.callNotification(
        stage: TelnyxV2PushVocabulary.stageConfigured,
        observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
        surface: surface,
        uiOwner: owner,
        instrumentation: TelnyxV2NotificationInstrumentation(
          receipt: receipt,
          presentation: presentation,
          actions: actions,
          dismissal: dismissal,
        ),
        extra: ownerExtras,
      ),
    );
  }

  /// Reports that presenting a call notification was requested through a
  /// notification surface the app owns (CallKit incoming-call report,
  /// notification show, or a custom UI).
  ///
  /// - [surface]: the surface identifier, e.g. `'ios_callkit'`,
  ///   `'android_notification'` or a host-defined value.
  /// - [uiOwner]: who owns that surface, e.g. `'system_callkit'`,
  ///   `'host_app'`, or the presenting plugin/library.
  /// - [observationSource]: where the observation was made, e.g.
  ///   `'notification_api'`, `'callkit_api'`, `'host_ui'`. Defaults to
  ///   `'notification_api'`.
  /// - [voiceSdkId], [callId]: correlation keys from the push metadata when
  ///   the presentation is tied to one delivery.
  Future<void> reportCallNotificationPresentationRequested({
    required String surface,
    required String uiOwner,
    String observationSource = TelnyxV2PushVocabulary.sourceNotificationApi,
    String? voiceSdkId,
    String? callId,
    Map<String, Object?>? extra,
  }) async {
    await _consumePendingPushReceiptsForCall(
      callId: callId,
      voiceSdkId: voiceSdkId,
    );
    final (owner, ownerExtras) = _resolveUiOwnerExtras(uiOwner, extra);
    final (push, mergedExtra) = await _completeReportedPushContext(
      voiceSdkId: voiceSdkId,
      callId: callId,
      messageKind: null,
      extra: ownerExtras,
    );
    callReportV2Owner.pushObservation(
      TelnyxV2Fact.callNotification(
        stage: TelnyxV2PushVocabulary.stagePresentationRequested,
        observationSource: observationSource,
        surface: surface,
        uiOwner: owner,
        push: push,
        extra: mergedExtra,
      ),
    );
  }

  /// Reports the result of the presentation API. The API result is not proof
  /// that anything was visible. Omit this hook when the platform offers no
  /// result the app can honestly observe.
  Future<void> reportCallNotificationPresentationResult({
    required String surface,
    required String uiOwner,
    required bool succeeded,
    String observationSource = TelnyxV2PushVocabulary.sourceNotificationApi,
    String? reason,
    double? durationMs,
    String? voiceSdkId,
    String? callId,
    Map<String, Object?>? extra,
  }) async {
    await _consumePendingPushReceiptsForCall(
      callId: callId,
      voiceSdkId: voiceSdkId,
    );
    final (owner, ownerExtras) = _resolveUiOwnerExtras(uiOwner, extra);
    final (push, mergedExtra) = await _completeReportedPushContext(
      voiceSdkId: voiceSdkId,
      callId: callId,
      messageKind: null,
      extra: ownerExtras,
    );
    callReportV2Owner.pushObservation(
      TelnyxV2Fact.callNotification(
        stage: TelnyxV2PushVocabulary.stagePresentationResult,
        observationSource: observationSource,
        surface: surface,
        uiOwner: owner,
        outcome: succeeded
            ? TelnyxV2PushVocabulary.outcomeSucceeded
            : TelnyxV2PushVocabulary.outcomeFailed,
        reason: reason,
        durationMs: durationMs,
        push: push,
        extra: mergedExtra,
      ),
    );
  }

  /// Reports an explicitly observed interaction on a notification surface
  /// (an answer/decline/end/open gesture delivered by the surface). This is
  /// not proof of a human tap, and a CallKit action is not a notification
  /// dismissal.
  ///
  /// - [action]: `'answer'`, `'decline'`, `'end'`, `'open'`, `'custom'` or a
  ///   host-defined value.
  /// - [actionId]: a stable, bounded surface action identifier; never raw
  ///   notification content.
  Future<void> reportCallNotificationAction({
    required String action,
    required String surface,
    required String uiOwner,
    String? actionId,
    String observationSource = TelnyxV2PushVocabulary.sourceHostUi,
    String? voiceSdkId,
    String? callId,
    Map<String, Object?>? extra,
  }) async {
    await _consumePendingPushReceiptsForCall(
      callId: callId,
      voiceSdkId: voiceSdkId,
    );
    final (owner, ownerExtras) = _resolveUiOwnerExtras(uiOwner, extra);
    final (push, mergedExtra) = await _completeReportedPushContext(
      voiceSdkId: voiceSdkId,
      callId: callId,
      messageKind: null,
      extra: ownerExtras,
    );
    callReportV2Owner.pushObservation(
      TelnyxV2Fact.callNotification(
        stage: TelnyxV2PushVocabulary.stageAction,
        observationSource: observationSource,
        surface: surface,
        uiOwner: owner,
        action: action,
        actionId: actionId,
        push: push,
        extra: mergedExtra,
      ),
      call: calls[callId]?.callReportV2Binding,
    );
  }

  /// Reports a removal request made to a platform notification API — for
  /// example dismissing the incoming-call notification when a call is marked
  /// missed. A removal request is not confirmed UI removal.
  Future<void> reportCallNotificationRemovalRequested({
    required String surface,
    required String uiOwner,
    String? reason,
    String? voiceSdkId,
    String? callId,
    Map<String, Object?>? extra,
  }) async {
    await _consumePendingPushReceiptsForCall(
      callId: callId,
      voiceSdkId: voiceSdkId,
    );
    final (owner, ownerExtras) = _resolveUiOwnerExtras(uiOwner, extra);
    final (push, mergedExtra) = await _completeReportedPushContext(
      voiceSdkId: voiceSdkId,
      callId: callId,
      messageKind: null,
      extra: ownerExtras,
    );
    callReportV2Owner.pushObservation(
      TelnyxV2Fact.callNotification(
        stage: TelnyxV2PushVocabulary.stageRemovalRequested,
        observationSource: TelnyxV2PushVocabulary.sourceNotificationApi,
        surface: surface,
        uiOwner: owner,
        reason: reason,
        push: push,
        extra: mergedExtra,
      ),
    );
  }

  /// Reports an answer/decline/end requested through the host's own UI or
  /// bridge. The SDK also reports its own boundary requests
  /// ([TelnyxClient.acceptCall], decline-from-push) with
  /// `interaction_source: 'sdk_api'`; hosts that want their gesture counted
  /// call this hook with `interaction_source: 'host_ui'`.
  Future<void> reportCallAction({
    required String action,
    String interactionSource = TelnyxV2PushVocabulary.interactionHostUi,
    String observationSource = TelnyxV2PushVocabulary.sourceHostUi,
    String? voiceSdkId,
    String? callId,
    Map<String, Object?>? extra,
  }) async {
    await _consumePendingPushReceiptsForCall(
      callId: callId,
      voiceSdkId: voiceSdkId,
    );
    final (push, mergedExtra) = await _completeReportedPushContext(
      voiceSdkId: voiceSdkId,
      callId: callId,
      messageKind: null,
      extra: extra,
    );
    callReportV2Owner.pushObservation(
      TelnyxV2Fact.callAction(
        action: action,
        observationSource: observationSource,
        push: push,
        interactionSource: interactionSource,
        extra: mergedExtra,
      ),
      call: calls[callId]?.callReportV2Binding,
    );
  }

  /// Reports that a CallKit action completed, fulfilled or failed. This says
  /// nothing about whether the call connected. Observation kind
  /// `callkit_action_completed`; the resulting call state arrives through the
  /// normal call events.
  Future<void> reportCallkitActionCompleted({
    required String action,
    required bool fulfilled,
    String? reason,
    double? durationMs,
    String? voiceSdkId,
    String? callId,
    Map<String, Object?>? extra,
  }) async {
    await _consumePendingPushReceiptsForCall(
      callId: callId,
      voiceSdkId: voiceSdkId,
    );
    final (push, mergedExtra) = await _completeReportedPushContext(
      voiceSdkId: voiceSdkId,
      callId: callId,
      messageKind: null,
      extra: extra,
    );
    callReportV2Owner.pushObservation(
      TelnyxV2Fact.pushDiagnostic(
        kind: TelnyxV2PushVocabulary.diagnosticCallkitActionCompleted,
        observationSource: TelnyxV2PushVocabulary.sourceCallkitApi,
        outcome: fulfilled
            ? TelnyxV2PushVocabulary.outcomeFulfilled
            : TelnyxV2PushVocabulary.outcomeFailed,
        action: action,
        reason: reason,
        durationMs: durationMs,
        push: push,
        extra: mergedExtra,
      ),
    );
  }

  /// Reports a platform-specific push diagnostic the host genuinely observed,
  /// e.g. kind `'pushkit_handler_completed'` (the PushKit completion handler
  /// ran) or `'fcm_messages_deleted'` (FCM `onDeletedMessages` fired; no push
  /// correlation is ever attached to that kind). Unset observations stay
  /// unset; nothing is invented.
  Future<void> reportPushDiagnostic({
    required String kind,
    required String observationSource,
    String? outcome,
    String? reason,
    double? durationMs,
    String? errorCode,
    String? action,
    String? voiceSdkId,
    String? callId,
    Map<String, Object?>? extra,
  }) async {
    await _consumePendingPushReceiptsForCall(
      callId: callId,
      voiceSdkId: voiceSdkId,
    );
    final push = kind == TelnyxV2PushVocabulary.diagnosticFcmMessagesDeleted
        ? null
        : _resolveReportedPushContext(voiceSdkId, callId, null, null, null);
    final mergedExtra = await _mergeIncomingPushExtra(
      callId: callId,
      push: push,
      extra: extra,
    );
    callReportV2Owner.pushObservation(
      TelnyxV2Fact.pushDiagnostic(
        kind: kind,
        observationSource: observationSource,
        outcome: outcome,
        reason: reason,
        durationMs: durationMs,
        errorCode: errorCode,
        action: action,
        push: push,
        extra: mergedExtra,
      ),
    );
  }

  /// Reports push credential state as the app observes it: `'token_available'`
  /// when a usable provider token exists, `'token_unavailable'` when none was
  /// observed, `'failed'` with a provider `reason`/`errorCode` when the
  /// provider integration failed, or `'disabled'` when push is configured off.
  /// Tokens, token hashes and fingerprints are never reported in any field.
  void reportPushRegistration({
    required String state,
    String? provider,
    String? outcome,
    String? reason,
    String? errorCode,
    Map<String, Object?>? extra,
  }) {
    callReportV2Owner.pushObservation(
      TelnyxV2Fact.pushRegistration(
        state: state,
        observationSource: TelnyxV2PushVocabulary.sourceSdkEntry,
        provider: provider,
        outcome: outcome,
        reason: reason,
        errorCode: errorCode,
        extra: extra,
      ),
    );
  }

  TelnyxV2PushContext? _resolveReportedPushContext(
    String? voiceSdkId,
    String? callId,
    String? messageKind,
    String? provider,
    String? channel,
  ) {
    final delivery = _deliveryFor(
      voiceSdkId: voiceSdkId,
      callId: callId,
      messageKind:
          messageKind ?? TelnyxV2PushVocabulary.messageKindIncomingCall,
    );
    if (delivery == null) return null;
    return TelnyxV2PushContext(
      pushId: delivery.pushId,
      provider: provider ?? delivery.provider,
      channel: channel ?? delivery.channel,
      messageKind: delivery.messageKind ?? messageKind,
    );
  }

  /// Completes one host-reported push-family observation: resolves its push
  /// context and, when the observation belongs to a cleanup delivery
  /// (`missed_call` / `answered_elsewhere`) with a known call id, merges the
  /// correlated incoming delivery's push id into the extra. Existing extra
  /// keys are never dropped, and the extra is left untouched when the
  /// observation already carries the incoming delivery's own push id (a
  /// removal recorded under the incoming delivery) or no mapping is known.
  Future<(TelnyxV2PushContext?, Map<String, Object?>?)>
      _completeReportedPushContext({
    required String? voiceSdkId,
    required String? callId,
    required String? messageKind,
    String? provider,
    String? channel,
    Map<String, Object?>? extra,
  }) async {
    final push = _resolveReportedPushContext(
      voiceSdkId,
      callId,
      messageKind,
      provider,
      channel,
    );
    final mergedExtra = await _mergeIncomingPushExtra(
      callId: callId,
      push: push,
      extra: extra,
    );
    return (push, mergedExtra);
  }

  /// The extra carrying `incoming_push_id` for one cleanup-delivery
  /// observation, or [extra] unchanged when nothing must be added. The
  /// observation's own push id matching the recorded incoming id — the
  /// removal recorded under the incoming delivery — adds nothing.
  Future<Map<String, Object?>?> _mergeIncomingPushExtra({
    required String? callId,
    required TelnyxV2PushContext? push,
    Map<String, Object?>? extra,
  }) async {
    final kind = push?.messageKind;
    if (kind != TelnyxV2PushVocabulary.messageKindMissedCall &&
        kind != TelnyxV2PushVocabulary.messageKindAnsweredElsewhere) {
      return extra;
    }
    if (callId == null || callId.isEmpty) return extra;
    String? incomingPushId;
    try {
      incomingPushId = await IncomingPushIdStore.incomingPushIdForCall(callId);
    } catch (_) {
      return extra;
    }
    if (incomingPushId == null || incomingPushId == push?.pushId) {
      return extra;
    }
    return <String, Object?>{
      ...?extra,
      extraIncomingPushIdKey: incomingPushId,
    };
  }

  /// Releases resources owned by this client.
  void dispose() {
    if (_disposed) return;
    callReportV2Owner.shutdown();

    final shouldCloseSocket = !_closed;
    _disposed = true;
    _closed = true;
    _resetCallRecovery();
    _clearTokenExpiryTimer();
    _requestTimeoutTracker?.cancelAll();
    _invalidateConnectionGeneration();
    _invalidateGatewayResponseTimer();
    _resetGatewayCounters();
    _cancelPendingAnswerTimeout();
    _cancelReconnectionTimers();
    _cancelConnectivitySubscription();
    // Dispose also ends push handling and any pending recovery intent: drop
    // the in-memory push identity and flags so the next client instance
    // starts clean (VSDK-1197, PR #355 review).
    _isCallFromPush = false;
    _reattachRecovery = false;
    _pushMetaData = null;
    clearPushMetaData();
    _registered = false;
    _connected = false;
    _connectionStatus = ConnectionStatus.disconnected;
    if (shouldCloseSocket) {
      _closeSocketSafely();
    }
    _disposeLatencyTracker();
    if (_streamControllersInitialized) {
      _errorStreamController.close();
      _warningStreamController.close();
      _streamControllersInitialized = false;
    }
  }

  /// Disposes the client after giving the V2 telemetry owner a bounded window
  /// ([telemetryFlushWait], default 3 s) to drain queued observations to the
  /// telemetry transport. Short-lived clients (for example a push-decline temp
  /// client inside a background isolate) otherwise have their queued facts
  /// rejected by [dispose]'s immediate owner shutdown before the transport
  /// ever sees them. Facts still pending after the deadline are dropped by
  /// the owner shutdown, so this can never hang longer than the window.
  Future<void> disposeAfterTelemetryFlush({
    Duration telemetryFlushWait = const Duration(seconds: 3),
  }) async {
    await callReportV2Owner.flushShutdown(maxWait: telemetryFlushWait);
    dispose();
  }

  /// Upper bound for awaiting a full Call Report V2 flush (drain + linger),
  /// mirroring the native SDK's `CALL_REPORT_V2_FLUSH_TIMEOUT_MS` (t057).
  static const Duration callReportV2FlushTimeout = Duration(milliseconds: 4000);

  /// Linger after the drain so the shared telemetry runtime forwards the
  /// handed frames before the transport is closed or the network is blocked
  /// again: a drained queue means the records left the local queue, not that
  /// the server received them (t057). The window is owned by the reporting
  /// owner so the flush waits share one timing seam.
  static const Duration callReportV2FlushLinger = CallReportV2Owner.flushLinger;

  /// Waits at most [timeout] (hard cap [callReportV2FlushTimeout]) for every
  /// locally recorded Call Report V2 frame to leave this process: first a
  /// bounded drain of the pending queue (observations handed to the telemetry
  /// transport), then a linger ([callReportV2FlushLinger]) so the proxy
  /// forwards the handed frames before the transport is closed or the network
  /// is blocked again.
  ///
  /// This is a drain plus linger, not an acknowledged flush: the shared
  /// reporting runtime exposes no acknowledgement or in-flight count and the
  /// telemetry transport carries no per-frame acks, so a returned true means
  /// the records left the local queue and lingered, never that the server
  /// received them. The linger runs regardless of the drain outcome so
  /// partially handed frames still get forwarded.
  ///
  /// Returns promptly (true, nothing to wait for) when reporting is disabled,
  /// the owner is shut down, the configuration is capture-only, or nothing is
  /// pending. Best effort only; never block a call's critical path: await it
  /// in app-scoped cleanup after the call action completed (for example
  /// before ending a call foreground service).
  Future<bool> awaitCallReportV2Flush({
    Duration timeout = callReportV2FlushTimeout,
  }) async {
    if (!callReportV2Owner.sendsToServer) return true;
    final boundedTimeout =
        timeout > callReportV2FlushTimeout ? callReportV2FlushTimeout : timeout;
    final drainBudget = boundedTimeout - callReportV2FlushLinger;
    bool drained;
    try {
      drained = await callReportV2Owner.awaitDrain(
        drainBudget < Duration.zero ? Duration.zero : drainBudget,
      );
    } catch (_) {
      drained = false;
    }
    // The linger runs regardless of the drain outcome so partially handed
    // frames still get forwarded.
    await callReportV2Owner.lingerForFlush();
    return drained;
  }

  /// WebSocket Event Handlers
  void _onOpen() {
    GlobalLogger(
      onReport: callReportV2Owner.consoleLog,
    ).i('TelnyxClient._onOpen: WebSocket connected event triggered.');
    // E4: after an abrupt close, cycle the native telemetry transport on the
    // reconnect so the records queued while it was dead are flushed once
    // connectivity returns. A first connect never cycles it.
    if (_telemetryRefreshOnOpen) {
      _telemetryRefreshOnOpen = false;
      callReportV2Owner.refreshTelemetryTransport();
    }
  }

  void _onClose(bool wasClean, int code, String reason) {
    if (_disposed) return;
    final connectionGeneration = _connectionGeneration;

    GlobalLogger(onReport: callReportV2Owner.consoleLog).i('WebSocket closed');
    if (wasClean && WebSocketUtils.isTransportError(code)) {
      // dart:io reports a transport failure (network loss) as a 1002 close,
      // which the legacy classification counts as clean. Report it like the
      // JS `ws.onerror` WEBSOCKET_ERROR without changing that classification
      // (region fallback and reconnect behavior stay as they are).
      emitStructuredErrorCode(
        TelnyxErrorCodes.webSocketError,
        message: 'WebSocket transport error [$code, $reason]',
      );
    }
    if (wasClean == false) {
      _telemetryRefreshOnOpen = true;
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).i('WebSocket abrupt disconnection');
      // Structured (non-fatal) WebSocket runtime error (VSDK-415).
      emitStructuredErrorCode(
        TelnyxErrorCodes.webSocketError,
        message: 'WebSocket closed unexpectedly [$code, $reason]',
      );

      // When auto-reconnect is disabled and this is not an intentional
      // disconnect, emit RECONNECTION_FAILED_WITH_NO_AUTO_RECONNECT (36005)
      // so the app knows the session won't recover automatically (VSDK-397).
      if (!_autoReconnectLogin && !_explicitDisconnectInProgress) {
        emitWarningCode(
          TelnyxWarningCodes.reconnectionFailedWithNoAutoReconnect,
          reason: 'auto_reconnect_disabled',
          source: 'socket_close',
        );
      }
    }

    // Handle region fallback if connection failed and fallback is enabled.
    // Uses a typed copy helper to preserve *every* Config option from the
    // current config, only changing the region to Region.auto. This prevents
    // silent option loss (e.g. enableStructuredErrors, ICE servers, timeouts)
    // that the prior hand-written constructors dropped (VSDK-415/416 B1).
    if (!wasClean &&
        _currentConfig != null &&
        _currentConfig!.region != Region.auto &&
        _currentConfig!.fallbackOnRegionFailure &&
        !_isRegionFallbackAttempt) {
      GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
        'Connection failed with region ${_currentConfig!.region.value}, attempting fallback to auto region',
      );
      _isRegionFallbackAttempt = true;

      // Capture the auto-region fallback config NOW, before scheduling, so the
      // timer callback does not dereference the mutable _currentConfig field
      // (which may be reassigned by a concurrent connect/disconnect before the
      // timer fires). A captured immutable copy is race-free (VSDK-415/416).
      final fallbackConfig = _copyConfigWithAutoRegion(_currentConfig!);

      // Retry connection with the auto-region copy after a short delay.
      _scheduleConnectionTimer(const Duration(milliseconds: 1000), () {
        if (fallbackConfig is TokenConfig) {
          connectWithToken(fallbackConfig);
        } else if (fallbackConfig is CredentialConfig) {
          connectWithCredential(fallbackConfig);
        }
      }, generation: connectionGeneration);
    }
  }

  /// Build a copy of [config] with the region changed to [Region.auto],
  /// preserving every other Config option exactly.
  ///
  /// Used by the region-fallback path in [_onClose] so no option is silently
  /// dropped. A single typed helper prevents omissions that a hand-written
  /// constructor list would be prone to (VSDK-415/416 B1).
  Config _copyConfigWithAutoRegion(Config config) {
    if (config is TokenConfig) {
      return _copyTokenConfigWithRegion(config, Region.auto);
    } else if (config is CredentialConfig) {
      return _copyCredentialConfigWithRegion(config, Region.auto);
    }
    // Unreachable for the two concrete Config subclasses in use; defensive.
    return config;
  }

  /// Copies a [TokenConfig] preserving every field except [region].
  TokenConfig _copyTokenConfigWithRegion(TokenConfig c, Region region) {
    return TokenConfig(
      sipToken: c.sipToken,
      sipCallerIDName: c.sipCallerIDName,
      sipCallerIDNumber: c.sipCallerIDNumber,
      notificationToken: c.notificationToken,
      autoReconnect: c.autoReconnect,
      logLevel: c.logLevel,
      debug: c.debug,
      ringTonePath: c.ringTonePath,
      ringbackPath: c.ringbackPath,
      customLogger: c.customLogger,
      reconnectionTimeout: c.reconnectionTimeout,
      pushAnswerTimeout: c.pushAnswerTimeout,
      region: region,
      fallbackOnRegionFailure: c.fallbackOnRegionFailure,
      forceRelayCandidate: c.forceRelayCandidate,
      iceServers: c.iceServers,
      serverConfiguration: c.serverConfiguration,
      callReportInterval: c.callReportInterval,
      callReportLogLevel: c.callReportLogLevel,
      callReportMaxLogEntries: c.callReportMaxLogEntries,
      enableCallReports: c.enableCallReports,
      debugOutput: c.debugOutput,
      debugLogLevel: c.debugLogLevel,
      debugLogMaxEntries: c.debugLogMaxEntries,
      callReportFlushInterval: c.callReportFlushInterval,
      prefetchIceCandidates: c.prefetchIceCandidates,
      autoRecoverCalls: c.autoRecoverCalls,
      hangupOnBeforeUnload: c.hangupOnBeforeUnload,
      maxReconnectAttempts: c.maxReconnectAttempts,
      enableStructuredErrors: c.enableStructuredErrors,
      enableSignalingHealthMonitor: c.enableSignalingHealthMonitor,
      mediaPermissionsRecovery: c.mediaPermissionsRecovery,
      pushNotificationEnvironment: c.pushNotificationEnvironment,
      mobileSdkName: c.mobileSdkName,
      mobileSdkVersion: c.mobileSdkVersion,
    );
  }

  CredentialConfig _copyCredentialConfigWithRegion(
    CredentialConfig c,
    Region region,
  ) {
    return CredentialConfig(
      sipUser: c.sipUser,
      sipPassword: c.sipPassword,
      sipCallerIDName: c.sipCallerIDName,
      sipCallerIDNumber: c.sipCallerIDNumber,
      notificationToken: c.notificationToken,
      autoReconnect: c.autoReconnect,
      logLevel: c.logLevel,
      debug: c.debug,
      ringTonePath: c.ringTonePath,
      ringbackPath: c.ringbackPath,
      customLogger: c.customLogger,
      reconnectionTimeout: c.reconnectionTimeout,
      pushAnswerTimeout: c.pushAnswerTimeout,
      region: region,
      fallbackOnRegionFailure: c.fallbackOnRegionFailure,
      forceRelayCandidate: c.forceRelayCandidate,
      iceServers: c.iceServers,
      serverConfiguration: c.serverConfiguration,
      callReportInterval: c.callReportInterval,
      callReportLogLevel: c.callReportLogLevel,
      callReportMaxLogEntries: c.callReportMaxLogEntries,
      enableCallReports: c.enableCallReports,
      debugOutput: c.debugOutput,
      debugLogLevel: c.debugLogLevel,
      debugLogMaxEntries: c.debugLogMaxEntries,
      callReportFlushInterval: c.callReportFlushInterval,
      prefetchIceCandidates: c.prefetchIceCandidates,
      autoRecoverCalls: c.autoRecoverCalls,
      hangupOnBeforeUnload: c.hangupOnBeforeUnload,
      maxReconnectAttempts: c.maxReconnectAttempts,
      enableStructuredErrors: c.enableStructuredErrors,
      enableSignalingHealthMonitor: c.enableSignalingHealthMonitor,
      mediaPermissionsRecovery: c.mediaPermissionsRecovery,
      pushNotificationEnvironment: c.pushNotificationEnvironment,
      mobileSdkName: c.mobileSdkName,
      mobileSdkVersion: c.mobileSdkVersion,
    );
  }

  void _onMessage(dynamic data) async {
    if (_isTornDown) return;

    // Every inbound WebSocket message is signaling activity.
    recoverySignaling.onInboundFrame();

    GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
      'TelnyxClient._onMessage: RAW WebSocket data received: ${data?.toString().trim()}',
    );

    if (data != null) {
      final messageString = data.toString().trim();
      if (messageString.isNotEmpty) {
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).i('TxSocket :: $messageString');

        try {
          final Map<String, dynamic> messageJson = jsonDecode(messageString);
          final serverResult = messageJson['result'];
          if (serverResult is Map && serverResult['sessid'] is String) {
            _v2ServerSessionId = serverResult['sessid'] as String;
            _adoptServerSessionId(serverResult);
            callReportV2Owner.signalingContext(
              _connectionGeneration,
              voiceSdkId,
              _v2ServerSessionId,
            );
          }

          if (messageJson.containsKey('error')) {
            final errorJson = jsonEncode(messageJson);
            _logger.log(
              LogLevel.info,
              'Received WebSocket message - Contains Error :: $errorJson',
            );
            final ReceivedResult errorResult = ReceivedResult.fromJson(
              messageJson,
            );
            // An error response still proves the signaling path is alive.
            // Only a recovery request with the same id is resolved by it.
            recoverySignaling.onResponse(errorResult.id, messageJson);
            if (errorResult.id != null) {
              _requestTimeoutTracker?.resolve(errorResult.id!);
            }
            final TelnyxSocketError error = TelnyxSocketError(
              errorCode: errorResult.error?.errorCode ?? 0,
              errorMessage: errorResult.error?.errorMessage ?? 'Unknown error',
            );
            onSocketErrorReceived.call(error);
            // Structured error alongside the legacy callback (VSDK-415).
            _emitStructuredForSocketError(error);
          } else if (messageJson.containsKey('result')) {
            final paramJson = jsonEncode(messageJson);
            _logger.log(
              LogLevel.info,
              'Received WebSocket message - Contains Result :: $paramJson',
            );

            final ReceivedResult stateMessage = ReceivedResult.fromJson(
              messageJson,
            );
            // Resolve the recovery probe / updateMedia with this exact id.
            // Unrelated inbound frames never resolve them.
            final isRecoveryResponse =
                recoverySignaling.onResponse(stateMessage.id, messageJson);
            // Resolve any pending request-timeout timer for this response.
            if (stateMessage.id != null) {
              _requestTimeoutTracker?.resolve(stateMessage.id!);
            }
            final mainMessage = ReceivedMessage(
              jsonrpc: stateMessage.jsonrpc,
              method: SocketMethod.gatewayState,
              stateParams: stateMessage.resultParams?.stateParams,
            );

            if (stateMessage.resultParams != null) {
              final observedGateway =
                  stateMessage.resultParams?.stateParams?.state;
              if (observedGateway != null)
                callReportV2Owner.gateway(observedGateway, source: 'result');
              if (stateMessage.id != null &&
                  stateMessage.id == _v2ObservedGatewayRpcId) {
                // Observation-only reconnect poll: reported above, never
                // touches registration, timers or errors.
                _v2ObservedGatewayRpcId = null;
                return;
              }
              switch (stateMessage.resultParams?.stateParams?.state) {
                case GatewayState.reged:
                  {
                    if (!_registered) {
                      GlobalLogger(
                        onReport: callReportV2Owner.consoleLog,
                      ).i('GATEWAY REGISTERED :: ${stateMessage.toString()}');
                      _invalidateGatewayResponseTimer();
                      _resetGatewayCounters();
                      gatewayState = GatewayState.reged;
                      callReportV2Owner.clientReady();

                      // Complete registration latency tracking
                      latencyTracker.completeRegistrationTracking();

                      // Store call_report_id for call report authentication
                      callReportId =
                          stateMessage.resultParams?.stateParams?.callReportId;
                      if (callReportId != null) {
                        GlobalLogger(
                          onReport: callReportV2Owner.consoleLog,
                        ).d('CallReportId received: $callReportId');
                      }
                      _waitingForReg = false;
                      // Capture the server-provided voice_sdk_id *before* the
                      // push-driven path clears _pushMetaData below, otherwise
                      // the reconnect token would be lost (VSDK-418).
                      final registeredVoiceSdkId = voiceSdkId;
                      final message = TelnyxMessage(
                        socketMethod: SocketMethod.clientReady,
                        message: mainMessage,
                      );
                      onSocketMessageReceived.call(message);
                      if (_isCallFromPush) {
                        //sending attach Call
                        final String platform =
                            defaultTargetPlatform == TargetPlatform.android
                                ? 'android'
                                : 'ios';
                        // VSUP-278: prefer the caller-supplied
                        // push_notification_environment (set on the active
                        // CredentialConfig / TokenConfig) so a `--release`
                        // build signed with a development APNs entitlement
                        // advertises `development` on the wire; fall back to
                        // the legacy `kDebugMode`-derived value when the
                        // caller did not set the override.
                        final activeConfig =
                            _storedCredentialConfig ?? _storedTokenConfig;
                        final String pushEnvironment =
                            activeConfig?.pushNotificationEnvironment ??
                                (kDebugMode ? 'development' : 'production');
                        // Mobile SDK identity (VSDK-769). Resolve the identity
                        // pair from the active login config (preferring the
                        // credential config to match the wire convention used
                        // elsewhere in this file). Falls back to the SDK
                        // defaults when no override is present.
                        final userVariablesMap = <dynamic, dynamic>{
                          'push_notification_environment': pushEnvironment,
                          'push_notification_provider': platform,
                          'mobile_sdk_name': activeConfig?.effectiveSdkName ??
                              'webrtc-flutter',
                          'mobile_sdk_version':
                              activeConfig?.effectiveSdkVersion ??
                                  VersionUtils.getSDKVersion(),
                        };
                        final AttachCallMessage attachCallMessage =
                            AttachCallMessage(
                          method: SocketMethod.attachCall,
                          id: const Uuid().v4(),
                          params: Params(
                            userVariables: userVariablesMap,
                            mobileSdkName: activeConfig?.effectiveSdkName ??
                                'webrtc-flutter',
                            mobileSdkVersion:
                                activeConfig?.effectiveSdkVersion ??
                                    VersionUtils.getSDKVersion(),
                          ),
                          jsonrpc: '2.0',
                        );
                        GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
                          'attachCallMessage :: ${attachCallMessage.toJson()}',
                        );
                        txSocket.send(jsonEncode(attachCallMessage));
                        _isCallFromPush = false;
                        _pushMetaData = null;
                        clearPushMetaData();
                      }
                      _registered = true;
                      _updateConnectionStatus();

                      // Persist reconnect session identifiers and attempt any
                      // pending startup reattachment (VSDK-418). The captured
                      // voice_sdk_id survives the push-path clear above.
                      unawaited(
                        _persistReconnectSession(
                          voiceSdkIdOverride: registeredVoiceSdkId,
                        ),
                      );
                      unawaited(_attemptPendingReattach());
                    }
                    break;
                  }
                case GatewayState.failed:
                  {
                    GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
                      'GATEWAY REGISTRATION FAILED :: ${stateMessage.toString()}',
                    );
                    gatewayState = GatewayState.failed;
                    _invalidateGatewayResponseTimer();

                    // Attempt reconnection if autoReconnect is enabled and retry limit not reached
                    if (_autoReconnectLogin &&
                        _connectRetryCounter < Constants.retryConnectTime) {
                      _connectRetryCounter++;
                      GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
                        'Attempting reconnection :: attempt $_connectRetryCounter / ${Constants.retryConnectTime}',
                      );
                      _attemptReconnection();
                    } else {
                      final error = TelnyxSocketError(
                        errorCode: TelnyxErrorConstants.gatewayFailedErrorCode,
                        errorMessage: TelnyxErrorConstants.gatewayFailedError,
                      );
                      onSocketErrorReceived(error);
                      // Structured error alongside legacy callback (VSDK-415).
                      emitStructuredErrorCode(
                        TelnyxErrorCodes.gatewayFailed,
                        message: TelnyxErrorConstants.gatewayFailedError,
                      );
                    }
                    break;
                  }
                case GatewayState.failWait:
                  {
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).i('GATEWAY FAIL_WAIT :: ${stateMessage.toString()}');
                    gatewayState = GatewayState.failWait;

                    // Attempt reconnection if autoReconnect is enabled and retry limit not reached
                    if (_autoReconnectLogin &&
                        _connectRetryCounter < Constants.retryConnectTime) {
                      _connectRetryCounter++;
                      GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
                        'Attempting reconnection :: attempt $_connectRetryCounter / ${Constants.retryConnectTime}',
                      );
                      _attemptReconnection();
                    } else {
                      _invalidateGatewayResponseTimer();
                      const failWaitMessage =
                          'Gateway registration has received fail wait response';
                      final error = TelnyxSocketError(
                        errorCode: TelnyxErrorConstants.gatewayFailedErrorCode,
                        errorMessage: failWaitMessage,
                      );
                      onSocketErrorReceived(error);
                      // Structured error alongside legacy callback (VSDK-415).
                      emitStructuredErrorCode(
                        TelnyxErrorCodes.gatewayFailed,
                        message: failWaitMessage,
                      );
                    }
                    break;
                  }
                case GatewayState.unreged:
                  {
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).i('GATEWAY UNREGED :: ${stateMessage.toString()}');
                    gatewayState = GatewayState.unreged;
                    break;
                  }
                case GatewayState.register:
                  {
                    _logger.log(
                      LogLevel.info,
                      'GATEWAY REGISTERING :: ${stateMessage.toString()}',
                    );
                    gatewayState = GatewayState.register;
                    break;
                  }
                case GatewayState.unregister:
                  {
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).i('GATEWAY UNREGISTERED :: ${stateMessage.toString()}');
                    gatewayState = GatewayState.unregister;
                    break;
                  }
                case GatewayState.attached:
                  {
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).i('GATEWAY ATTACHED :: ${stateMessage.toString()}');
                    break;
                  }
                default:
                  {
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).i('$stateMessage');
                  }
              }

              // Handle updateMedia response - check the raw JSON data directly
              try {
                final Map<String, dynamic> rawData = jsonDecode(
                  data.toString(),
                );
                if (rawData.containsKey('result') && rawData['result'] is Map) {
                  final resultMap = rawData['result'] as Map<String, dynamic>;
                  if (resultMap['action'] == 'updateMedia' &&
                      isRecoveryResponse) {
                    // Applied by the call's recovery monitor.
                    GlobalLogger(onReport: callReportV2Owner.consoleLog)
                        .i('Received recovery updateMedia response');
                  } else if (resultMap['action'] == 'updateMedia' &&
                      recoverySignaling.ownsUpdateMediaResponse(
                        stateMessage.id,
                        resultMap['callID'] as String?,
                      )) {
                    // Only the answer to the recovery request's own id may
                    // touch the peer while recovery owns negotiation, and a
                    // late answer to an expired request never does.
                    GlobalLogger(onReport: callReportV2Owner.consoleLog).w(
                      'Ignoring stale updateMedia response '
                      '(id=${stateMessage.id})',
                    );
                  } else if (resultMap['action'] == 'updateMedia') {
                    GlobalLogger(onReport: callReportV2Owner.consoleLog)
                        .i('Received updateMedia response');

                    final updateMediaResponse = UpdateMediaResponse.fromJson(
                      resultMap,
                    );

                    // Find the call and handle the response
                    final callId = updateMediaResponse.callID;
                    final call = calls[callId];
                    if (call?.peerConnection != null) {
                      await call!.peerConnection!.handleUpdateMediaResponse(
                        updateMediaResponse,
                      );
                    }
                  } else {
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).i('Not an updateMedia response');
                    // JS parity: the gateway's answer to the invite moves the
                    // call to `trying` (BaseCall invite reply → State.Trying).
                    // A pre-answer attach reply is not re-reported as trying.
                    final replyCallId = resultMap['callID'];
                    if (replyCallId is String) {
                      final call = calls[replyCallId];
                      if (call != null &&
                          !call.isReconnection &&
                          (call.callState == CallState.newCall ||
                              call.callState == CallState.connecting)) {
                        call.callReportV2Binding?.wireState(V2CallState.trying);
                      }
                    }
                  }
                }
              } catch (e) {
                GlobalLogger(
                  onReport: callReportV2Owner.consoleLog,
                ).e('Error parsing updateMedia response: $e');
              }
            }
          } else if (messageJson.containsKey('method')) {
            //Received Telnyx Method Message
            final ReceivedMessage clientReadyMessage = ReceivedMessage.fromJson(
              messageJson,
            );
            if (clientReadyMessage.voiceSdkId != null) {
              // The reconnect identity is never INFO-logged (VSDK-1319
              // review); LogCollector redaction covers the legacy form as a
              // defense for log streams outside this SDK.
              GlobalLogger(
                onReport: callReportV2Owner.consoleLog,
              ).i('VoiceSdkID :: (redacted)');
              _pushMetaData = PushMetaData(
                callerNumber: null,
                callerName: null,
                voiceSdkId: clientReadyMessage.voiceSdkId,
              );
              callReportV2Owner.signalingContext(
                _connectionGeneration,
                voiceSdkId,
                _v2ServerSessionId,
              );
            } else {
              GlobalLogger(
                onReport: callReportV2Owner.consoleLog,
              ).e('VoiceSdkID not found');
            }
            GlobalLogger(
              onReport: callReportV2Owner.consoleLog,
            ).i('Received WebSocket message - Contains Method :: $messageJson');
            switch (messageJson['method']) {
              case SocketMethod.ping:
                {
                  final result = Result(message: 'PONG', sessid: sessid);
                  final pongMessage = PongMessage(
                    jsonrpc: JsonRPCConstant.jsonrpc,
                    id: const Uuid().v4(),
                    result: result,
                  );
                  final String jsonPongMessage = jsonEncode(pongMessage);
                  txSocket.send(jsonPongMessage);
                  break;
                }
              case SocketMethod.clientReady:
                {
                  // The V2 client_ready fact is reported on the REGED gateway
                  // answer (like JS/native), after that frame was mirrored, so
                  // the shared core reports its params (call_report_id,
                  // gateway_state, server_result).
                  if (gatewayState != GatewayState.reged) {
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).i('Retrieving Gateway state...');
                    if (_waitingForReg) {
                      _requestGatewayStatus();
                      _gatewayResponseTimer = Timer(
                        Duration(milliseconds: Constants.gatewayResponseDelay),
                        () {
                          if (_isTornDown) return;

                          if (_registrationRetryCounter <
                              Constants.retryRegisterTime) {
                            if (_waitingForReg) {
                              _onMessage(data);
                            }
                            _registrationRetryCounter++;
                          } else {
                            GlobalLogger(
                              onReport: callReportV2Owner.consoleLog,
                            ).i('GATEWAY REGISTRATION TIMEOUT');
                            final error = TelnyxSocketError(
                              errorCode:
                                  TelnyxErrorConstants.gatewayTimeoutErrorCode,
                              errorMessage:
                                  TelnyxErrorConstants.gatewayTimeoutError,
                            );
                            onSocketErrorReceived(error);
                          }
                        },
                      );
                    }
                  } else {
                    // Already REGED (a recovery reconnect keeps the gateway
                    // registration): this notification is the session's
                    // ready point, so V2 reports it here and polls the
                    // gateway for observation only.
                    callReportV2Owner.clientReady();
                    _requestGatewayObservation();
                    final message = TelnyxMessage(
                      socketMethod: SocketMethod.clientReady,
                      message: clientReadyMessage,
                    );
                    onSocketMessageReceived.call(message);
                  }
                  break;
                }
              case SocketMethod.invite:
                {
                  GlobalLogger(
                    onReport: callReportV2Owner.consoleLog,
                  ).i('INCOMING INVITATION :: $messageJson');
                  final ReceivedMessage invite = ReceivedMessage.fromJson(
                    messageJson,
                  );
                  final message = TelnyxMessage(
                    socketMethod: SocketMethod.invite,
                    message: invite,
                  );

                  final Call offerCall = _createCall()
                    ..reportingCallerName = invite.inviteParams?.callerIdName
                    ..reportingCallerNumber =
                        invite.inviteParams?.callerIdNumber
                    ..reportingDestinationNumber =
                        invite.inviteParams?.calleeIdNumber
                    ..callId = invite.inviteParams?.callID;
                  updateCall(offerCall);
                  // JS parity: the inbound call's state path starts at new.
                  offerCall.callReportV2Binding?.created();

                  // Register the incoming call with CallManager so the app can
                  // query callManager.hasActiveCall to decide how to handle it.
                  callManager.registerCall(offerCall);

                  // Mark invite received for latency tracking
                  if (offerCall.callId != null) {
                    latencyTracker
                      ..startCallTracking(offerCall.callId!, isOutbound: false)
                      ..markInviteReceived(offerCall.callId!);
                  }

                  onSocketMessageReceived.call(message);

                  offerCall.callHandler.changeState(CallState.ringing);
                  if (!_pendingAnswerFromPush) {
                    offerCall.playRingtone(_ringtonePath);
                    offerCall.callHandler.changeState(CallState.ringing);
                  } else {
                    // Cancel the pending answer timeout since INVITE arrived
                    _cancelPendingAnswerTimeout();

                    _observePushAttachmentArrival(invite.inviteParams?.callID);

                    // Auto-answer from push notification
                    if (callManager.hasActiveCall) {
                      callManager.holdCurrentAndAcceptIncoming(
                        offerCall.callId!,
                        (callId) => acceptCall(
                          invite.inviteParams!,
                          invite.inviteParams!.calleeIdName ?? '',
                          invite.inviteParams!.callerIdNumber ?? '',
                          'State',
                          answeredDeviceToken: _answeredDeviceToken,
                        ),
                      );
                    } else {
                      offerCall.acceptCall(
                        invite.inviteParams!,
                        invite.inviteParams!.calleeIdName ?? '',
                        invite.inviteParams!.callerIdNumber ?? '',
                        'State',
                        answeredDeviceToken: _answeredDeviceToken,
                      );
                    }
                    _pendingAnswerFromPush = false;
                    _answeredDeviceToken = null; // Clear after use
                    offerCall.callHandler.changeState(CallState.connecting);
                  }
                  if (_pendingDeclineFromPush) {
                    offerCall.endCall();
                    offerCall.callHandler.changeState(CallState.done);
                    _pendingDeclineFromPush = false;
                  }
                  break;
                }
              case SocketMethod.attach:
                {
                  GlobalLogger(
                    onReport: callReportV2Owner.consoleLog,
                  ).i('ATTACH RECEIVED :: $messageJson');
                  final ReceivedMessage invite = ReceivedMessage.fromJson(
                    messageJson,
                  );
                  final message = TelnyxMessage(
                    socketMethod: SocketMethod.attach,
                    message: invite,
                  );

                  final attachCallId = invite.inviteParams?.callID;
                  _observePushAttachmentArrival(attachCallId);
                  // Preserve speakerphone state from existing call before reconnection
                  final existingCall = calls[attachCallId];
                  // Mobile flutter_webrtc commonly omits the non-standard ICE
                  // networkType stat. Without a reliable VPN signal, relay
                  // escalation intentionally remains disabled.
                  // Live evidence captured by call recovery works even
                  // without call reports. Only the ATTACH for the call
                  // whose recovery armed the override receives it; it is
                  // consumed once either way.
                  final relayFromRecovery =
                      _consumeRecoveryRelayOverride(attachCallId);
                  final forceRelayCandidateForRecovery = relayFromRecovery ||
                      (existingCall
                              ?.peerConnection?.shouldForceRelayForRecovery ??
                          false);
                  if (forceRelayCandidateForRecovery) {
                    GlobalLogger(onReport: callReportV2Owner.consoleLog).w(
                      'ATTACH :: forcing relay-only ICE for stalled VPN media path on $attachCallId',
                    );
                  }
                  final bool wasSpeakerPhoneEnabled =
                      existingCall?.speakerPhone ?? false;
                  GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
                    'ATTACH :: Preserving speakerphone state: $wasSpeakerPhoneEnabled',
                  );

                  // If the SDK has active calls but this Attach's callID is
                  // not among them, the server is reattaching a session the
                  // client doesn't know about — emit warning (VSDK-397).
                  if (attachCallId != null &&
                      existingCall == null &&
                      calls.isNotEmpty) {
                    emitWarningCode(
                      TelnyxWarningCodes.unknownReattachedSession,
                      callId: attachCallId,
                      reason:
                          'Attach for callID $attachCallId does not match any active call (${calls.length} active)',
                      source: 'attach',
                    );
                  }

                  //play ringtone for web
                  final Call offerCall = _createCall()
                    ..reportingCallerName = invite.inviteParams?.callerIdName
                    ..reportingCallerNumber =
                        invite.inviteParams?.callerIdNumber
                    ..reportingDestinationNumber =
                        invite.inviteParams?.calleeIdNumber
                    ..callId = invite.inviteParams?.callID
                    ..recoveredCallId = existingCall?.callId
                    ..telnyxSessionId = existingCall?.telnyxSessionId
                    ..telnyxLegId = existingCall?.telnyxLegId
                    ..resolvedDatacenter = existingCall?.resolvedDatacenter
                    ..speakerPhone =
                        wasSpeakerPhoneEnabled; // Preserve the state
                  updateCall(offerCall);
                  // The reattached leg keeps the identifiers the original
                  // call learned from signaling.
                  offerCall.reportV2Identifiers();

                  // The backend re-attached this call. Resolve a pending
                  // recovery reattach, then retire the replaced
                  // call's recovery after its continuation has run.
                  if (attachCallId != null) {
                    _completeRecoveryReattach(attachCallId, true);
                  }
                  if (existingCall != null) {
                    unawaited(Future<void>(existingCall.disposeRecovery));
                  }

                  onSocketMessageReceived.call(message);

                  offerCall.acceptCall(
                    invite.inviteParams!,
                    invite.inviteParams!.calleeIdName ?? '',
                    invite.inviteParams!.callerIdNumber ?? '',
                    'State',
                    isAttach: true,
                    forceRelayCandidateForRecovery:
                        forceRelayCandidateForRecovery,
                  );
                  // Cancel the pending answer timeout since ATTACH arrived
                  _cancelPendingAnswerTimeout();
                  _pendingAnswerFromPush = false;
                  break;
                }
              case SocketMethod.media:
                {
                  GlobalLogger(
                    onReport: callReportV2Owner.consoleLog,
                  ).i('MEDIA RECEIVED :: $messageJson');
                  final ReceivedMessage mediaReceived =
                      ReceivedMessage.fromJson(messageJson);
                  if (mediaReceived.inviteParams?.sdp != null) {
                    final Call? mediaCall =
                        calls[mediaReceived.inviteParams?.callID];
                    if (mediaCall == null) {
                      GlobalLogger(
                        onReport: callReportV2Owner.consoleLog,
                      ).d('Error : Call  is null from Media Message');
                      _sendNoCallError();
                      return;
                    }
                    mediaCall.onRemoteSessionReceived(
                      mediaReceived.inviteParams?.sdp,
                    );
                    _earlySDP = true;
                  } else {
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).d('No SDP contained within Media Message');
                  }
                  break;
                }
              case SocketMethod.answer:
                {
                  GlobalLogger(
                    onReport: callReportV2Owner.consoleLog,
                  ).i('INVITATION ANSWERED :: $messageJson');
                  final ReceivedMessage inviteAnswer = ReceivedMessage.fromJson(
                    messageJson,
                  );
                  final Call? answerCall =
                      calls[inviteAnswer.inviteParams?.callID];
                  if (answerCall == null) {
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).d('Error : Call  is null from Answer Message');
                    _sendNoCallError();
                    return;
                  }

                  // Extract and store the telnyx_call_control_id if present
                  if (inviteAnswer.inviteParams?.telnyxCallControlId != null) {
                    answerCall.telnyxCallControlId =
                        inviteAnswer.inviteParams?.telnyxCallControlId;
                    GlobalLogger(onReport: callReportV2Owner.consoleLog).d(
                      'Telnyx Call Control ID :: ${answerCall.telnyxCallControlId}',
                    );
                  }
                  answerCall
                    ..telnyxSessionId ??=
                        inviteAnswer.inviteParams?.telnyxSessionId
                    ..telnyxLegId ??= inviteAnswer.inviteParams?.telnyxLegId
                    ..resolvedDatacenter ??= inviteAnswer
                            .inviteParams?.variables?.freeSWITCHSwitchname ??
                        inviteAnswer
                            .inviteParams?.variables?.freeSWITCHHostname;
                  answerCall.reportV2Identifiers();
                  answerCall.peerConnection?.setResolvedCallReportConnection(
                    dc: answerCall.resolvedDatacenter,
                  );
                  answerCall.peerConnection?.setCallReportIdentifiers(
                    sessionId: answerCall.telnyxSessionId,
                    legId: answerCall.telnyxLegId,
                  );

                  // Mark latency milestones for answer received
                  if (answerCall.callId != null) {
                    latencyTracker
                      ..markCallMilestone(
                        answerCall.callId!,
                        LatencyTracker.milestoneRemoteSdpReceived,
                      )
                      ..markCallAnsweredByRemote(answerCall.callId!);
                  }

                  final message = TelnyxMessage(
                    socketMethod: SocketMethod.answer,
                    message: inviteAnswer,
                  );
                  answerCall.callState = CallState.active;

                  updateCall(answerCall);

                  if (inviteAnswer.inviteParams?.sdp != null) {
                    answerCall.onRemoteSessionReceived(
                      inviteAnswer.inviteParams?.sdp,
                    );
                    onSocketMessageReceived(message);
                  } else if (_earlySDP) {
                    onSocketMessageReceived(message);
                  } else {
                    GlobalLogger(onReport: callReportV2Owner.consoleLog).d(
                      'No SDP provided for Answer or Media, cannot initialize call',
                    );
                    answerCall.endCall();
                  }
                  _earlySDP = false;
                  answerCall.stopAudio();
                  break;
                }
              case SocketMethod.bye:
                {
                  GlobalLogger(
                    onReport: callReportV2Owner.consoleLog,
                  ).i('BYE RECEIVED :: $messageJson');

                  // Parse the bye message to extract termination details
                  // Try to parse as ReceiveByeMessage first to get detailed termination info
                  ReceiveByeMessage? byeMessage;
                  CallTerminationReason? terminationReason;

                  try {
                    byeMessage = ReceiveByeMessage.fromJson(messageJson);

                    // Extract termination details if available
                    if (byeMessage.params != null) {
                      terminationReason = CallTerminationReason(
                        cause: byeMessage.params?.cause,
                        causeCode: byeMessage.params?.causeCode,
                        sipCode: byeMessage.params?.sipCode,
                        sipReason: byeMessage.params?.sipReason,
                      );

                      GlobalLogger(
                        onReport: callReportV2Owner.consoleLog,
                      ).d('Call termination reason: $terminationReason');
                    }
                  } catch (e) {
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).e('Error parsing bye message: $e');
                  }

                  // Fall back to ReceivedMessage if ReceiveByeMessage parsing failed
                  final ReceivedMessage bye = ReceivedMessage.fromJson(
                    messageJson,
                  );
                  final String? callId =
                      byeMessage?.params?.callID ?? bye.inviteParams?.callID;

                  final Call? byeCall = calls[callId];
                  if (byeCall == null) {
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).d('Error: Call is null from Bye Message');
                    _sendNoCallError();
                    return;
                  }

                  final message = TelnyxMessage(
                    socketMethod: SocketMethod.bye,
                    message: bye,
                  );
                  onSocketMessageReceived(message);

                  // The SIP Call-ID travels only when the BYE carried one
                  // (never invented); queued before the call_ended fact.
                  byeCall
                      .reportV2SipCallIdFromBye(byeMessage?.params?.sipCallId);
                  byeCall.stopAudio();
                  byeCall.markRemoteHangupForReporting(terminationReason);
                  byeCall.peerConnection?.closeSession();

                  // Update call state with termination reason
                  byeCall.callHandler.changeState(
                    CallState.done.withTerminationReason(terminationReason),
                  );

                  calls.remove(byeCall.callId);
                  discardCallRecoveryState(byeCall.callId);

                  // Cancel latency tracking for this call
                  if (byeCall.callId != null) {
                    latencyTracker.cancelCallTracking(byeCall.callId!);
                  }

                  // Let CallManager handle multi-call cleanup (auto-unhold held
                  // calls if this was the current active call).
                  if (byeCall.callId != null) {
                    callManager.onByeReceived(byeCall.callId!);
                  }
                  break;
                }
              case SocketMethod.ringing:
                {
                  GlobalLogger(
                    onReport: callReportV2Owner.consoleLog,
                  ).i('RINGING RECEIVED :: $messageJson');
                  final ReceivedMessage ringing = ReceivedMessage.fromJson(
                    messageJson,
                  );
                  final Call? ringingCall = calls[ringing.inviteParams?.callID];
                  if (ringingCall == null) {
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).d('Error : Call  is null from Ringing Message');
                    _sendNoCallError();
                    return;
                  }

                  // Mark remote ringing for latency tracking (outbound calls)
                  if (ringingCall.callId != null) {
                    latencyTracker.markRemoteRinging(ringingCall.callId!);
                  }

                  // Send ringing acknowledgement
                  final ringingAckResult = RingingAckResult(
                    method: SocketMethod.ringing,
                  );
                  final ringingAckMessage = RingingAckMessage(
                    jsonrpc: JsonRPCConstant.jsonrpc,
                    id: ringing.id,
                    result: ringingAckResult,
                  );
                  final String jsonRingingAckMessage = jsonEncode(
                    ringingAckMessage,
                  );
                  GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
                    'Sending ringing acknowledgement: $jsonRingingAckMessage',
                  );
                  txSocket.send(jsonRingingAckMessage);

                  GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
                    'Telnyx Leg ID :: ${ringing.inviteParams?.telnyxLegId.toString()}',
                  );
                  ringingCall
                    ..telnyxSessionId ??= ringing.inviteParams?.telnyxSessionId
                    ..telnyxLegId ??= ringing.inviteParams?.telnyxLegId
                    ..resolvedDatacenter ??=
                        ringing.inviteParams?.variables?.freeSWITCHSwitchname ??
                            ringing.inviteParams?.variables?.freeSWITCHHostname;
                  ringingCall.reportV2Identifiers();
                  ringingCall.peerConnection?.setResolvedCallReportConnection(
                    dc: ringingCall.resolvedDatacenter,
                  );
                  ringingCall.peerConnection?.setCallReportIdentifiers(
                    sessionId: ringingCall.telnyxSessionId,
                    legId: ringingCall.telnyxLegId,
                  );
                  final message = TelnyxMessage(
                    socketMethod: SocketMethod.ringing,
                    message: ringing,
                  );

                  // Process any queued ICE candidates after remote description is set (Android-style approach)
                  _processQueuedIceCandidates(ringing.inviteParams!.callID!);

                  onSocketMessageReceived(message);
                  break;
                }
              case SocketMethod.aiConversation:
                {
                  GlobalLogger(
                    onReport: callReportV2Owner.consoleLog,
                  ).i('AI CONVERSATION RECEIVED :: $messageJson');
                  final ReceivedMessage aiConversation =
                      ReceivedMessage.fromJson(messageJson);

                  // Store widget settings if available
                  if (aiConversation.aiConversationParams?.widgetSettings !=
                      null) {
                    _currentWidgetSettings =
                        aiConversation.aiConversationParams!.widgetSettings;
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).i('Widget settings updated');
                  }

                  // Process message for transcript extraction
                  _processAiConversationForTranscript(
                    aiConversation.aiConversationParams,
                  );

                  final message = TelnyxMessage(
                    socketMethod: SocketMethod.aiConversation,
                    message: aiConversation,
                  );
                  onSocketMessageReceived(message);
                  break;
                }
              case SocketMethod.candidate:
                {
                  GlobalLogger(
                    onReport: callReportV2Owner.consoleLog,
                  ).i('TRICKLE ICE CANDIDATE RECEIVED :: $messageJson');
                  final Map<String, dynamic> candidateData = jsonDecode(
                    data.toString(),
                  );

                  // Extract params from the candidate data
                  final Map<String, dynamic>? params = candidateData['params'];
                  if (params == null) {
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).w('Candidate message missing params');
                    break;
                  }

                  // Validate required fields
                  if (!CandidateUtils.hasRequiredCandidateFields(params)) {
                    GlobalLogger(onReport: callReportV2Owner.consoleLog).w(
                      'Candidate message missing required fields (candidate, sdpMid, or sdpMLineIndex)',
                    );
                    break;
                  }

                  // Extract call ID using the utility method
                  final String? callId =
                      CandidateUtils.extractCallIdFromCandidate(params);
                  if (callId == null) {
                    GlobalLogger(
                      onReport: callReportV2Owner.consoleLog,
                    ).w('Could not extract call ID from candidate message');
                    break;
                  }

                  // Normalize the candidate string to handle "a=" prefix issue
                  final String candidateStr = params['candidate'] as String;
                  final String normalizedCandidate =
                      CandidateUtils.normalizeCandidateString(candidateStr);

                  // Extract other required fields
                  final String sdpMid = params['sdpMid'] as String;
                  final int sdpMLineIndex = params['sdpMLineIndex'] as int;

                  // Process and queue the candidate (Android-style approach)
                  _processAndQueueCandidate(
                    callId,
                    sdpMid,
                    sdpMLineIndex,
                    normalizedCandidate,
                  );
                  break;
                }
              case SocketMethod.endOfCandidates:
                {
                  GlobalLogger(
                    onReport: callReportV2Owner.consoleLog,
                  ).i('END OF CANDIDATES RECEIVED :: $messageJson');
                  final Map<String, dynamic> endData = jsonDecode(
                    data.toString(),
                  );

                  // Extract call ID
                  final String? callId =
                      endData['params']?['dialogParams']?['callID'];

                  if (callId != null) {
                    // Find the call and signal end of candidates
                    final Call? call = calls[callId];
                    if (call != null) {
                      GlobalLogger(
                        onReport: callReportV2Owner.consoleLog,
                      ).i('End of candidates signaled for call: $callId');
                    } else {
                      GlobalLogger(
                        onReport: callReportV2Owner.consoleLog,
                      ).w('Received endOfCandidates for unknown call: $callId');
                    }
                  }
                  break;
                }
            }
          } else {
            GlobalLogger(
              onReport: callReportV2Owner.consoleLog,
            ).i('Received and ignored empty packet');
          }
        } catch (e) {
          GlobalLogger(
            onReport: callReportV2Owner.consoleLog,
          ).e('Error parsing JSON: $e');
        }
      } else {
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).i('Received and ignored empty packet');
      }
    }
  }

  /// Process AI conversation messages for transcript extraction
  void _processAiConversationForTranscript(AiConversationParams? params) {
    if (params?.type == null) return;

    switch (params!.type) {
      case 'conversation.item.created':
        _handleConversationItemCreated(params);
        break;
      case 'response.text.delta':
        _handleResponseTextDelta(params);
        break;
      default:
        // Other AI conversation message types are ignored for transcript
        break;
    }
  }

  /// Handle user speech transcript from conversation.item.created messages
  void _handleConversationItemCreated(AiConversationParams params) {
    if (params.item?.role != 'user' ||
        params.item?.status != 'completed' ||
        params.item?.content == null ||
        params.item?.id == null) {
      return; // Only handle completed user messages with content and an ID
    }

    final textParts = <String>[];
    final imageUrls = <String>[];

    for (final c in params.item!.content!) {
      final text = c.transcript ?? c.text;
      if (text != null && text.isNotEmpty) {
        textParts.add(text);
      }
      if (c.type == 'image_url') {
        final url = c.imageUrl?.url;
        if (url != null && url.isNotEmpty) {
          imageUrls.add(url);
        }
      }
    }

    final content = textParts.join(' ');
    final finalImageUrls = imageUrls.isNotEmpty ? imageUrls : null;

    if (content.isNotEmpty || finalImageUrls != null) {
      final transcriptItem = TranscriptItem(
        id: params.item!.id!,
        role: 'user',
        content: content,
        imageUrls: finalImageUrls,
        timestamp: DateTime.now(),
      );
      _transcript.add(transcriptItem);
      onTranscriptUpdate?.call(List.unmodifiable(_transcript));
    }
  }

  /// Handle AI response text deltas from response.text.delta messages
  void _handleResponseTextDelta(AiConversationParams params) {
    if (params.delta == null || params.itemId == null) return;

    final itemId = params.itemId!;
    final delta = params.delta!;

    // Initialize buffer for this response if not exists
    _assistantResponseBuffers.putIfAbsent(itemId, () => StringBuffer());
    _assistantResponseBuffers[itemId]!.write(delta);

    // Create or update transcript item for this response
    final existingIndex = _transcript.indexWhere((item) => item.id == itemId);
    final currentContent = _assistantResponseBuffers[itemId]!.toString();

    if (existingIndex >= 0) {
      // Update existing transcript item with accumulated content
      _transcript[existingIndex] = TranscriptItem(
        id: itemId,
        role: 'assistant',
        content: currentContent,
        timestamp: _transcript[existingIndex].timestamp,
      );
    } else {
      // Create new transcript item
      final transcriptItem = TranscriptItem(
        id: itemId,
        role: 'assistant',
        content: currentContent,
        timestamp: DateTime.now(),
      );
      _transcript.add(transcriptItem);
    }

    onTranscriptUpdate?.call(List.unmodifiable(_transcript));
  }

  void _sendNoCallError() {
    final error = TelnyxSocketError(
      errorCode: 404,
      errorMessage: TelnyxErrorConstants.callNotFound,
    );
    onSocketErrorReceived(error);
  }

  void _requestGatewayStatus() {
    if (_waitingForReg) {
      final gatewayRequestParams = GatewayRequestStateParams();
      final gatewayRequestMessage = GatewayRequestMessage(
        id: const Uuid().v4(),
        method: SocketMethod.gatewayState,
        params: gatewayRequestParams,
        jsonrpc: JsonRPCConstant.jsonrpc,
      );

      final String jsonGatewayRequestMessage = jsonEncode(
        gatewayRequestMessage,
      );

      txSocket.send(jsonGatewayRequestMessage);
    }
  }

  /// The outstanding observation-only gateway poll sent by
  /// [_requestGatewayObservation].
  String? _v2ObservedGatewayRpcId;

  /// JS parity (VertoHandler ClientReady -> _checkGateway; native
  /// requestGatewayObservation): every client_ready, a reconnect's included,
  /// polls gatewayState, so a reconnect during a call reports
  /// gateway_check_started/succeeded and gateway_state on that call.
  /// Observation only, and only while call reporting is on: the answer never
  /// touches registration, timers or errors.
  void _requestGatewayObservation() {
    if (!callReportV2Owner.enabled) return;
    final id = const Uuid().v4();
    _v2ObservedGatewayRpcId = id;
    txSocket.send(
      jsonEncode(
        GatewayRequestMessage(
          id: id,
          method: SocketMethod.gatewayState,
          params: GatewayRequestStateParams(),
          jsonrpc: JsonRPCConstant.jsonrpc,
        ),
      ),
    );
  }

  void _invalidateGatewayResponseTimer() {
    _gatewayResponseTimer?.cancel();
    _gatewayResponseTimer = null;
  }

  void _resetGatewayCounters() {
    _registrationRetryCounter = 0;
    _connectRetryCounter = 0;
    _waitingForReg = true;
    gatewayState = GatewayState.idle;
  }

  /// Attempts to reconnect to the socket using the stored configuration
  /// This method is called when gateway registration fails and autoReconnect is enabled
  /// It respects the _autoReconnectLogin setting and _connectRetryCounter limits
  void _attemptReconnection() {
    if (_isTornDown) return;
    final connectionGeneration = _connectionGeneration;

    // Set reconnecting status
    if (_connectionStatus != ConnectionStatus.reconnecting) {
      _connectionStatus = ConnectionStatus.reconnecting;
      onConnectionStateChanged?.call(_connectionStatus);
    }

    // Check if autoReconnect is enabled
    if (!_autoReconnectLogin) {
      GlobalLogger(
        onReport: callReportV2Owner.consoleLog,
      ).i('AutoReconnect is disabled, not attempting reconnection');
      final error = TelnyxSocketError(
        errorCode: TelnyxErrorConstants.gatewayFailedErrorCode,
        errorMessage: 'AutoReconnect is disabled',
      );
      onSocketErrorReceived(error);
      return;
    }

    // Check if we've exceeded the retry limit
    if (_connectRetryCounter >= Constants.retryConnectTime) {
      GlobalLogger(onReport: callReportV2Owner.consoleLog).e(
        'Maximum reconnection attempts reached ($_connectRetryCounter/${Constants.retryConnectTime})',
      );
      final error = TelnyxSocketError(
        errorCode: TelnyxErrorConstants.gatewayFailedErrorCode,
        errorMessage: 'Maximum reconnection attempts reached',
      );
      onSocketErrorReceived(error);
      // Structured error alongside legacy callback (VSDK-415).
      emitStructuredErrorCode(
        TelnyxErrorCodes.reconnectionExhausted,
        message: 'Maximum reconnection attempts reached',
      );
      return;
    }

    GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
      'Attempting reconnection $_connectRetryCounter/${Constants.retryConnectTime} (autoReconnect: $_autoReconnectLogin)',
    );

    // Add a small delay before attempting reconnection to avoid overwhelming the server
    // Use exponential backoff: base delay * (2 ^ retry_count)
    final delayMs =
        Constants.reconnectTimer * (1 << (_connectRetryCounter - 1));
    _scheduleConnectionTimer(Duration(milliseconds: delayMs), () {
      if (_storedCredentialConfig != null) {
        GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
          'Attempting reconnection with credential config (attempt $_connectRetryCounter)',
        );
        // Use the existing _reconnectToSocket method for consistency
        _reconnectToSocket();
      } else if (_storedTokenConfig != null) {
        GlobalLogger(onReport: callReportV2Owner.consoleLog).i(
          'Attempting reconnection with token config (attempt $_connectRetryCounter)',
        );
        // Use the existing _reconnectToSocket method for consistency
        _reconnectToSocket();
      } else {
        GlobalLogger(
          onReport: callReportV2Owner.consoleLog,
        ).e('No stored configuration available for reconnection');
        final error = TelnyxSocketError(
          errorCode: TelnyxErrorConstants.gatewayFailedErrorCode,
          errorMessage: 'No stored configuration available for reconnection',
        );
        onSocketErrorReceived(error);
      }
    }, generation: connectionGeneration);
  }

  /// Gets the current socket connection metrics
  SocketConnectionMetrics getConnectionMetrics() {
    return txSocket.getConnectionMetrics();
  }
}
