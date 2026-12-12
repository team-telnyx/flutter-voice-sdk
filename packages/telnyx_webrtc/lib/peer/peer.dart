import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'dart:async';
import 'dart:io';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/config.dart';
import 'package:telnyx_webrtc/model/socket_method.dart';
import 'package:telnyx_webrtc/model/tx_ice_server.dart';
import 'package:telnyx_webrtc/model/verto/send/invite_answer_message_body.dart';
import 'package:telnyx_webrtc/model/verto/send/candidate_message_body.dart';
import 'package:telnyx_webrtc/model/verto/send/end_of_candidates_message_body.dart';
import 'package:telnyx_webrtc/model/verto/send/modify_message_body.dart';
import 'package:telnyx_webrtc/peer/session.dart';
import 'package:telnyx_webrtc/peer/signaling_state.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart'
    if (dart.library.js) 'package:telnyx_webrtc/tx_socket_web.dart';
import 'package:telnyx_webrtc/utils/codec_utils.dart';
import 'package:telnyx_webrtc/utils/logging/global_logger.dart';
import 'package:telnyx_webrtc/utils/stats/webrtc_stats_reporter.dart';
import 'package:telnyx_webrtc/utils/stats/call_report_collector.dart';
import 'package:telnyx_webrtc/utils/stats/call_report_log_collector.dart';
import 'package:telnyx_webrtc/utils/string_utils.dart';
import 'package:telnyx_webrtc/utils/sdp_utils.dart';
import 'package:telnyx_webrtc/utils/version_utils.dart';
import 'package:uuid/uuid.dart';
import 'package:telnyx_webrtc/model/verto/receive/received_message_body.dart';
import 'package:telnyx_webrtc/model/verto/receive/update_media_response.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/model/jsonrpc.dart';
import 'package:telnyx_webrtc/model/audio_codec.dart';
import 'package:telnyx_webrtc/model/audio_constraints.dart';
import 'package:telnyx_webrtc/utils/call_timing_benchmark.dart';
import 'package:telnyx_webrtc/utils/latency_tracker.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error_codes.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error_factory.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_warning_codes.dart';
import 'package:telnyx_webrtc/utils/stats/quality_warning_monitor.dart';
import 'package:telnyx_webrtc/model/errors/media_permission_recovery.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:telnyx_webrtc/src/recovery/call_recovery_monitor.dart';
import 'package:telnyx_webrtc/src/recovery/ice_restart_support.dart';

/// Function signature for acquiring a local media stream. Allows tests to
/// inject a deterministic `getUserMedia` implementation without a platform.
typedef GetUserMediaFn = Future<MediaStream> Function(
  Map<String, dynamic> constraints,
);

/// JS vocabulary for the peer-connection states, as reported by
/// flutter_webrtc. Unknown values collapse to null (never invented).
const Map<RTCIceConnectionState, String> iceConnectionStates = {
  RTCIceConnectionState.RTCIceConnectionStateNew: 'new',
  RTCIceConnectionState.RTCIceConnectionStateChecking: 'checking',
  RTCIceConnectionState.RTCIceConnectionStateCompleted: 'completed',
  RTCIceConnectionState.RTCIceConnectionStateConnected: 'connected',
  RTCIceConnectionState.RTCIceConnectionStateFailed: 'failed',
  RTCIceConnectionState.RTCIceConnectionStateDisconnected: 'disconnected',
  RTCIceConnectionState.RTCIceConnectionStateClosed: 'closed',
};
const Map<RTCSignalingState, String> signalingStates = {
  RTCSignalingState.RTCSignalingStateStable: 'stable',
  RTCSignalingState.RTCSignalingStateHaveLocalOffer: 'have-local-offer',
  RTCSignalingState.RTCSignalingStateHaveRemoteOffer: 'have-remote-offer',
  RTCSignalingState.RTCSignalingStateHaveLocalPrAnswer: 'have-local-pranswer',
  RTCSignalingState.RTCSignalingStateHaveRemotePrAnswer: 'have-remote-pranswer',
  RTCSignalingState.RTCSignalingStateClosed: 'closed',
};
const Map<RTCIceGatheringState, String> iceGatheringStates = {
  RTCIceGatheringState.RTCIceGatheringStateNew: 'new',
  RTCIceGatheringState.RTCIceGatheringStateGathering: 'gathering',
  RTCIceGatheringState.RTCIceGatheringStateComplete: 'complete',
};
const Map<RTCPeerConnectionState, String> peerConnectionStates = {
  RTCPeerConnectionState.RTCPeerConnectionStateNew: 'new',
  RTCPeerConnectionState.RTCPeerConnectionStateConnecting: 'connecting',
  RTCPeerConnectionState.RTCPeerConnectionStateConnected: 'connected',
  RTCPeerConnectionState.RTCPeerConnectionStateDisconnected: 'disconnected',
  RTCPeerConnectionState.RTCPeerConnectionStateFailed: 'failed',
  RTCPeerConnectionState.RTCPeerConnectionStateClosed: 'closed',
};

/// Builds the contract-shaped peer configuration extra from the RTC
/// configuration the SDK built. Only configuration the SDK set travels:
/// server URLs and whether a credential exists (never the credential
/// itself), the transport policy, the SDP semantics, and the peer-connection
/// policies the SDK spells out in every configuration it builds.
Map<String, Object?>? v2PeerConfigurationFor(Map<String, dynamic> config) {
  final servers = <Map<String, Object?>>[];
  final raw = config['iceServers'];
  if (raw is List) {
    for (final server in raw) {
      // The peer connection is built from TxIceServer.toWebRTCMap() maps
      // (`urls` a string or a list); typed servers are accepted too.
      final List<Object?> urls;
      final bool hasCredential;
      if (server is TxIceServer) {
        urls = server.urls;
        hasCredential = server.username != null || server.credential != null;
      } else if (server is Map) {
        final rawUrls = server['urls'] ?? server['url'];
        urls = rawUrls is List ? rawUrls : [rawUrls];
        hasCredential =
            server['username'] != null || server['credential'] != null;
      } else {
        continue;
      }
      for (final url in urls) {
        if (url is! String || url.isEmpty) continue;
        servers.add({
          'url': url,
          'has_credential': hasCredential,
        });
        if (servers.length >= 32) break;
      }
      if (servers.length >= 32) break;
    }
  }
  final policy = config['iceTransportPolicy'];
  final semantics = config['sdpSemantics'];
  final bundle = config['bundlePolicy'];
  final rtcpMux = config['rtcpMuxPolicy'];
  final poolSize = config['iceCandidatePoolSize'];
  final out = <String, Object?>{
    if (servers.isNotEmpty) 'ice_servers': servers,
    if (policy is String && policy.isNotEmpty) 'ice_transport_policy': policy,
    if (semantics is String && semantics.isNotEmpty) 'sdp_semantics': semantics,
    if (bundle is String && bundle.isNotEmpty) 'bundle_policy': bundle,
    if (rtcpMux is String && rtcpMux.isNotEmpty) 'rtcp_mux_policy': rtcpMux,
    if (poolSize is num) 'ice_candidate_pool_size': poolSize.toDouble(),
  };
  return out.isEmpty ? null : out;
}

/// The JS name for a peer state, null for values the contract does not model.
String? peerV2StateName<E extends Object>(Map<E, String> names, E state) =>
    names[state];

/// The audio-area facts gathered from the peer connection.
class _V2TransceiverFacts {
  _V2TransceiverFacts({
    this.direction,
    this.requestedDirection,
    this.mid,
    this.inputSettings,
    this.remoteTrack,
  });
  final String? direction;
  final String? requestedDirection;
  final String? mid;
  final Map<String, Object?>? inputSettings;
  final Map<String, Object?>? remoteTrack;
}

/// Builds the contract-shaped rtp parameters map for the codec group extra.
/// Only the members the platform really reported travel; null when unknown.
Map<String, Object?>? v2RtpParametersFor(RTCRtpParameters? parameters) {
  if (parameters == null) return null;
  final codecs = <Map<String, Object?>>[];
  for (final codec in parameters.codecs ?? const <RTCRTPCodec>[]) {
    final mime = codec.name;
    final clockRate = codec.clockRate;
    final payloadType = codec.payloadType;
    if (mime == null ||
        mime.isEmpty ||
        clockRate == null ||
        payloadType == null) {
      continue;
    }
    final fmtp = codec.parameters;
    codecs.add({
      'payload_type': payloadType.toDouble(),
      'mime_type': mime,
      'clock_rate': clockRate.toDouble(),
      if (codec.numChannels != null) 'channels': codec.numChannels!.toDouble(),
      if (fmtp != null && fmtp.isNotEmpty)
        'sdp_fmtp_line': fmtp.entries
            .where((entry) => entry.value != null && entry.value != '')
            .map((entry) => '${entry.key}=${entry.value}')
            .join(';'),
    });
  }
  final encodings = <Map<String, Object?>>[];
  for (final encoding in parameters.encodings ?? const <RTCRtpEncoding>[]) {
    encodings.add({
      'active': encoding.active,
      'priority': typeRTCPriorityTypeString[encoding.priority],
      if (encoding.networkPriority != null)
        'network_priority': typeRTCPriorityTypeString[encoding.networkPriority],
      if (encoding.rid != null && encoding.rid!.isNotEmpty) 'rid': encoding.rid,
      if (encoding.maxBitrate != null)
        'max_bitrate_bps': encoding.maxBitrate!.toDouble(),
      if (encoding.maxFramerate != null)
        'max_framerate': encoding.maxFramerate!.toDouble(),
      if (encoding.minBitrate != null)
        'min_bitrate_bps': encoding.minBitrate!.toDouble(),
      if (encoding.ssrc != null) 'ssrc': encoding.ssrc!.toDouble(),
    });
  }
  final extensions = <String>[];
  for (final extension in parameters.headerExtensions ?? const []) {
    final uri = extension.uri;
    if (uri != null && uri.isNotEmpty) extensions.add(uri);
  }
  final out = <String, Object?>{
    if (codecs.isNotEmpty) 'codecs': codecs,
    if (encodings.isNotEmpty) 'encodings': encodings,
    if (extensions.isNotEmpty) 'header_extensions': extensions,
    'rtcp_reduced_size': parameters.rtcp?.reducedSize ?? false,
  };
  return out.isEmpty ? null : out;
}

/// Represents a peer in the WebRTC communication.
class Peer {
  /// Optional override for `getUserMedia`, used to exercise the media-permission
  /// recovery flow (VSDK-417) deterministically in tests. When null the real
  /// `navigator.mediaDevices.getUserMedia` is used.
  @visibleForTesting
  GetUserMediaFn? getUserMediaOverride;

  /// The peer connection instance.
  RTCPeerConnection? peerConnection;

  /// The constructor for the Peer class.
  ///
  /// [_socket] The socket connection for signaling.
  /// [_debug] Whether debug mode is enabled.
  /// [_txClient] The TelnyxClient instance.
  /// [_forceRelayCandidate] Whether to force TURN relay candidates.
  /// [_useTrickleIce] Whether to use trickle ICE.
  /// [_audioConstraints] Optional audio constraints.
  /// [providedTurn] Optional custom TURN server URL. Defaults to production.
  /// [providedStun] Optional custom STUN server URL. Defaults to production.
  /// [initialMuteState] Whether to start the call muted.
  /// [iceServers] Optional custom ICE servers array. Takes precedence over providedTurn/providedStun.
  Peer(
    this._socket,
    this._debug,
    this._txClient,
    this._forceRelayCandidate,
    this._useTrickleIce, [
    this._audioConstraints,
    bool initialMuteState = false,
    List<TxIceServer> iceServers = const [],
  ])  : _initialMuteState = initialMuteState,
        _iceServerList = iceServers;

  final String _selfId = randomNumeric(6);

  final TxSocket _socket;
  final TelnyxClient _txClient;
  final bool _debug;
  final bool _forceRelayCandidate;
  final bool _useTrickleIce;
  final AudioConstraints? _audioConstraints;
  final bool _initialMuteState;
  final List<TxIceServer> _iceServerList;
  WebRTCStatsReporter? _statsManager;
  CallReportV2Call? _v2Binding;
  int _v2PeerEpoch = 0;
  Timer? _v2StatsTimer;
  Future<void>? _v2StatsInFlight;
  Future<void>? _v2FinalStats;
  final Stopwatch _v2SampleClock = Stopwatch();
  String? _v2IceGatheringStateName;
  DateTime? _v2IceGatheringStartedAt;
  String? _v2LastRemoteCandidateLine;
  String? _v2CallId;
  final CallReportV2MediaTracker _v2MediaTracker = CallReportV2MediaTracker();
  CallReportCollector? _callReportCollector;

  /// Whether the latest call diagnostics justify relay-only recovery.
  bool get shouldForceRelayForRecovery =>
      _callReportCollector?.shouldForceRelayCandidateForRecovery() ?? false;
  CallReportLogCollector? _callReportLogCollector;
  QualityWarningMonitor? _qualityWarningMonitor;

  /// Cached [ClientSummary] built at call start so [postCallReport] can
  /// include it in the final [CallSummary] without needing the original
  /// [Config] reference.
  ClientSummary? _clientSummary;
  String? _callReportTelnyxSessionId;
  String? _callReportTelnyxLegId;

  // Add negotiation timer fields
  Timer? _negotiationTimer;
  DateTime? _lastCandidateTime;
  static const int _negotiationTimeout = 300; // 300ms timeout for negotiation
  Function()? _onNegotiationComplete;

  // Add trickle ICE end-of-candidates timer fields.
  // This is a SAFETY-NET fallback timer only — the primary end-of-candidates
  // signal is `RTCIceGatheringStateComplete` (handled in `onIceGatheringState`).
  // We keep a bounded fallback because (a) some platforms never fire the
  // complete state under relay/srflx gather, and (b) on macOS in particular,
  // gathering a usable relay/srflx candidate can take noticeably longer than
  // the previous 500ms window, which used to prematurely end the candidate
  // stream and drop the late relay route — see VSUP-279 / GH #297.
  Timer? _trickleIceTimer;
  static const int _trickleIceFallbackTimeoutMs =
      5000; // 5s fallback after the last candidate
  String? _currentTrickleCallId;
  bool _endOfCandidatesSent = false;

  /// Test seam: exposes the trickle ICE fallback timeout so tests can guard
  /// against silent regressions of the macOS gather race fix (VSUP-279).
  /// Production callers should NOT depend on this value — the primary
  /// end-of-candidates signal is `RTCIceGatheringStateComplete`.
  @visibleForTesting
  static int get trickleIceFallbackTimeoutMs => _trickleIceFallbackTimeoutMs;

  final Map<String, Session> _sessions = {};

  /// Current active session
  Session? currentSession;
  MediaStream? _localStream;
  final List<MediaStream> _remoteStreams = <MediaStream>[];

  /// Track previous ICE connection state for renegotiation logic
  RTCIceConnectionState? _previousIceConnectionState;

  /// Callback for when the signaling state changes.
  Function(SignalingState state)? onSignalingStateChange;

  /// Callback for when the call state changes.
  Function(Session session, CallState state)? onCallStateChange;

  /// Callback for when the local media stream is available.
  Function(MediaStream stream)? onLocalStream;

  /// Callback for when a remote media stream is added.
  Function(Session session, MediaStream stream)? onAddRemoteStream;

  /// Callback for when a remote media stream is removed.
  Function(Session session, MediaStream stream)? onRemoveRemoteStream;

  /// Callback for when peer updates occur.
  Function(dynamic event)? onPeersUpdate;

  /// Callback for when a data channel message is received.
  Function(Session session, RTCDataChannel dc, RTCDataChannelMessage data)?
      onDataChannelMessage;

  /// Callback for when a data channel is available.
  Function(Session session, RTCDataChannel dc)? onDataChannel;

  /// Callback for call quality metrics updates.
  CallQualityCallback? onCallQualityChange;

  /// Gets the SDP semantics based on the platform.
  /// Returns 'plan-b' for Windows and 'unified-plan' for other platforms.
  String get sdpSemantics =>
      WebRTC.platformIsWindows ? 'plan-b' : 'unified-plan';

  /// Builds the WebRTC ICE servers map from the configured server list.
  ///
  /// Falls back to [DefaultConfig.defaultProdIceServers] if no servers were provided.
  Map<String, dynamic> get _iceServers {
    final servers = _iceServerList.isNotEmpty
        ? _iceServerList
        : DefaultConfig.defaultProdIceServers;
    GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
      'Peer :: Using ICE servers (${servers.length}): ${servers.map((s) => s.urls.first).join(', ')}',
    );
    return {
      'iceServers': servers.map((server) => server.toWebRTCMap()).toList(),
    };
  }

  /// Builds the ICE configuration based on the forceRelayCandidate setting.
  ///
  /// The peer-connection policies are always spelled out: the values match
  /// the libwebrtc defaults flutter_webrtc applies (balanced bundle,
  /// required RTCP mux, empty candidate pool, all transports), so the configuration the SDK
  /// reports is the configuration the PC really runs with.
  Map<String, dynamic> _buildIceConfiguration() {
    final config = Map<String, dynamic>.from(_iceServers)
      ..['bundlePolicy'] = 'balanced'
      ..['rtcpMuxPolicy'] = 'require'
      ..['iceCandidatePoolSize'] = 0
      ..['iceTransportPolicy'] = 'all';

    if (_forceRelayCandidate) {
      // When forceRelayCandidate is enabled, only use TURN relay candidates
      config['iceTransportPolicy'] = 'relay';
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
        'Peer :: Force relay candidate enabled - using TURN relay only',
      );
    }

    return config;
  }

  final Map<String, dynamic> _dcConstraints = {
    'mandatory': {'OfferToReceiveAudio': true, 'OfferToReceiveVideo': false},
    'optional': [
      {'DtlsSrtpKeyAgreement': true},
    ],
  };

  /// Closes the peer connection and cleans up sessions.
  void close() async {
    await _cleanSessions();
  }

  /// Mutes or unmutes the microphone.
  void muteUnmuteMic() {
    if (_localStream != null) {
      final audioTracks = _localStream!.getAudioTracks();
      if (audioTracks.isNotEmpty) {
        final bool enabled = audioTracks[0].enabled;
        audioTracks[0].enabled = !enabled;
      } else {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
            .w('Peer :: No audio tracks available :: Unable to Mute / Unmute');
      }
    } else {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .d('Peer :: No local stream :: Unable to Mute / Unmute');
    }
  }

  /// Sets the microphone mute state to a specific value.
  ///
  /// [muted] True to mute the microphone, false to unmute.
  void setMuteState(bool muted) {
    if (_localStream != null) {
      final audioTracks = _localStream!.getAudioTracks();
      if (audioTracks.isNotEmpty) {
        audioTracks[0].enabled = !muted;
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
            .d('Peer :: Microphone mute state set to: $muted');
      } else {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
            .w('Peer :: No audio tracks available :: Unable to set mute state');
      }
    } else {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .d('Peer :: No local stream :: Unable to set mute state');
    }
  }

  /// True when the local audio track exists and is currently enabled
  /// (not muted). Used by the no-RTP bridge to decide whether
  /// LOW_BYTES_SENT should be escalated as outbound-RTP evidence — a muted
  /// mic legitimately sends no bytes and must not trigger recovery.
  bool _hasActiveUnmutedLocalAudioTrack() {
    final stream = _localStream;
    if (stream == null) return false;
    final audioTracks = stream.getAudioTracks();
    if (audioTracks.isEmpty) return false;
    return audioTracks.first.enabled;
  }

  /// Enables or disables the speakerphone.
  ///
  /// [enable] True to enable speakerphone, false to disable.
  void enableSpeakerPhone(bool enable) {
    if (_localStream != null) {
      final audioTracks = _localStream!.getAudioTracks();
      if (audioTracks.isNotEmpty) {
        audioTracks[0].enableSpeakerphone(enable);
      } else {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).w(
          'Peer :: No audio tracks available :: Unable to toggle speaker mode',
        );
      }
    } else {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).d(
        'Peer :: No local stream :: Unable to toggle speaker mode',
      );
    }
  }

  /// Initiates a call.
  ///
  /// [callerName] The name of the caller.
  /// [callerNumber] The number of the caller.
  /// [destinationNumber] The number to call.
  /// [clientState] The client state.
  /// [callId] The unique ID of the call.
  /// [telnyxSessionId] The Telnyx session ID.
  /// [customHeaders] Custom headers to include in the invite.
  /// [preferredCodecs] Optional list of preferred audio codecs.
  void invite(
    String callerName,
    String callerNumber,
    String destinationNumber,
    String clientState,
    String callId,
    String telnyxSessionId,
    Map<String, String> customHeaders, {
    List<Map<String, dynamic>>? preferredCodecs,
  }) async {
    try {
      final sessionId = _selfId;

      final Session session = await _createSession(
        null,
        peerId: Uuid().v4(),
        sessionId: sessionId,
        callId: callId,
        media: 'audio',
        direction: 'outbound',
        destinationNumber: destinationNumber,
        callerNumber: callerNumber,
      );

      _sessions[sessionId] = session;

      await _createOffer(
        session,
        'audio',
        callerName,
        callerNumber,
        destinationNumber,
        clientState,
        callId,
        telnyxSessionId,
        customHeaders,
        preferredCodecs,
      );
      onCallStateChange?.call(session, CallState.newCall);
    } catch (error) {
      // The invite is fire-and-forget (void); without this catch a failed
      // `getUserMedia` used to silently dangle the call in the `new` state
      // with no V2 error and no invite sent (E5).
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .e('Peer :: invite failed: $error');
      _txClient.endCallForMediaSetupError(callId);
    }
  }

  Future<void> _createOffer(
    Session session,
    String media,
    String callerName,
    String callerNumber,
    String destinationNumber,
    String clientState,
    String callId,
    String sessionId,
    Map<String, String> customHeaders,
    List<Map<String, dynamic>>? preferredCodecs,
  ) async {
    try {
      // For iOS/Web: Apply codec preferences before creating offer
      // For Android: We'll modify SDP after creation (setCodecPreferences doesn't work)
      if (preferredCodecs != null &&
          preferredCodecs.isNotEmpty &&
          !Platform.isAndroid) {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).d(
          'Peer :: Applying codec preferences via setCodecPreferences (iOS/Web)',
        );
        await applyAudioCodecPreferences(
          session.peerConnection!,
          preferredCodecs,
        );
      }

      // With trickle ICE, create offer without waiting for ICE gathering
      if (_useTrickleIce) {
        // Create offer with proper constraints but don't wait for ICE candidate gathering
        final RTCSessionDescription s =
            await session.peerConnection!.createOffer(
          _dcConstraints,
        );
        CallTimingBenchmark.mark('offer_created');

        // Latency milestones
        _txClient.latencyTracker.markCallMilestone(
          callId,
          LatencyTracker.milestoneSdpNegotiationStarted,
        );
        _txClient.latencyTracker
            .markCallMilestone(callId, LatencyTracker.milestoneLocalSdpCreated);

        // For Android: Modify SDP to filter codecs
        String? sdpToUse = s.sdp;
        if (preferredCodecs != null &&
            preferredCodecs.isNotEmpty &&
            Platform.isAndroid) {
          GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).d(
            'Peer :: Filtering SDP codecs for Android (setCodecPreferences not supported)',
          );
          final audioCodecs =
              preferredCodecs.map((m) => AudioCodec.fromJson(m)).toList();
          sdpToUse = CodecUtils.filterSdpCodecs(s.sdp!, audioCodecs);
        }

        // For trickle ICE, we set the local description but don't wait for candidates
        await session.peerConnection!.setLocalDescription(
          RTCSessionDescription(sdpToUse, s.type),
        );
        CallTimingBenchmark.mark('local_offer_sdp_set');

        // Latency milestone
        _txClient.latencyTracker
            .markCallMilestone(callId, LatencyTracker.milestoneLocalSdpSet);

        // Get the SDP immediately - it should not contain candidates yet
        String? sdpUsed = s.sdp;

        // Add trickle ICE capability to SDP
        sdpUsed =
            SdpUtils.addTrickleIceCapability(sdpUsed ?? '', _useTrickleIce);

        final userAgent = VersionUtils.getUserAgent();
        final dialogParams = DialogParams(
          attach: false,
          audio: true,
          callID: callId,
          callerIdName: callerName,
          callerIdNumber: callerNumber,
          clientState: clientState,
          destinationNumber: destinationNumber,
          remoteCallerIdName: '',
          screenShare: false,
          useStereo: false,
          userVariables: [],
          video: false,
          customHeaders: customHeaders,
          preferredCodecs: preferredCodecs,
        );
        final inviteParams = InviteParams(
          dialogParams: dialogParams,
          sdp: sdpUsed,
          sessid: sessionId,
          userAgent: userAgent,
          trickle: _useTrickleIce,
          mobileSdkName:
              _txClient.activeConfig?.effectiveSdkName ?? 'webrtc-flutter',
          mobileSdkVersion: _txClient.activeConfig?.effectiveSdkVersion ??
              VersionUtils.getSDKVersion(),
        );
        final inviteMessage = InviteAnswerMessage(
          id: const Uuid().v4(),
          jsonrpc: JsonRPCConstant.jsonrpc,
          method: SocketMethod.invite,
          params: inviteParams,
        );

        final String jsonInviteMessage = jsonEncode(inviteMessage);
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
          'Peer :: Sending INVITE with trickle ICE enabled (no candidate gathering)',
        );
        _send(jsonInviteMessage);
        CallTimingBenchmark.mark('invite_sent');

        // Latency milestone
        _txClient.latencyTracker
            .markCallMilestone(callId, LatencyTracker.milestoneInviteSent);
      } else {
        // Traditional ICE gathering - use negotiation timer
        final RTCSessionDescription s =
            await session.peerConnection!.createOffer(
          _dcConstraints,
        );
        CallTimingBenchmark.mark('offer_created');

        // Latency milestones
        _txClient.latencyTracker.markCallMilestone(
          callId,
          LatencyTracker.milestoneSdpNegotiationStarted,
        );
        _txClient.latencyTracker
            .markCallMilestone(callId, LatencyTracker.milestoneLocalSdpCreated);

        await session.peerConnection!.setLocalDescription(s);
        CallTimingBenchmark.mark('local_offer_sdp_set');

        // Latency milestone
        _txClient.latencyTracker
            .markCallMilestone(callId, LatencyTracker.milestoneLocalSdpSet);

        if (session.remoteCandidates.isNotEmpty) {
          for (var candidate in session.remoteCandidates) {
            if (candidate.candidate != null) {
              GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
                  .i('adding $candidate');
              await session.peerConnection?.addCandidate(candidate);
            }
          }
          session.remoteCandidates.clear();
        }

        _lastCandidateTime = DateTime.now();
        _setOnNegotiationComplete(() async {
          String? sdpUsed = '';
          await session.peerConnection?.getLocalDescription().then(
                (value) => sdpUsed = value?.sdp.toString(),
              );

          final userAgent = VersionUtils.getUserAgent();
          final dialogParams = DialogParams(
            attach: false,
            audio: true,
            callID: callId,
            callerIdName: callerName,
            callerIdNumber: callerNumber,
            clientState: clientState,
            destinationNumber: destinationNumber,
            remoteCallerIdName: '',
            screenShare: false,
            useStereo: false,
            userVariables: [],
            video: false,
            customHeaders: customHeaders,
            preferredCodecs: preferredCodecs,
          );
          final inviteParams = InviteParams(
            dialogParams: dialogParams,
            sdp: sdpUsed,
            sessid: sessionId,
            userAgent: userAgent,
            trickle: _useTrickleIce,
            mobileSdkName:
                _txClient.activeConfig?.effectiveSdkName ?? 'webrtc-flutter',
            mobileSdkVersion: _txClient.activeConfig?.effectiveSdkVersion ??
                VersionUtils.getSDKVersion(),
          );
          final inviteMessage = InviteAnswerMessage(
            id: const Uuid().v4(),
            jsonrpc: JsonRPCConstant.jsonrpc,
            method: SocketMethod.invite,
            params: inviteParams,
          );

          final String jsonInviteMessage = jsonEncode(inviteMessage);
          CallTimingBenchmark.mark('ice_gathering_complete');
          _send(jsonInviteMessage);
          CallTimingBenchmark.mark('invite_sent');

          // Latency milestones
          _txClient.latencyTracker.markCallMilestone(
            callId,
            LatencyTracker.milestoneIceGatheringComplete,
          );
          _txClient.latencyTracker
              .markCallMilestone(callId, LatencyTracker.milestoneInviteSent);
        });
      }
    } catch (e) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .e('Peer :: $e');
      // Structured SDP offer/local-description failure (VSDK-415).
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpCreateOfferFailed,
        originalError: e,
        callId: callId,
      );
    }
  }

  /// Sets the remote session description when an answer is received.
  ///
  /// [sdp] The SDP string of the remote description.
  void remoteSessionReceived(String sdp) async {
    CallTimingBenchmark.start(isOutbound: true);

    // Extract and cache remote ICE candidates from the SDP
    _callReportCollector?.cacheIceCandidatesFromSdp(sdp, isLocal: false);

    try {
      await _sessions[_selfId]?.peerConnection?.setRemoteDescription(
            RTCSessionDescription(sdp, 'answer'),
          );
    } catch (e) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .e('Peer :: setRemoteDescription failed: $e');
      // Structured SDP remote-description failure (VSDK-415).
      String? failedCallId;
      for (final call in _txClient.calls.values) {
        if (call.peerConnection == this) {
          failedCallId = call.callId;
          break;
        }
      }
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpSetRemoteDescriptionFailed,
        originalError: e,
        callId: failedCallId,
      );
      rethrow;
    }
    CallTimingBenchmark.mark('remote_answer_sdp_set');

    // Latency milestones for outbound call remote SDP
    // Find the call ID for the current session
    String? remoteSdpCallId;
    for (final call in _txClient.calls.values) {
      if (call.peerConnection == this) {
        remoteSdpCallId = call.callId;
        break;
      }
    }
    if (remoteSdpCallId != null) {
      _txClient.latencyTracker.markCallMilestone(
        remoteSdpCallId,
        LatencyTracker.milestoneRemoteSdpReceived,
      );
      _txClient.latencyTracker.markCallMilestone(
        remoteSdpCallId,
        LatencyTracker.milestoneRemoteSdpSet,
      );
    }

    // Process any queued candidates after setting remote SDP
    final session = _sessions[_selfId];
    if (session != null && session.remoteCandidates.isNotEmpty) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .i('Peer :: Processing queued remote candidates after remote SDP');
      for (var candidate in session.remoteCandidates) {
        if (candidate.candidate != null) {
          GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
              .i('Peer :: Adding queued candidate: ${candidate.candidate}');
          await session.peerConnection?.addCandidate(candidate);
        }
      }
      session.remoteCandidates.clear();
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .i('Peer :: Cleared queued candidates after processing');
    }
  }

  /// Accepts an incoming call.
  ///
  /// [callerName] The name of the caller.
  /// [callerNumber] The number of the caller.
  /// [destinationNumber] The destination number (usually the current user's number).
  /// [clientState] The client state.
  /// [callId] The unique ID of the call.
  /// [invite] The incoming invite parameters.
  /// [customHeaders] Custom headers to include in the answer.
  /// [isAttach] Whether this is an attach call.
  void accept(
    String callerName,
    String callerNumber,
    String destinationNumber,
    String clientState,
    String callId,
    IncomingInviteParams invite,
    Map<String, String> customHeaders,
    bool isAttach, {
    String? answeredDeviceToken,
  }) async {
    CallTimingBenchmark.start();
    try {
      final sessionId = _selfId;
      final Session session = await _createSession(
        null,
        peerId: Uuid().v4(),
        sessionId: sessionId,
        callId: callId,
        media: 'audio',
        direction: 'inbound',
        destinationNumber: destinationNumber,
        callerNumber: callerNumber,
      );
      _sessions[sessionId] = session;

      // Extract and cache remote ICE candidates from the SDP
      if (invite.sdp != null) {
        _callReportCollector?.cacheIceCandidatesFromSdp(
          invite.sdp!,
          isLocal: false,
        );
      }

      try {
        await session.peerConnection?.setRemoteDescription(
          RTCSessionDescription(invite.sdp, 'offer'),
        );
      } catch (e) {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).e(
          'Peer :: setRemoteDescription failed in accept(): $e',
        );
        _txClient.emitStructuredErrorCode(
          TelnyxErrorCodes.sdpSetRemoteDescriptionFailed,
          originalError: e,
          callId: callId,
        );
        rethrow;
      }
      CallTimingBenchmark.mark('remote_sdp_set');

      // Latency milestones for inbound call remote SDP
      _txClient.latencyTracker
          .markCallMilestone(callId, LatencyTracker.milestoneRemoteSdpReceived);
      _txClient.latencyTracker
          .markCallMilestone(callId, LatencyTracker.milestoneRemoteSdpSet);

      // Process any queued candidates after setting remote SDP
      if (session.remoteCandidates.isNotEmpty) {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
          'Peer :: Processing queued remote candidates after setting remote SDP in accept',
        );
        for (var candidate in session.remoteCandidates) {
          if (candidate.candidate != null) {
            GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
                .i('Peer :: Adding queued candidate: ${candidate.candidate}');
            await session.peerConnection?.addCandidate(candidate);
          }
        }
        session.remoteCandidates.clear();
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
            .i('Peer :: Cleared queued candidates after processing in accept');
      }

      await _createAnswer(
        session,
        'audio',
        callerName,
        callerNumber,
        destinationNumber,
        clientState,
        callId,
        customHeaders,
        isAttach,
        answeredDeviceToken: answeredDeviceToken,
      );

      onCallStateChange?.call(session, CallState.active);
    } catch (error) {
      // The accept path is fire-and-forget (void); without this catch a failed
      // `getUserMedia` used to silently dangle the call in the connecting
      // state with no V2 error and no answer sent (E5).
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .e('Peer :: accept failed: $error');
      _txClient.endCallForMediaSetupError(callId);
    }
  }

  Future<void> _createAnswer(
    Session session,
    String media,
    String callerName,
    String callerNumber,
    String destinationNumber,
    String clientState,
    String callId,
    Map<String, String> customHeaders,
    bool isAttach, {
    String? answeredDeviceToken,
  }) async {
    try {
      session.peerConnection?.onIceCandidate = (candidate) async {
        if (session.peerConnection != null) {
          GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
            'Peer :: onIceCandidate in _createAnswer received: ${candidate.candidate}',
          );
          if (candidate.candidate != null) {
            // Cache the candidate for call report ICE stats
            _callReportCollector?.cacheIceCandidate(
              candidate: candidate.candidate!,
              sdpMid: candidate.sdpMid,
              sdpMLineIndex: candidate.sdpMLineIndex,
              isLocal: true,
            );

            // Latency milestones for ICE candidates in answer path, on every
            // gathered local candidate regardless of trickle mode.
            final currentMetrics =
                _txClient.latencyTracker.getCurrentCallMetrics(callId);
            if (currentMetrics == null ||
                !currentMetrics.milestones
                    .containsKey(LatencyTracker.milestoneFirstIceCandidate)) {
              _txClient.latencyTracker.markCallMilestone(
                callId,
                LatencyTracker.milestoneFirstIceCandidate,
              );
            }
            // Detect first srflx/relay candidate
            final candidateStr = candidate.candidate.toString().toLowerCase();
            if (candidateStr.contains('srflx')) {
              _txClient.latencyTracker
                  .markFirstSrflxRelayCandidate(callId, 'srflx');
            } else if (candidateStr.contains('relay')) {
              _txClient.latencyTracker
                  .markFirstSrflxRelayCandidate(callId, 'relay');
            }

            if (_useTrickleIce) {
              // With trickle ICE, send all candidates immediately
              _sendTrickleCandidate(candidate, callId);
            } else {
              // Traditional ICE: filter and collect candidates
              final candidateString = candidate.candidate.toString();
              final isValidCandidate =
                  candidateString.contains('stun.telnyx.com') ||
                      candidateString.contains('turn.telnyx.com');

              if (isValidCandidate) {
                GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
                    .i('Peer :: Valid ICE candidate: $candidateString');
                // Only add valid candidates and reset timer
                await session.peerConnection?.addCandidate(candidate);
                _lastCandidateTime = DateTime.now();
              } else {
                GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
                    .i(
                  'Peer :: Ignoring non-STUN/TURN candidate: $candidateString',
                );
              }
            }
          } else if (_useTrickleIce) {
            // End of candidates signal for trickle ICE
            _sendEndOfCandidates(callId);
          }
        } else {
          // Still collect candidates if peerConnection is not ready yet
          session.remoteCandidates.add(candidate);
        }
      };

      if (_useTrickleIce) {
        // With trickle ICE, create answer without waiting for ICE gathering
        final RTCSessionDescription s =
            await session.peerConnection!.createAnswer(_dcConstraints);
        CallTimingBenchmark.mark('local_answer_created');

        // Latency milestones
        _txClient.latencyTracker.markCallMilestone(
          callId,
          LatencyTracker.milestoneSdpNegotiationStarted,
        );
        _txClient.latencyTracker
            .markCallMilestone(callId, LatencyTracker.milestoneLocalSdpCreated);

        // For trickle ICE, we set the local description but don't wait for candidates
        await session.peerConnection!.setLocalDescription(s);
        CallTimingBenchmark.mark('local_sdp_set');

        // Latency milestone
        _txClient.latencyTracker
            .markCallMilestone(callId, LatencyTracker.milestoneLocalSdpSet);

        // Get the SDP immediately - it should not contain candidates yet
        String? sdpUsed = s.sdp;

        // Add trickle ICE capability to SDP
        sdpUsed =
            SdpUtils.addTrickleIceCapability(sdpUsed ?? '', _useTrickleIce);

        final userAgent = VersionUtils.getUserAgent();
        final dialogParams = DialogParams(
          attach: false,
          audio: true,
          callID: callId,
          callerIdName: callerNumber,
          callerIdNumber: callerNumber,
          clientState: clientState,
          destinationNumber: destinationNumber,
          remoteCallerIdName: '',
          screenShare: false,
          useStereo: false,
          userVariables: [],
          video: false,
          customHeaders: customHeaders,
        );
        final inviteParams = InviteParams(
          dialogParams: dialogParams,
          sdp: sdpUsed,
          sessid: session.sid,
          userAgent: userAgent,
          trickle: _useTrickleIce,
          answeredDeviceToken: answeredDeviceToken,
          mobileSdkName:
              _txClient.activeConfig?.effectiveSdkName ?? 'webrtc-flutter',
          mobileSdkVersion: _txClient.activeConfig?.effectiveSdkVersion ??
              VersionUtils.getSDKVersion(),
        );
        final answerMessage = InviteAnswerMessage(
          id: const Uuid().v4(),
          jsonrpc: JsonRPCConstant.jsonrpc,
          method: isAttach ? SocketMethod.attach : SocketMethod.answer,
          params: inviteParams,
        );

        final String jsonAnswerMessage = jsonEncode(answerMessage);
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
            .i('Peer :: Sending ANSWER with trickle ICE enabled (immediate)');
        _send(jsonAnswerMessage);
        CallTimingBenchmark.mark('answer_sent');

        // Latency milestone
        _txClient.latencyTracker
            .markCallMilestone(callId, LatencyTracker.milestoneAnswerSent);
      } else {
        // Traditional ICE gathering - wait for candidates
        final RTCSessionDescription s =
            await session.peerConnection!.createAnswer(_dcConstraints);

        // Latency milestones
        _txClient.latencyTracker.markCallMilestone(
          callId,
          LatencyTracker.milestoneSdpNegotiationStarted,
        );
        _txClient.latencyTracker
            .markCallMilestone(callId, LatencyTracker.milestoneLocalSdpCreated);

        await session.peerConnection!.setLocalDescription(s);

        // Latency milestone
        _txClient.latencyTracker
            .markCallMilestone(callId, LatencyTracker.milestoneLocalSdpSet);

        _lastCandidateTime = DateTime.now();
        _setOnNegotiationComplete(() async {
          String? sdpUsed = '';
          await session.peerConnection?.getLocalDescription().then(
                (value) => sdpUsed = value?.sdp.toString(),
              );

          final userAgent = VersionUtils.getUserAgent();
          final dialogParams = DialogParams(
            attach: false,
            audio: true,
            callID: callId,
            callerIdName: callerNumber,
            callerIdNumber: callerNumber,
            clientState: clientState,
            destinationNumber: destinationNumber,
            remoteCallerIdName: '',
            screenShare: false,
            useStereo: false,
            userVariables: [],
            video: false,
            customHeaders: customHeaders,
          );
          final inviteParams = InviteParams(
            dialogParams: dialogParams,
            sdp: sdpUsed,
            sessid: session.sid,
            userAgent: userAgent,
            trickle: _useTrickleIce,
            answeredDeviceToken: answeredDeviceToken,
            mobileSdkName:
                _txClient.activeConfig?.effectiveSdkName ?? 'webrtc-flutter',
            mobileSdkVersion: _txClient.activeConfig?.effectiveSdkVersion ??
                VersionUtils.getSDKVersion(),
          );
          final answerMessage = InviteAnswerMessage(
            id: const Uuid().v4(),
            jsonrpc: JsonRPCConstant.jsonrpc,
            method: isAttach ? SocketMethod.attach : SocketMethod.answer,
            params: inviteParams,
          );

          final String jsonAnswerMessage = jsonEncode(answerMessage);
          _send(jsonAnswerMessage);

          // Latency milestones
          _txClient.latencyTracker.markCallMilestone(
            callId,
            LatencyTracker.milestoneIceGatheringComplete,
          );
          _txClient.latencyTracker
              .markCallMilestone(callId, LatencyTracker.milestoneAnswerSent);
        });
      }
    } catch (e) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .e('Peer :: $e');
      // Structured SDP answer/local-description failure (VSDK-415).
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpCreateAnswerFailed,
        originalError: e,
        callId: callId,
      );
    }
  }

  /// Closes the current session.
  void closeSession() {
    final sess = _sessions[_selfId];
    if (sess != null) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .i('Session end success');
      unawaited(_closeSession(sess));
    } else {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .d('Session end failed');
    }
  }

  /// Creates a local media stream.
  ///
  /// [media] The type of media to create (e.g., 'audio').
  /// [isAnswer] whether this acquisition is for answering an inbound call —
  /// only then does the inbound media-permission recovery flow apply (VSDK-417).
  /// [callId] the call this stream belongs to, used for structured events.
  /// Returns a [Future] that completes with the [MediaStream].
  Future<MediaStream> createStream(
    String media, {
    bool isAnswer = false,
    String? callId,
  }) async {
    final Map<String, dynamic> mediaConstraints = {
      'audio': (_audioConstraints ?? AudioConstraints.enabled())
          .toMap(isAndroid: Platform.isAndroid),
      'video': false,
    };

    final getUserMedia =
        getUserMediaOverride ?? navigator.mediaDevices.getUserMedia;
    try {
      final MediaStream stream = await getUserMedia(mediaConstraints);
      _observeV2LocalStream(stream);
      _reportMediaPermission(
        callId ?? currentSession?.sid,
        mediaConstraints,
        granted: true,
      );
      onLocalStream?.call(stream);
      return stream;
    } catch (error) {
      return _handleGetUserMediaFailure(
        error: error,
        getUserMedia: getUserMedia,
        mediaConstraints: mediaConstraints,
        isAnswer: isAnswer,
        callId: callId ?? currentSession?.sid ?? '',
      );
    }
  }

  /// Call Report V2 `media_permission` for one getUserMedia answer (B3), like
  /// JS `Peer._retrieveLocalStream` -> `onMediaAccess`: every answer is
  /// reported for the call it was asked for, granted or not.
  void _reportMediaPermission(
    String? callId,
    Map<String, dynamic> mediaConstraints, {
    required bool granted,
    bool afterRecovery = false,
    Object? error,
    int? errorCode,
  }) {
    final audio = mediaConstraints['audio'];
    _txClient.callReportV2Owner.mediaPermission(
      callId: callId,
      granted: granted,
      afterRecovery: afterRecovery,
      error: error,
      errorCode: errorCode,
      constraints: audio is Map ? Map<String, Object?>.from(audio) : null,
    );
  }

  /// Handles a `getUserMedia` failure with structured error classification and,
  /// for enabled inbound-answer paths, the media-permission recovery flow
  /// (VSDK-417). Outbound/origination and disabled paths always emit a
  /// structured error and rethrow (preserving normal failure behavior).
  Future<MediaStream> _handleGetUserMediaFailure({
    required Object error,
    required GetUserMediaFn getUserMedia,
    required Map<String, dynamic> mediaConstraints,
    required bool isAnswer,
    required String callId,
  }) async {
    final int errorCode = classifyMediaErrorCode(error);
    final recovery = _txClient.mediaPermissionsRecovery;
    _reportMediaPermission(
      callId,
      mediaConstraints,
      granted: false,
      error: error,
      errorCode: errorCode,
    );

    if (recovery != null && recovery.enabled && isAnswer) {
      // Recoverable flow — the error is non-fatal while recovery is active.
      final telnyxError = createTelnyxError(
        errorCode,
        originalError: error,
        fatal: false,
      );
      final flow = MediaPermissionRecovery.start(
        config: recovery,
        error: telnyxError,
        sessionId: _txClient.sessid,
        callId: callId,
      );
      // Emit the recoverable event so the app can prompt + resume/reject.
      _txClient.emitTelnyxMediaRecoveryError(flow.toEvent());

      final result = await flow.result;
      flow.dispose();

      switch (result) {
        case MediaRecoveryResult.resumed:
          try {
            final MediaStream stream = await getUserMedia(mediaConstraints);
            _observeV2LocalStream(stream);
            _reportMediaPermission(
              callId,
              mediaConstraints,
              granted: true,
              afterRecovery: true,
            );
            onLocalStream?.call(stream);
            recovery.onSuccess?.call();
            return stream;
          } catch (retryError) {
            _reportMediaPermission(
              callId,
              mediaConstraints,
              granted: false,
              afterRecovery: true,
              error: retryError,
              errorCode: classifyMediaErrorCode(retryError),
            );
            // Retry failed — onError exactly once + structured error.
            recovery.onError?.call(retryError);
            _txClient.emitStructuredErrorCode(
              classifyMediaErrorCode(retryError),
              originalError: retryError,
              callId: callId,
            );
            rethrow;
          }
        case MediaRecoveryResult.rejected:
          final rejectedError = Exception(
            'Call was rejected during media recovery flow',
          );
          recovery.onError?.call(rejectedError);
          throw rejectedError;
        case MediaRecoveryResult.timedOut:
          final timeoutError = Exception('Media recovery flow timed out');
          recovery.onError?.call(timeoutError);
          throw timeoutError;
        case MediaRecoveryResult.retryFailed:
          final retryFailedError = Exception('Media recovery retry failed');
          recovery.onError?.call(retryFailedError);
          throw retryFailedError;
      }
    }

    // Non-recovery path: report the classified media error (42001 permission
    // denied, else 42003 MEDIA_GET_USER_MEDIA_FAILED) and fail the call locally
    // (E5) instead of leaving it dangling in the new/connecting state.
    _txClient.failCallForMediaSetupError(callId, error, errorCode: errorCode);
    throw error;
  }

  Future<Session> _createSession(
    Session? session, {
    required String peerId,
    required String sessionId,
    required String callId,
    required String media,
    String? direction,
    String? destinationNumber,
    String? callerNumber,
  }) async {
    _v2Binding ??= _txClient.calls[callId]?.callReportV2Binding;
    _v2PeerEpoch = _v2Binding?.peerCreated() ?? 0;
    final newSession = session ?? Session(sid: sessionId, pid: peerId);
    currentSession = newSession;

    // Parallelize media stream and peer connection creation for faster setup
    // The RTC configuration the SDK built is snapshotted once (names only:
    // server URLs and whether a credential exists, never the credential).
    final rtcConfiguration = {
      ..._buildIceConfiguration(),
      ...{'sdpSemantics': sdpSemantics},
    };
    _v2PeerConfiguration = v2PeerConfigurationFor(rtcConfiguration);
    _v2RemoteAudioTrack = null;
    _v2RemoteAudioReadyState = null;
    _v2Transceivers = null;
    if (media != 'data') {
      // Run both operations in parallel since they are independent
      final results = await Future.wait([
        createStream(
          media,
          isAnswer: direction == 'inbound',
          callId: callId,
        ),
        createPeerConnection(
          rtcConfiguration,
          _dcConstraints,
        ),
      ]);

      _localStream = results[0] as MediaStream;
      CallTimingBenchmark.mark('media_stream_acquired');

      peerConnection = results[1] as RTCPeerConnection;
      CallTimingBenchmark.mark('peer_connection_created');

      // Latency milestones
      _txClient.latencyTracker.markCallMilestone(
        callId,
        LatencyTracker.milestoneMediaDevicesAcquired,
      );
      _txClient.latencyTracker
          .markCallMilestone(callId, LatencyTracker.milestonePeerCreated);

      // Apply initial mute state if requested
      if (_initialMuteState && _localStream != null) {
        final audioTracks = _localStream!.getAudioTracks();
        if (audioTracks.isNotEmpty) {
          audioTracks[0].enabled = false;
          GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
              .d('Peer :: Applied initial mute state on stream creation');
        }
      }
    } else {
      // Data-only mode: just create peer connection
      peerConnection = await createPeerConnection(
        rtcConfiguration,
        _dcConstraints,
      );
      CallTimingBenchmark.mark('peer_connection_created');
    }

    // Latency milestone for data-only mode
    _txClient.latencyTracker
        .markCallMilestone(callId, LatencyTracker.milestonePeerCreated);

    // Start stats asynchronously (non-blocking) to avoid delaying call setup
    unawaited(
      startStats(
        callId,
        peerId,
        onCallQualityChange: onCallQualityChange,
        direction: direction,
        destinationNumber: destinationNumber,
        callerNumber: callerNumber,
      ),
    );

    if (media != 'data') {
      switch (sdpSemantics) {
        case 'plan-b':
          peerConnection?.onAddStream = (MediaStream stream) {
            _markV2Timing(callId, 'first_remote_track_ms');
            final remoteTracks = stream.getAudioTracks();
            if (remoteTracks.isNotEmpty) {
              _trackV2RemoteAudioTrack(remoteTracks.first);
            }
            onAddRemoteStream?.call(newSession, stream);
            _remoteStreams.add(stream);
          };
          await peerConnection?.addStream(_localStream!);
          break;
        case 'unified-plan':
          // Unified-Plan
          peerConnection?.onTrack = (event) {
            if (event.track.kind == 'video') {
              onAddRemoteStream?.call(newSession, event.streams[0]);
            } else if (event.track.kind == 'audio') {
              _markV2Timing(callId, 'first_remote_track_ms');
              _trackV2RemoteAudioTrack(event.track);
              onAddRemoteStream?.call(newSession, event.streams[0]);
            }
          };
          _localStream!.getTracks().forEach((track) {
            peerConnection?.addTrack(track, _localStream!);
          });
          break;
      }
    }

    peerConnection?.onIceCandidate = (candidate) async {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
        'Peer :: onIceCandidate in _createSession received: ${candidate.candidate}',
      );
      if (candidate.candidate != null) {
        // Cache the candidate for call report ICE stats
        _callReportCollector?.cacheIceCandidate(
          candidate: candidate.candidate!,
          sdpMid: candidate.sdpMid,
          sdpMLineIndex: candidate.sdpMLineIndex,
          isLocal: true,
        );
        _reportV2LocalCandidate(candidate);

        // Latency milestones for ICE candidates, on every gathered local
        // candidate regardless of trickle mode.
        final currentMetrics =
            _txClient.latencyTracker.getCurrentCallMetrics(callId);
        if (currentMetrics == null ||
            !currentMetrics.milestones
                .containsKey(LatencyTracker.milestoneFirstIceCandidate)) {
          _txClient.latencyTracker.markCallMilestone(
            callId,
            LatencyTracker.milestoneFirstIceCandidate,
          );
        }
        // Detect first srflx/relay candidate
        final candidateStr = candidate.candidate.toString().toLowerCase();
        if (candidateStr.contains('srflx')) {
          _txClient.latencyTracker
              .markFirstSrflxRelayCandidate(callId, 'srflx');
        } else if (candidateStr.contains('relay')) {
          _txClient.latencyTracker
              .markFirstSrflxRelayCandidate(callId, 'relay');
        }

        if (_useTrickleIce) {
          // With trickle ICE, send ALL candidates immediately (host, srflx, relay)
          GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
            'Peer :: Sending trickle ICE candidate: ${candidate.candidate}',
          );
          CallTimingBenchmark.markFirstCandidate();
          _sendTrickleCandidate(candidate, callId);

          // (Re)arm the trickle ICE FALLBACK timer. The primary signal is
          // `RTCIceGatheringStateComplete`; this is only a safety net for
          // platforms/networks where that callback never fires (VSUP-279).
          _startTrickleIceTimer(callId);
        } else {
          // Traditional ICE: filter and collect candidates
          final candidateString = candidate.candidate.toString();
          final isValidCandidate =
              candidateString.contains('stun.telnyx.com') ||
                  candidateString.contains('turn.telnyx.com');

          if (isValidCandidate) {
            GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
                .i('Peer :: Valid ICE candidate: $candidateString');
            // Add valid candidates for traditional ICE gathering
            await peerConnection?.addCandidate(candidate);
          } else {
            GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
              'Peer :: Ignoring non-STUN/TURN candidate: $candidateString',
            );
          }
        }
      } else {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
            .i('Peer :: onIceCandidate: complete!');
        if (_useTrickleIce) {
          // Send end of candidates signal when gathering completes naturally
          _sendEndOfCandidatesAndCleanup(callId);
        }
      }
    };

    final reportingEpoch = _v2PeerEpoch;
    final reportingBinding = _v2Binding;
    peerConnection?.onIceConnectionState = (state) {
      reportingBinding?.peerStates(
        reportingEpoch,
        iceConnectionState: peerV2StateName(iceConnectionStates, state),
      );
      _v2IceConnectionStateName = peerV2StateName(iceConnectionStates, state);
      reportingBinding?.iceConnectionState(reportingEpoch,
          state.name.replaceFirst("RTCIceConnectionState", "").toLowerCase());
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .i('Peer :: ICE Connection State change :: $state');
      final iceWarning = peerIceWarning(state);
      if (iceWarning != null) {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
            .w(iceWarning);
      }
      // Benchmark all ICE connection state transitions
      CallTimingBenchmark.mark('ice_state_${state.name}');

      // Latency milestones for ICE connection states
      switch (state) {
        case RTCIceConnectionState.RTCIceConnectionStateChecking:
          _txClient.latencyTracker
              .markCallMilestone(callId, LatencyTracker.milestoneIceChecking);
          break;
        case RTCIceConnectionState.RTCIceConnectionStateConnected:
          _txClient.latencyTracker
              .markCallMilestone(callId, LatencyTracker.milestoneIceConnected);
          // The tracker may already be completed (completeCallTracking ran
          // when the peer connection connected); record the mark directly on
          // the report binding so ice_connected_ms is never lost.
          _markV2Timing(callId, 'ice_connected_ms');
          break;
        case RTCIceConnectionState.RTCIceConnectionStateCompleted:
          _txClient.latencyTracker
              .markCallMilestone(callId, LatencyTracker.milestoneIceCompleted);
          break;
        default:
          break;
      }

      // Log to call report
      _callReportLogCollector?.logIceConnectionStateChanged(
        callId: callId,
        state: state.name,
      );
      final previousIceState = _previousIceConnectionState;
      _previousIceConnectionState = state;
      // The per-call recovery monitor owns ICE recovery decisions.
      _txClient.calls[callId]?.recoveryMonitor
          ?.onIceConnectionStateChanged(state);
      switch (state) {
        case RTCIceConnectionState.RTCIceConnectionStateConnected:
          CallTimingBenchmark.end();
          final Call? currentCall = _txClient.calls[callId];
          currentCall?.callHandler.changeState(CallState.active);
          onCallStateChange?.call(newSession, CallState.active);

          // Handle speakerphone state after ICE connection is established
          if (Platform.isAndroid) {
            Future.delayed(const Duration(milliseconds: 100), () {
              if (currentCall?.isReconnection == true) {
                // This is a reconnection - restore previous speakerphone state
                final bool shouldEnableSpeaker =
                    currentCall?.speakerPhone ?? false;
                currentCall?.enableSpeakerPhone(shouldEnableSpeaker);
                GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
                    .i(
                  'Peer :: Restored speakerphone state for Android reconnection: $shouldEnableSpeaker',
                );
              } else {
                // This is initial connection - always disable to fix Android bug
                // where speakerphone is enabled by default
                currentCall?.enableSpeakerPhone(false);
                GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
                    .i(
                  'Peer :: Automatically disabled speaker phone for Android call (initial connection)',
                );
              }
            });
          } else {
            // For iOS and other platforms, restore if enabled during reconnection
            final bool shouldEnableSpeaker = currentCall?.speakerPhone ?? false;
            if (shouldEnableSpeaker) {
              Future.delayed(const Duration(milliseconds: 100), () {
                currentCall?.enableSpeakerPhone(true);
                GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
                    .i(
                  'Peer :: Restored speakerphone state: enabled',
                );
              });
            }
          }

          // Cancel any reconnection timer for this call
          _txClient.onCallStateChangedToActive(callId);
        case RTCIceConnectionState.RTCIceConnectionStateFailed:
          // Structured warning. Recovery is owned by the call's recovery
          // monitor (fed above); without one, the legacy direct
          // renegotiation runs when the failure followed a disconnect.
          _txClient.handlePeerIceConnectionFailed(
            callId,
            afterDisconnect: previousIceState ==
                RTCIceConnectionState.RTCIceConnectionStateDisconnected,
          );
          break;
        case RTCIceConnectionState.RTCIceConnectionStateDisconnected:
          // Structured warning for lost ICE connectivity (VSDK-415).
          _txClient.emitWarningCode(
            TelnyxWarningCodes.iceConnectivityLost,
            callId: callId,
            reason: 'ICE connectivity lost',
            source: 'peer',
          );
          _statsManager?.stopStatsReporting();
          return;
        default:
          return;
      }
    };

    peerConnection?.onConnectionState = (state) {
      reportingBinding?.peerStates(
        reportingEpoch,
        connectionState: peerV2StateName(peerConnectionStates, state),
      );
      _v2PeerConnectionStateName = peerV2StateName(peerConnectionStates, state);
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .i('Peer :: Peer Connection State change :: $state');
      CallTimingBenchmark.mark('peer_state_${state.name}');
      _txClient.calls[callId]?.recoveryMonitor
          ?.onPeerConnectionStateChanged(state);
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnecting) {
        // DTLS handshake starts during peer connection connecting phase
        _txClient.latencyTracker
            .markCallMilestone(callId, LatencyTracker.milestoneDtlsConnecting);
        _txClient.latencyTracker
            .markCallMilestone(callId, LatencyTracker.milestonePeerConnecting);
      } else if (state ==
          RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        final Call? currentCall = _txClient.calls[callId];
        currentCall?.callHandler.changeState(CallState.active);
        onCallStateChange?.call(newSession, CallState.active);
        CallTimingBenchmark.end();

        // Latency milestones
        _txClient.latencyTracker
            .markCallMilestone(callId, LatencyTracker.milestoneDtlsConnected);
        _txClient.latencyTracker
            .markCallMilestone(callId, LatencyTracker.milestonePeerConnected);

        final timingsLogs =
            _txClient.latencyTracker.completeCallTracking(callId);
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
          'Peer :: CallTimings generated ${timingsLogs.length} entries for call $callId',
        );
        for (final entry in timingsLogs) {
          _callReportLogCollector?.addLog(
            level: entry['level'] as String? ?? 'info',
            message: entry['message'] as String? ?? '',
          );
        }
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        // Structured warning + route to the single recovery authority
        // (VSDK-415/416).
        _txClient.handlePeerConnectionFailed(callId);
      }
    };

    peerConnection?.onSignalingState = (state) {
      reportingBinding?.peerStates(
        reportingEpoch,
        signalingState: peerV2StateName(signalingStates, state),
      );
      _v2SignalingStateName = peerV2StateName(signalingStates, state);
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .i('Peer :: Signaling State change :: $state');
      // Log to call report
      _callReportLogCollector?.logSignalingStateChanged(
        callId: callId,
        state: state.name,
      );
    };

    peerConnection?.onIceGatheringState = (state) {
      final gatheringName = peerV2StateName(iceGatheringStates, state);
      reportingBinding?.peerStates(
        reportingEpoch,
        iceGatheringState: gatheringName,
      );
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .i('Peer :: ICE Gathering State change :: $state');
      if (gatheringName == 'gathering') {
        _v2IceGatheringStateName = gatheringName;
        _v2IceGatheringStartedAt ??= DateTime.now().toUtc();
      } else {
        _v2IceGatheringStateName = gatheringName;
      }
      // Latency milestones for ICE gathering
      switch (state) {
        case RTCIceGatheringState.RTCIceGatheringStateGathering:
          _txClient.latencyTracker.markCallMilestone(
            callId,
            LatencyTracker.milestoneIceGatheringStarted,
          );
          break;
        case RTCIceGatheringState.RTCIceGatheringStateComplete:
          _txClient.latencyTracker.markCallMilestone(
            callId,
            LatencyTracker.milestoneIceGatheringComplete,
          );
          // Primary trickle-ICE end-of-candidates signal.
          // The null-candidate callback (see onIceCandidate) and this gathering
          // state callback both route through `_sendEndOfCandidatesAndCleanup`,
          // which is idempotent via `_endOfCandidatesSent`. This replaces the
          // previous 500ms inactivity timer that could fire BEFORE gathering
          // actually completed on macOS for slow relay/srflx candidates — see
          // VSUP-279 / GH #297. The 5s fallback timer still runs as a safety
          // net for platforms where the complete state never fires.
          if (_useTrickleIce) {
            _sendEndOfCandidatesAndCleanup(callId);
          }
          break;
        default:
          break;
      }
      // Log to call report
      _callReportLogCollector?.logIceGatheringStateChanged(
        callId: callId,
        state: state.name,
      );
    };

    peerConnection?.onRemoveStream = (stream) {
      onRemoveRemoteStream?.call(newSession, stream);
      _remoteStreams.removeWhere((it) {
        return (it.id == stream.id);
      });
    };

    peerConnection?.onDataChannel = (channel) {
      _addDataChannel(newSession, channel);
    };

    newSession.peerConnection = peerConnection;

    // Mark peer setup complete for latency tracking
    _txClient.latencyTracker.markPeerSetupComplete(callId);

    return newSession;
  }

  void _addDataChannel(Session session, RTCDataChannel channel) {
    channel
      ..onDataChannelState = (e) {}
      ..onMessage = (RTCDataChannelMessage data) {
        onDataChannelMessage?.call(session, channel, data);
      };
    session.dc = channel;
    onDataChannel?.call(session, channel);
  }

  /// Starts reporting WebRTC statistics.
  ///
  /// [callId] The ID of the call.
  /// [peerId] The ID of the peer.
  /// [onCallQualityChange] Callback for call quality updates.
  /// Returns a [Future] that completes with true if stats reporting started successfully, false otherwise.
  /// Call report configuration options (set from Config)
  int _callReportInterval = 5000;
  String _callReportLogLevel = 'debug';
  int _callReportMaxLogEntries = 1000;

  /// Set call report configuration from Config
  void setCallReportConfig({
    int callReportInterval = 5000,
    String callReportLogLevel = 'debug',
    int callReportMaxLogEntries = 1000,
  }) {
    _callReportInterval = callReportInterval;
    _callReportLogLevel = callReportLogLevel;
    _callReportMaxLogEntries = callReportMaxLogEntries;
  }

  /// Cache a [ClientSummary] built from the active [Config] so it can be
  /// included in the final call report payload. Should be called at call
  /// start (e.g. from `invite()` / `answer()`). This is deliberately a
  /// call-start snapshot; later recovery changes such as relay escalation do
  /// not rewrite the original client configuration.
  void setClientSummary(ClientSummary? summary) {
    _clientSummary = summary;
  }

  /// Adds authoritative connection metadata received after call creation.
  void setResolvedCallReportConnection({String? region, String? dc}) {
    _clientSummary = _clientSummary?.copyWithResolvedConnection(
      region: region,
      dc: dc,
    );
    _callReportCollector?.updateStoredCallMetadata(
      clientSummary: _clientSummary,
    );
  }

  /// Adds authoritative Telnyx identifiers received after call creation.
  void setCallReportIdentifiers({String? sessionId, String? legId}) {
    _callReportTelnyxSessionId = sessionId ?? _callReportTelnyxSessionId;
    _callReportTelnyxLegId = legId ?? _callReportTelnyxLegId;
    _callReportCollector?.updateStoredCallMetadata(
      telnyxSessionId: _callReportTelnyxSessionId,
      telnyxLegId: _callReportTelnyxLegId,
    );
  }

  /// Get the log collector for external event logging
  CallReportLogCollector? get callReportLogCollector => _callReportLogCollector;

  /// Starts periodic WebRTC statistics collection for the given call.
  Future<bool> startStats(
    String callId,
    String peerId, {
    CallQualityCallback? onCallQualityChange,
    String? direction,
    String? destinationNumber,
    String? callerNumber,
  }) async {
    if (peerConnection == null) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .d('Peer connection null');
      // Peer was closed before stats could start — surface as structured
      // peer-closed-during-init error (44005).
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.peerClosedDuringInit,
        callId: callId,
      );
      return false;
    }

    if (_txClient.callReportV2Owner.enabled) {
      _v2CallId = callId;
      _v2Binding ??= _txClient.calls[callId]?.callReportV2Binding;
      if (_v2PeerEpoch == 0) _v2PeerEpoch = _v2Binding?.peerCreated() ?? 0;
      _v2FinalStats = null;
      _v2LastRemoteCandidateLine = null;
      _v2IceGatheringStateName = null;
      _v2IceGatheringStartedAt = null;
      _v2MediaTracker.reset();
      _v2StatsTimer?.cancel();
      _v2SampleClock
        ..reset()
        ..start();
      // Rule 2: the call's first media snapshot must carry `sending`.
      await _emitV2MediaSnapshot(
        transport: null,
        inReport: null,
        outReport: null,
        pair: null,
        reports: const [],
        numbers: const {},
      );
      _v2StatsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (_v2StatsInFlight == null) unawaited(_collectV2Stats(callId));
      });
    }

    // Create log collector
    _callReportLogCollector = CallReportLogCollector(
      maxEntries: _callReportMaxLogEntries,
      logLevel: _callReportLogLevel,
    );

    // Log call started event
    _callReportLogCollector?.logCallStarted(
      callId: callId,
      direction: direction ?? 'unknown',
      destinationNumber: destinationNumber,
      callerNumber: callerNumber,
    );
    _callReportLogCollector?.logNewCall(
      callId: callId,
      direction: direction ?? 'unknown',
      audio: true,
      video: false,
      debug: _debug,
      forceRelayCandidate: _forceRelayCandidate,
      mutedMicOnStart: _initialMuteState,
      trickleIce: _useTrickleIce,
      destinationNumber: destinationNumber,
      callerNumber: callerNumber,
      telnyxSessionId: _callReportTelnyxSessionId,
      telnyxLegId: _callReportTelnyxLegId,
    );

    // Always start call report collector (for post-call reporting)
    _callReportCollector = CallReportCollector(
      options: CallReportOptions(
        intervalMs: _callReportInterval,
      ),
      logCollector: _callReportLogCollector,
    );
    _callReportCollector?.start(peerConnection!);
    GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
        .d('Peer :: CallReportCollector started for $callId');

    final callReportId = _txClient.callReportId;
    final host = _txClient.socketHost;
    if (callReportId != null && host != null) {
      _callReportCollector?.storeUploadConfig(
        callReportId: callReportId,
        host: host,
        summary: CallSummary(
          callId: callId,
          destinationNumber: destinationNumber,
          callerNumber: callerNumber,
          direction: direction ?? 'unknown',
          telnyxSessionId: _callReportTelnyxSessionId,
          telnyxLegId: _callReportTelnyxLegId,
          sdkVersion: VersionUtils.getSDKVersion(),
          clientSummary: _clientSummary,
        ),
        voiceSdkId: _txClient.voiceSdkId,
      );
    }

    // Quality-warning monitor: interprets per-interval stats and emits
    // structured warnings (LOW_BYTES_*, HIGH_RTT, LOW_MOS, …). The
    // LOW_BYTES_RECEIVED / LOW_BYTES_SENT warnings are bridged into the call's
    // recovery monitor as stalled-media evidence.
    _qualityWarningMonitor = QualityWarningMonitor(
      callId: callId,
      onWarning: (warning) {
        // Keep application callbacks and recovery work off the stats tick so
        // a slow warning listener cannot delay the next collection interval.
        scheduleMicrotask(() {
          _txClient.emitTelnyxWarning(
            warning,
            callId: callId,
            source: 'quality_warning_monitor',
          );
          if (warning.code == TelnyxWarningCodes.lowBytesReceived ||
              (warning.code == TelnyxWarningCodes.lowBytesSent &&
                  _hasActiveUnmutedLocalAudioTrack())) {
            _txClient.calls[callId]?.recoveryMonitor?.onMediaStalled();
          }
        });
      },
    );
    // Re-read the nullable monitor for every interval so shutdown can safely
    // detach it without leaving a captured callback target behind.
    _callReportCollector?.onStatsInterval = (interval) {
      _qualityWarningMonitor?.checkStats(interval);
    };

    // Only start WebRTC stats reporter if debug mode is enabled
    if (_debug == false) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).d(
        'Peer :: Stats manager will not start. Debug mode not enabled on config',
      );
      return true; // Return true because call report collector started
    }

    _statsManager = WebRTCStatsReporter(
      _socket,
      peerConnection!,
      callId,
      peerId,
      _txClient.isDebug(),
      onCallQualityChange: onCallQualityChange,
    );
    await _statsManager?.startStatsReporting();

    return true;
  }

  /// Stops reporting WebRTC statistics for a specific call.
  /// Awaits final stats collection to ensure no data is lost.
  ///
  /// [callId] The ID of the call to stop stats for.
  Future<void> stopStats(String callId) async {
    _v2StatsTimer?.cancel();
    _v2StatsTimer = null;
    // Snapshot before the existing closeSession path disposes the native peer. Local
    // observation failure/deadline cannot prevent V1 cleanup or delay calls indefinitely.
    if (_txClient.callReportV2Owner.enabled) {
      await captureFinalV2Stats(callId);
    }
    // Detach the quality-warning bridge first so a late-arriving interval
    // cannot fire no-RTP evidence after the call is already shutting down.
    _callReportCollector?.onStatsInterval = null;
    _qualityWarningMonitor = null;

    // Stop call report collector (always) - await to capture final stats
    await _callReportCollector?.stop();
    GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
        .i('Peer :: CallReportCollector stopped for $callId');

    // Stop WebRTC stats reporter if it was started
    if (_debug) {
      _statsManager?.stopStatsReporting();
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .i('Peer :: Stats Manager stopped for $callId');
    }
  }

  Future<void> _collectV2Stats(String callId) {
    final pending = _v2StatsInFlight;
    if (pending != null) return pending;
    final epoch = _v2PeerEpoch;
    final binding = _v2Binding;
    final operation = () async {
      try {
        final connection = peerConnection;
        if (connection == null) return;
        final reports =
            await connection.getStats().timeout(const Duration(seconds: 1));
        if (!identical(connection, peerConnection) || epoch != _v2PeerEpoch)
          return;
        StatsReport? first(String type, {bool audio = false}) {
          for (final report in reports) {
            if (report.type != type) continue;
            if (audio &&
                (report.values['kind'] ?? report.values['mediaType']) !=
                    'audio') continue;
            return report;
          }
          return null;
        }

        final transport = first('transport');
        final selectedId =
            transport?.values['selectedCandidatePairId'] as String?;
        StatsReport? pair;
        for (final report in reports) {
          if (report.type == 'candidate-pair' &&
              (report.id == selectedId ||
                  (selectedId == null && report.values['selected'] == true))) {
            pair = report;
            break;
          }
        }
        // The media-playout and media-source rows carry no `kind`, so they are
        // never gated on mediaType — the shared reducer derives
        // jitter_buffer_ms, in/out level, played_samples and synthesized_ms
        // from them like the JS ROWS table.
        final sources = <String, StatsReport?>{
          'in': first('inbound-rtp', audio: true),
          'out': first('outbound-rtp', audio: true),
          'rin': first('remote-inbound-rtp', audio: true),
          'rout': first('remote-outbound-rtp', audio: true),
          'src': first('media-source'),
          'play': first('media-playout'),
          'pair': pair,
          'tr': transport
        };
        final numbers = <String, double>{};
        for (final source in sources.entries) {
          source.value?.values.forEach((key, value) {
            final number = value is num ? value.toDouble() : null;
            if (number != null && number.isFinite)
              numbers['${source.key}.$key'] = number;
          });
        }
        // JS pairs.*: the same per-pair counters summed over ALL candidate
        // pairs, next to the selected pair's pair.* values, keyed by the raw
        // JS stats names (the KMP core reads totals from `pairs.` + the raw
        // key).
        const pairsSumKeys = {
          'bytesSent',
          'bytesReceived',
          'packetsSent',
          'packetsReceived',
          'packetsDiscardedOnSend',
          'bytesDiscardedOnSend',
          'requestsSent',
          'requestsReceived',
          'responsesSent',
          'responsesReceived',
          'consentRequestsSent',
        };
        for (final report in reports) {
          if (report.type != 'candidate-pair') continue;
          report.values.forEach((key, value) {
            if (!pairsSumKeys.contains(key)) return;
            final number =
                value is num && value.isFinite ? value.toDouble() : null;
            if (number == null) return;
            final sumKey = 'pairs.$key';
            numbers[sumKey] = (numbers[sumKey] ?? 0) + number;
          });
        }
        final intervalMs =
            _v2SampleClock.elapsedMilliseconds.clamp(1, 2147483647).toDouble();
        _v2SampleClock
          ..reset()
          ..start();
        // First-packet marks, from the first V2 stats sample whose counters
        // moved, measured against the LatencyTracker call start. They are
        // recorded before the sample is noted: the first post-ICE sample
        // emits call_timings, which must already carry this sample's marks.
        final elapsed = _txClient.latencyTracker.elapsedSinceCallStart(callId);
        if (elapsed != null) {
          if ((numbers['out.packetsSent'] ?? 0) > 0) {
            binding?.timing('first_packet_sent_ms', elapsed);
          }
          if ((numbers['in.packetsReceived'] ?? 0) > 0) {
            binding?.timing('first_packet_received_ms', elapsed);
          }
        }
        binding?.statsSampleObserved();
        binding?.stats(epoch, numbers, intervalMs, pair?.id);
        _reportV2RemoteCandidate(pair, reports, binding);
        await _emitV2MediaSnapshot(
          transport: transport,
          inReport: sources['in'],
          outReport: sources['out'],
          pair: pair,
          reports: reports,
          numbers: numbers,
        );
      } catch (_) {
        // The counter reaches the call_ended extra; the failed sample itself
        // stays unreported.
        _v2StatsFailures++;
        /* Best-effort observation must not affect call behavior. */
      }
    }();
    _v2StatsInFlight = operation;
    return operation.whenComplete(() {
      _v2StatsInFlight = null;
    });
  }

  /// One bounded final raw snapshot shared by all existing stop/disposal paths.
  Future<void> captureFinalV2Stats(String callId) =>
      _v2FinalStats ??= () async {
        _v2StatsTimer?.cancel();
        _v2StatsTimer = null;
        final pending = _v2StatsInFlight;
        if (pending != null) await pending;
        await _collectV2Stats(callId);
      }();

  /// Test seam: bind the V2 reporting binding and peer epoch without running
  /// the full stats loop setup.
  @visibleForTesting
  void bindV2ForTest(CallReportV2Call binding, {required int epoch}) {
    _v2Binding = binding;
    _v2PeerEpoch = epoch;
    _v2CallId = _v2CallId ?? binding.callId;
  }

  /// Test seam: bind the local media stream as the SDK does in
  /// [_createSession] (the ready-state observation itself runs in
  /// [createStream]).
  @visibleForTesting
  void bindV2LocalStreamForTest(MediaStream stream) {
    _localStream = stream;
  }

  /// Test seam: track the remote audio track as the SDK does in
  /// [onTrack] / [onAddStream].
  @visibleForTesting
  void trackV2RemoteAudioTrackForTest(MediaStreamTrack track) {
    _trackV2RemoteAudioTrack(track);
  }

  /// Records one call timing mark directly on the V2 report binding, measured
  /// against the LatencyTracker call start (kept for calls whose tracking
  /// already completed), so marks that fire after [LatencyTracker]
  /// completeCallTracking are never lost.
  void _markV2Timing(String callId, String field) {
    final binding = _v2Binding ?? _txClient.calls[callId]?.callReportV2Binding;
    if (binding == null) return;
    final elapsed = _txClient.latencyTracker.elapsedSinceCallStart(callId);
    if (elapsed == null) return;
    binding.timing(field, elapsed);
  }

  /// The measured microphone state: null when unmeasurable (no local stream
  /// or track), otherwise whether audio is currently being sent.
  bool? get _v2SendingState {
    final stream = _localStream;
    if (stream == null) return null;
    final tracks = stream.getAudioTracks();
    if (tracks.isEmpty) return null;
    return tracks.first.enabled;
  }

  /// The peer-connection states last reported by the callbacks, keyed for the
  /// media tracker; absent until the platform reports them.
  String? _v2IceConnectionStateName;
  String? _v2SignalingStateName;
  String? _v2PeerConnectionStateName;

  /// The RTC configuration the SDK built for this call (names only).
  Map<String, Object?>? _v2PeerConfiguration;

  /// The remote audio track observed on the call, for the audio extra.
  MediaStreamTrack? _v2RemoteAudioTrack;

  /// The W3C readyState of the tracked tracks, observed by the SDK:
  /// flutter_webrtc exposes no readyState getter, so a track is "live" from
  /// creation until its onEnded fires or the SDK stops it, then "ended".
  String? _v2LocalAudioReadyState;
  String? _v2RemoteAudioReadyState;

  /// Starts the ready-state observation of the local microphone track: the
  /// observation itself must never affect call behavior.
  void _observeV2LocalStream(MediaStream stream) {
    try {
      final tracks = stream.getAudioTracks();
      if (tracks.isNotEmpty) _observeV2LocalTrack(tracks.first);
    } catch (_) {
      /* Best-effort observation must not affect call behavior. */
    }
  }

  /// Marks the track live and flips the tracked ready state to "ended" when
  /// the platform fires onEnded (or the SDK stops the track itself).
  void _observeV2LocalTrack(MediaStreamTrack track) {
    _v2LocalAudioReadyState = 'live';
    track.onEnded = () => _v2LocalAudioReadyState = 'ended';
  }

  void _observeV2RemoteTrack(MediaStreamTrack track) {
    _v2RemoteAudioReadyState = 'live';
    track.onEnded = () => _v2RemoteAudioReadyState = 'ended';
  }

  /// Ends the tracked local track observation when the SDK stops the track
  /// itself, mirroring the W3C `stop()` -> readyState "ended" semantics.
  void _stopV2LocalTracks() {
    _localStream?.getTracks().forEach((track) {
      _v2LocalAudioReadyState = 'ended';
      unawaited(track.stop());
    });
  }

  /// Captures the remote audio track for the audio extra (from onTrack /
  /// onAddStream): tracks its ready state and keeps the last track seen.
  void _trackV2RemoteAudioTrack(MediaStreamTrack track) {
    _observeV2RemoteTrack(track);
    _v2RemoteAudioTrack ??= track;
  }

  /// The transceivers fetched once per peer connection (identity is stable).
  List<RTCRtpTransceiver>? _v2Transceivers;

  /// Gathers the audio-area facts: the negotiated direction, the applied
  /// microphone processing, the remote track. Only values the platform really
  /// reports travel.
  Future<_V2TransceiverFacts> _v2TransceiverFacts(
    RTCPeerConnection? connection,
  ) async {
    String? directionName;
    String? requestedName;
    String? mid;
    try {
      // flutter_webrtc snapshots `mid` when the list is fetched, so the list
      // is re-read until negotiation assigned one.
      var transceivers = _v2Transceivers;
      if (transceivers == null ||
          !transceivers.any((transceiver) => transceiver.mid.isNotEmpty)) {
        transceivers = _v2Transceivers = await connection?.getTransceivers();
      }
      if (transceivers != null) {
        for (final transceiver in transceivers) {
          final transceiverMid = transceiver.mid;
          if (mid == null && transceiverMid.isNotEmpty) {
            mid = transceiverMid;
          }
          final current = await transceiver.getCurrentDirection();
          if (directionName == null && current != null) {
            directionName = current.name
                .replaceAll('RTCTransceiverDirection', '')
                .toLowerCase();
          }
          final requested = await transceiver.getDirection();
          if (requestedName == null) {
            requestedName = requested.name
                .replaceAll('RTCTransceiverDirection', '')
                .toLowerCase();
          }
        }
      }
    } catch (_) {
      // Best-effort observation must not affect call behavior.
    }
    return _V2TransceiverFacts(
      direction: directionName,
      requestedDirection: requestedName,
      mid: mid,
      inputSettings: _v2InputSettings(),
      remoteTrack: _v2RemoteTrack(),
    );
  }

  Map<String, Object?>? _v2InputSettings() {
    try {
      final stream = _localStream;
      if (stream == null) return null;
      final tracks = stream.getAudioTracks();
      if (tracks.isEmpty) return null;
      final settings = tracks.first.getSettings();
      double? number(Object? value) =>
          value is num && value.isFinite ? value.toDouble() : null;
      bool? boolValue(Object? value) => value is bool ? value : null;
      // Android track settings carry no rate/channels: the audio device
      // module's recording format is the same fact (native #903).
      final format = _txClient.callReportV2Owner.audioInputFormat;
      final result = {
        'sample_rate':
            number(settings['sampleRate']) ?? number(format?['sampleRate']),
        'channel_count':
            number(settings['channelCount']) ?? number(format?['channelCount']),
        'echo_cancellation': boolValue(settings['echoCancellation']),
        'auto_gain_control': boolValue(settings['autoGainControl']),
        'noise_suppression': boolValue(settings['noiseSuppression']),
      }..removeWhere((key, value) => value == null);
      return result.isEmpty ? null : result;
    } catch (_) {
      return null;
    }
  }

  Map<String, Object?>? _v2RemoteTrack() {
    final track = _v2RemoteAudioTrack;
    if (track == null) return null;
    return {
      'enabled': track.enabled,
      if (_v2RemoteAudioReadyState != null)
        'ready_state': _v2RemoteAudioReadyState,
    };
  }

  Future<RTCRtpParameters?> _firstSenderParameters(
    RTCPeerConnection? connection,
  ) async {
    try {
      final senders = await connection?.getSenders();
      if (senders == null || senders.isEmpty) return null;
      return senders.first.parameters;
    } catch (_) {
      return null;
    }
  }

  Future<RTCRtpParameters?> _firstReceiverParameters(
    RTCPeerConnection? connection,
  ) async {
    try {
      final receivers = await connection?.getReceivers();
      if (receivers == null || receivers.isEmpty) return null;
      return receivers.first.parameters;
    } catch (_) {
      return null;
    }
  }

  double? _encodingSsrc(RTCRtpParameters? parameters) {
    final encodings = parameters?.encodings;
    if (encodings == null || encodings.isEmpty) return null;
    final ssrc = encodings.first.ssrc;
    if (ssrc == null) return null;
    return ssrc.toDouble();
  }

  String? _transportText(StatsReport? transport, String camel, String snake) {
    final value = transport?.values[camel] ?? transport?.values[snake];
    if (value is! String || value.isEmpty) return null;
    return value;
  }

  String? _statsText(StatsReport? report, String key) {
    final value = report?.values[key];
    if (value is! String || value.isEmpty) return null;
    return value;
  }

  bool? _statsBool(StatsReport? report, String key) {
    final value = report?.values[key];
    if (value is! bool) return null;
    return value;
  }

  String? _certificateAlgorithm(
    StatsReport? transport,
    List<StatsReport> reports,
    String camelIdKey,
    String snakeIdKey,
  ) {
    final id = transport?.values[camelIdKey] ?? transport?.values[snakeIdKey];
    if (id is! String || id.isEmpty) return null;
    for (final report in reports) {
      if (report.type != 'certificate' || report.id != id) continue;
      final algorithm = report.values['fingerprintAlgorithm'] ??
          report.values['fingerprint_algorithm'];
      if (algorithm is String && algorithm.isNotEmpty) return algorithm;
      return null;
    }
    return null;
  }

  Map<String, Object?>? _v2BoundedSnapshot(Map<String, Object?> payload) =>
      v2BoundedMediaSnapshot(payload);

  double? get _v2SinceGatheringStartedMs {
    final startedAt = _v2IceGatheringStartedAt;
    if (startedAt == null) return null;
    return DateTime.now()
        .toUtc()
        .difference(startedAt)
        .inMilliseconds
        .clamp(0, 1 << 31)
        .toDouble();
  }

  /// Reports one gathered local candidate with its signaling state. The SDP
  /// line is parsed by the shared bridge like JS `CallTelemetry`.
  @visibleForTesting
  void reportV2LocalIceCandidate(RTCIceCandidate candidate) {
    _reportV2LocalCandidate(candidate);
  }

  /// The bound wait for the peer-connection stats lookup that resolves the
  /// STUN/TURN server url (and the relay protocol) of a gathered srflx/relay
  /// candidate. On expiry the fact is emitted without the server detail.
  static const Duration _v2CandidateStatsWait = Duration(seconds: 1);

  void _reportV2LocalCandidate(RTCIceCandidate candidate) {
    final binding =
        _v2Binding ?? _txClient.calls[_v2CallId]?.callReportV2Binding;
    final line = candidate.candidate;
    if (binding == null || line == null || line.isEmpty) return;
    _v2IceGatheringStartedAt ??= DateTime.now().toUtc();
    if (!_v2CandidateLineUsesServer(line)) {
      // Host candidates never carry a url, like JS.
      _emitV2LocalCandidate(binding, candidate, line);
      return;
    }
    // srflx/relay candidates carry the STUN/TURN url (and, relay only, the
    // relay protocol) in the peer connection's local-candidate stats report;
    // resolve it with a bounded wait and emit without it on any failure.
    unawaited(() async {
      ({String? url, String? relayProtocol})? detail;
      try {
        detail = await _v2LocalCandidateServerDetail(line);
      } catch (_) {
        detail = const (url: null, relayProtocol: null);
      }
      _emitV2LocalCandidate(
        binding,
        candidate,
        line,
        url: detail?.url,
        relayProtocol: detail?.relayProtocol,
      );
    }());
  }

  void _emitV2LocalCandidate(
    CallReportV2Call binding,
    RTCIceCandidate candidate,
    String line, {
    String? url,
    String? relayProtocol,
  }) {
    binding.iceCandidate(
      _v2PeerEpoch,
      candidateLine: line,
      side: 'local',
      url: url,
      relayProtocol: relayProtocol,
      signaled: true,
      sinceGatheringStartedMs: _v2SinceGatheringStartedMs,
      sdpMid: candidate.sdpMid,
      sdpMLineIndex: candidate.sdpMLineIndex,
      iceGatheringState: _v2IceGatheringStateName,
    );
  }

  /// Whether the candidate line reports a server-reflexive or relayed
  /// candidate (the only local types whose STUN/TURN url the stats can
  /// provide; host candidates never carry one, like JS).
  static bool _v2CandidateLineUsesServer(String line) {
    final lowered = line.toLowerCase();
    return lowered.contains('typ srflx') || lowered.contains('typ relay');
  }

  /// The candidate line members needed to find the matching local-candidate
  /// stats report: address, port, protocol and type. Null when the line does
  /// not carry the standard SDP shape.
  static (
    String address,
    int port,
    String? protocol,
    String type,
  )? _v2ParseCandidateLine(String line) {
    final tokens = line.trim().split(RegExp(r'\s+'));
    final typIndex = tokens.indexOf('typ');
    if (typIndex < 3 || tokens.length <= typIndex + 1) return null;
    final address = tokens[typIndex - 2];
    final port = int.tryParse(tokens[typIndex - 1]);
    if (address.isEmpty || port == null) return null;
    String? protocol;
    for (final token in tokens.take(typIndex - 2)) {
      final lowered = token.toLowerCase();
      if (lowered == 'udp' || lowered == 'tcp') protocol = lowered;
    }
    return (address, port, protocol, tokens[typIndex + 1]);
  }

  /// The STUN/TURN server url (and, relay only, the relay protocol) of the
  /// gathered candidate, read from the peer connection's local-candidate
  /// stats report matching the candidate line. Empty results on timeout or
  /// missing stats; null on any lookup failure. Either way the fact still
  /// leaves without the server detail.
  Future<({String? url, String? relayProtocol})?> _v2LocalCandidateServerDetail(
      String line) async {
    final parsed = _v2ParseCandidateLine(line);
    if (parsed == null) return const (url: null, relayProtocol: null);
    final connection = peerConnection;
    if (connection == null) return const (url: null, relayProtocol: null);
    final List<StatsReport> reports;
    try {
      reports = await connection.getStats().timeout(
            _v2CandidateStatsWait,
            onTimeout: () => const [],
          );
    } catch (_) {
      return null;
    }
    for (final report in reports) {
      if (report.type != 'local-candidate') continue;
      final values = report.values;
      final ip = values['ip'] ?? values['address'];
      final port = values['port'];
      if (ip is! String ||
          ip.isEmpty ||
          ip != parsed.$1 ||
          port is! num ||
          port.toDouble() != parsed.$2.toDouble()) {
        continue;
      }
      final protocol = values['protocol'];
      if (protocol is String &&
          protocol.isNotEmpty &&
          parsed.$3 != null &&
          protocol.toLowerCase() != parsed.$3) {
        continue;
      }
      final rawUrl = values['url'];
      final url = rawUrl is String && rawUrl.isNotEmpty ? rawUrl : null;
      String? relayProtocol;
      if (parsed.$4 == 'relay') {
        final raw = values['relayProtocol'] ?? values['relay_protocol'];
        if (raw is String && raw.isNotEmpty) relayProtocol = raw;
      }
      return (url: url, relayProtocol: relayProtocol);
    }
    return const (url: null, relayProtocol: null);
  }

  /// The call's final stats observation state, as the `call_ended` extra
  /// reports it: whether the final getStats capture ran at the end of the
  /// call and how many getStats observations failed during the call.
  bool get v2FinalStatsAttempted => _v2FinalStats != null;
  int get v2StatsFailures => _v2StatsFailures;
  int _v2StatsFailures = 0;

  /// Builds an SDP candidate line from a stats candidate report when the
  /// required members are present; null otherwise.
  @visibleForTesting
  String? v2CandidateSdpLine(StatsReport? report) {
    final values = report?.values;
    if (values == null) return null;
    final existing = values['candidate'];
    if (existing is String && existing.isNotEmpty) return existing;
    final type = values['candidateType'] ?? values['candidate_type'];
    final protocol = values['protocol'];
    final address = values['ip'] ?? values['address'];
    final port = values['port'];
    if (type is! String ||
        type.isEmpty ||
        protocol is! String ||
        protocol.isEmpty ||
        address is! String ||
        address.isEmpty ||
        port is! num) {
      return null;
    }
    final foundation = values['foundation'];
    final priority = values['priority'];
    return 'candidate:'
        '${foundation is String && foundation.isNotEmpty ? foundation : '0'}'
        ' 1 $protocol ${priority is num ? priority.round() : 0}'
        ' $address ${port.round()} typ $type';
  }

  /// Reports the remote candidate of the selected pair once per pair change.
  /// Remote candidates are only observable through the stats reports.
  void _reportV2RemoteCandidate(
    StatsReport? pair,
    List<StatsReport> reports,
    CallReportV2Call? binding,
  ) {
    final remoteId = pair?.values['remoteCandidateId'] as String?;
    if (remoteId is! String || remoteId.isEmpty || binding == null) return;
    StatsReport? remote;
    for (final report in reports) {
      if (report.type == 'remote-candidate' && report.id == remoteId) {
        remote = report;
        break;
      }
    }
    if (remote == null) return;
    final line = v2CandidateSdpLine(remote);
    if (line == null || line == _v2LastRemoteCandidateLine) return;
    _v2LastRemoteCandidateLine = line;
    binding.iceCandidate(
      _v2PeerEpoch,
      candidateLine: line,
      side: 'remote',
      sinceGatheringStartedMs: _v2SinceGatheringStartedMs,
      iceGatheringState: _v2IceGatheringStateName,
    );
  }

  /// Builds the contract-shaped candidate object for the media pair group;
  /// null when the report does not carry a decodable typed candidate.
  @visibleForTesting
  Map<String, Object?>? v2CandidateObjectFor(StatsReport? report) {
    final values = report?.values;
    if (values == null) return null;
    final type = values['candidateType'] ?? values['candidate_type'];
    final protocol = values['protocol'];
    if (type is! String ||
        type.isEmpty ||
        protocol is! String ||
        protocol.isEmpty) {
      return null;
    }
    const candidateTypes = {'host', 'srflx', 'prflx', 'relay'};
    const protocols = {'udp', 'tcp'};
    if (!candidateTypes.contains(type) || !protocols.contains(protocol)) {
      return null;
    }
    final networkType = values['networkType'] ?? values['network_type'];
    return {
      'candidate_type': type,
      'protocol': protocol,
      if (values['ip'] is String || values['address'] is String)
        'address': (values['ip'] ?? values['address']) as String,
      if (values['port'] is num) 'port': (values['port'] as num).toDouble(),
      if (values['foundation'] is String) 'foundation': values['foundation'],
      if (values['priority'] is num)
        'priority': (values['priority'] as num).toDouble(),
      if (networkType is String &&
          const {
            'ethernet',
            'wifi',
            'cellular',
            'vpn',
            'unknown',
          }.contains(networkType))
        'network_type': networkType,
    };
  }

  /// Builds the contract-shaped codec object for the media codec group;
  /// null when the report does not carry a complete decodable codec.
  @visibleForTesting
  Map<String, Object?>? v2CodecObjectFor(
      String? codecId, List<StatsReport> reports) {
    if (codecId is! String || codecId.isEmpty) return null;
    for (final report in reports) {
      if (report.type != 'codec' || report.id != codecId) continue;
      final mimeType = report.values['mimeType'] ?? report.values['mime_type'];
      final clockRate =
          report.values['clockRate'] ?? report.values['clock_rate'];
      final channels = report.values['channels'];
      final payloadType =
          report.values['payloadType'] ?? report.values['payload_type'];
      if (mimeType is! String ||
          clockRate is! num ||
          payloadType is! num ||
          channels is! num) {
        return null;
      }
      return {
        'mime_type': mimeType,
        'clock_rate': clockRate.toDouble(),
        'channels': channels.toDouble(),
        'payload_type': payloadType.toDouble(),
        if (report.values['sdpFmtpLine'] is String)
          'sdp_fmtp_line': report.values['sdpFmtpLine'],
      };
    }
    return null;
  }

  /// One media snapshot per changed group per the rule-2 protocol, delegated
  /// to the pure tracker so the change-detection protocol stays testable.
  Future<void> _emitV2MediaSnapshot({
    required StatsReport? transport,
    required StatsReport? inReport,
    required StatsReport? outReport,
    required StatsReport? pair,
    required List<StatsReport> reports,
    required Map<String, double> numbers,
  }) async {
    final binding = _v2Binding;
    if (binding == null || !binding.valid) return;
    String? dtlsStateValue;
    final rawDtls =
        transport?.values['dtlsState'] ?? transport?.values['dtls_state'];
    if (rawDtls is String &&
        const {'new', 'connecting', 'connected', 'closed', 'failed'}
            .contains(rawDtls)) {
      dtlsStateValue = rawDtls;
    }
    final codecIn =
        v2CodecObjectFor(inReport?.values['codecId'] as String?, reports);
    final codecOut =
        v2CodecObjectFor(outReport?.values['codecId'] as String?, reports);
    final localId = pair?.values['localCandidateId'] as String?;
    final remoteId = pair?.values['remoteCandidateId'] as String?;
    StatsReport? candidateReport(String? id) {
      if (id is! String || id.isEmpty) return null;
      for (final report in reports) {
        if ((report.type == 'local-candidate' ||
                report.type == 'remote-candidate') &&
            report.id == id) {
          return report;
        }
      }
      return null;
    }

    final localReport = candidateReport(localId);
    final remoteReport = candidateReport(remoteId);
    final localCandidate = v2CandidateObjectFor(localReport);
    if (localCandidate != null) {
      final url = localReport?.values['url'];
      if (url is String && url.isNotEmpty) localCandidate['url'] = url;
    }
    final remoteCandidate = v2CandidateObjectFor(remoteReport);
    final connection = peerConnection;
    final transceiverFacts = await _v2TransceiverFacts(connection);
    final sendParameters = await _firstSenderParameters(connection);
    final receiveParameters = await _firstReceiverParameters(connection);
    final state = <String, Object?>{
      'sending': _v2SendingState,
      'direction': transceiverFacts.direction,
      'input_settings': transceiverFacts.inputSettings,
      'input_ready_state': _v2LocalAudioReadyState,
      'remote_track': transceiverFacts.remoteTrack,
      'requested_direction': transceiverFacts.requestedDirection,
      'codec_in': codecIn,
      'codec_out': codecOut,
      'target_bitrate_bps': numbers['out.targetBitrate'],
      'mid': transceiverFacts.mid,
      'ssrc_out': _encodingSsrc(sendParameters),
      'ssrc_in': _encodingSsrc(receiveParameters),
      'send_parameters': v2RtpParametersFor(sendParameters),
      'receive_parameters': v2RtpParametersFor(receiveParameters),
      'local_candidate': localCandidate,
      'remote_candidate': remoteCandidate,
      'pair_id': pair?.id,
      'pair_state': _statsText(pair, 'state'),
      'pair_nominated': _statsBool(pair, 'nominated'),
      'ice_state': _v2IceConnectionStateName,
      'dtls_state': dtlsStateValue,
      'peer_connection_state': _v2PeerConnectionStateName,
      'ice_gathering_state': _v2IceGatheringStateName,
      'signaling_state': _v2SignalingStateName,
      'srtp_cipher': _transportText(transport, 'srtpCipher', 'srtp_cipher'),
      'dtls_version': _transportText(transport, 'tlsVersion', 'tls_version'),
      'dtls_cipher': _transportText(transport, 'dtlsCipher', 'dtls_cipher'),
      'dtls_role': _transportText(transport, 'dtlsRole', 'dtls_role'),
      'ice_role': _transportText(transport, 'iceRole', 'ice_role'),
      'local_certificate_algorithm': _certificateAlgorithm(
          transport, reports, 'localCertificateId', 'local_certificate_id'),
      'remote_certificate_algorithm': _certificateAlgorithm(
          transport, reports, 'remoteCertificateId', 'remote_certificate_id'),
      'peer_configuration': _v2PeerConfiguration,
    }..removeWhere((key, value) => value == null);
    for (final payload in _v2MediaTracker.next(state)) {
      final bounded = _v2BoundedSnapshot(payload);
      if (bounded == null) continue;
      binding.mediaSnapshot(_v2PeerEpoch, bounded);
    }
  }

  /// Duration already tracked by the V1 collector, not a second Dart reporting clock.
  double? get existingCallDurationMs =>
      _callReportCollector?.elapsedDurationMilliseconds;

  /// Posts the collected call report to voice-sdk-proxy.
  /// Should be called after stopStats() when the call ends.
  Future<void> postCallReport({
    required String callId,
    required String direction,
    String? destinationNumber,
    String? callerNumber,
    String? state,
    String? telnyxSessionId,
    String? telnyxLegId,
  }) async {
    if (_callReportCollector == null) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .d('Peer :: No call report collector to post');
      return;
    }

    final callReportId = _txClient.callReportId;
    final host = _txClient.socketHost;

    if (callReportId == null) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .d('Peer :: Cannot post call report: callReportId not available');
      return;
    }

    if (host == null) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .e('Peer :: Cannot post call report: socket host not available');
      return;
    }

    // Log call ended event
    _callReportLogCollector?.logCallEnded(
      callId: callId,
      reason: state,
    );

    final summary = CallSummary(
      callId: callId,
      destinationNumber: destinationNumber,
      callerNumber: callerNumber,
      direction: direction,
      state: state,
      telnyxSessionId: telnyxSessionId,
      telnyxLegId: telnyxLegId,
      sdkVersion: VersionUtils.getSDKVersion(),
      clientSummary: _clientSummary,
    );

    // Store upload config for intermediate segment flushing
    _callReportCollector!.storeUploadConfig(
      callReportId: callReportId,
      host: host,
      summary: summary,
      voiceSdkId: _txClient.voiceSdkId,
    );

    await _callReportCollector!.postReport(
      summary: summary,
      callReportId: callReportId,
      host: host,
      voiceSdkId: _txClient.voiceSdkId,
    );
  }

  void _send(event) {
    _socket.send(event);
  }

  Future<void> _cleanSessions() async {
    _v2StatsTimer?.cancel();
    _v2StatsTimer = null;
    _stopNegotiationTimer();
    _stopTrickleIceTimer();
    _statsManager?.stopStatsReporting();
    await _callReportCollector?.stop();

    if (_localStream != null) {
      _stopV2LocalTracks();
      await _localStream!.dispose();
      _localStream = null;
    }
    for (final sess in _sessions.values) {
      if (_txClient.callReportV2Owner.enabled)
        await captureFinalV2Stats(sess.sid);
      await sess.peerConnection?.close();
      await sess.peerConnection?.dispose();
      await sess.dc?.close();
    }
    _sessions.clear();
  }

  Future<void> _closeSession(Session session) async {
    _stopNegotiationTimer();
    _stopTrickleIceTimer();

    _stopV2LocalTracks();
    await _localStream?.dispose();
    _localStream = null;
    await stopStats(session.sid);
    await session.peerConnection?.close();
    await session.peerConnection?.dispose();
    await session.dc?.close();
  }

  /// Sets a callback to be invoked when ICE negotiation is complete
  void _setOnNegotiationComplete(Function() callback) {
    _onNegotiationComplete = callback;
    _startNegotiationTimer();
  }

  /// Starts the negotiation timer that checks for ICE candidate timeout
  void _startNegotiationTimer() {
    _negotiationTimer?.cancel();
    _negotiationTimer = Timer.periodic(
      const Duration(milliseconds: _negotiationTimeout),
      (timer) {
        if (_lastCandidateTime == null) return;

        final timeSinceLastCandidate =
            DateTime.now().difference(_lastCandidateTime!).inMilliseconds;
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).d(
          'Time since last candidate: ${timeSinceLastCandidate}ms',
        );

        if (timeSinceLastCandidate >= _negotiationTimeout) {
          GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
              .d('Negotiation timeout reached');
          _onNegotiationComplete?.call();
          _stopNegotiationTimer();
        }
      },
    );
  }

  /// Stops and cleans up the negotiation timer
  void _stopNegotiationTimer() {
    _negotiationTimer?.cancel();
    _negotiationTimer = null;
  }

  /// Starts/resets the trickle ICE FALLBACK timer.
  ///
  /// This is a safety-net only — the primary end-of-candidates signal is the
  /// `RTCIceGatheringStateComplete` callback in `onIceGatheringState`. If the
  /// complete state never fires for a given platform/network, this timer
  /// guarantees we still emit end-of-candidates within
  /// `_trickleIceFallbackTimeoutMs` of the last candidate.
  ///
  /// Uses a single delayed timer instead of periodic polling for efficiency.
  /// Idempotent w.r.t. `_sendEndOfCandidatesAndCleanup` via the
  /// `_endOfCandidatesSent` flag.
  void _startTrickleIceTimer(String callId) {
    // If this is a new call, initialize the call ID and reset flags
    if (_currentTrickleCallId != callId) {
      _currentTrickleCallId = callId;
      _endOfCandidatesSent = false;
    }

    // If end-of-candidates has already been sent (e.g. via the gathering
    // state callback), do not re-arm the fallback timer.
    if (_endOfCandidatesSent) {
      return;
    }

    // Cancel existing timer and start a fresh one (resets on each candidate)
    _trickleIceTimer?.cancel();
    _trickleIceTimer = Timer(
      const Duration(milliseconds: _trickleIceFallbackTimeoutMs),
      () {
        if (!_endOfCandidatesSent && _currentTrickleCallId != null) {
          GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
            'Trickle ICE fallback timeout reached (${_trickleIceFallbackTimeoutMs}ms) - sending end of candidates',
          );
          _sendEndOfCandidatesAndCleanup(_currentTrickleCallId!);
        }
      },
    );
  }

  /// Stops and cleans up the trickle ICE timer
  void _stopTrickleIceTimer() {
    _trickleIceTimer?.cancel();
    _trickleIceTimer = null;
    _currentTrickleCallId = null;
    _endOfCandidatesSent = false;
  }

  /// Sends end of candidates signal and cleans up timer
  void _sendEndOfCandidatesAndCleanup(String callId) {
    if (!_endOfCandidatesSent) {
      CallTimingBenchmark.mark('ice_gathering_complete');
      _sendEndOfCandidates(callId);
      _endOfCandidatesSent = true;
      _stopTrickleIceTimer();
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
        'Peer :: End of candidates sent and timer cleaned up for call $callId',
      );
    }
  }

  /// Sends a trickle ICE candidate to the remote peer
  void _sendTrickleCandidate(RTCIceCandidate candidate, String callId) {
    try {
      // Ensure sdpMid and sdpMLineIndex are set correctly for audio m-line
      final candidateParams = CandidateParams(
        dialogParams: CandidateDialogParams(callID: callId),
        candidate: candidate.candidate,
        sdpMid: candidate.sdpMid ?? '0', // Default to '0' for audio m-line
        sdpMLineIndex:
            candidate.sdpMLineIndex ?? 0, // Default to 0 for audio m-line
      );

      final candidateMessage = CandidateMessage(
        id: const Uuid().v4(),
        jsonrpc: JsonRPCConstant.jsonrpc,
        method: SocketMethod.candidate,
        params: candidateParams,
      );

      final String jsonCandidateMessage = jsonEncode(candidateMessage);
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
        'Peer :: Sending trickle ICE candidate: ${candidate.candidate} (sdpMid: ${candidateParams.sdpMid}, sdpMLineIndex: ${candidateParams.sdpMLineIndex})',
      );
      _send(jsonCandidateMessage);
    } catch (e) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .e('Peer :: Error sending trickle ICE candidate: $e');
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpSendFailed,
        originalError: e,
        callId: callId,
      );
    }
  }

  /// Sends end of candidates signal to the remote peer
  void _sendEndOfCandidates(String callId) {
    try {
      final endOfCandidatesParams = EndOfCandidatesParams(
        dialogParams: EndOfCandidatesDialogParams(callID: callId),
      );

      final endOfCandidatesMessage = EndOfCandidatesMessage(
        id: const Uuid().v4(),
        jsonrpc: JsonRPCConstant.jsonrpc,
        method: SocketMethod.endOfCandidates,
        params: endOfCandidatesParams,
      );

      final String jsonEndOfCandidatesMessage =
          jsonEncode(endOfCandidatesMessage);
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .i('Peer :: Sending end of candidates signal');
      _send(jsonEndOfCandidatesMessage);
    } catch (e) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .e('Peer :: Error sending end of candidates: $e');
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpSendFailed,
        originalError: e,
        callId: callId,
      );
    }
  }

  /// Handles a remote ICE candidate received via trickle ICE
  void handleRemoteCandidate(
    String callId,
    String candidateStr,
    String sdpMid,
    int sdpMLineIndex,
  ) {
    try {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
        'Peer :: Handling remote candidate for call $callId: $candidateStr',
      );

      // Cache the remote candidate for call report ICE stats
      _callReportCollector?.cacheIceCandidate(
        candidate: candidateStr,
        sdpMid: sdpMid,
        sdpMLineIndex: sdpMLineIndex,
        isLocal: false,
      );

      // Find the session for this call
      final Session? session = _sessions[_selfId];

      if (session != null && session.peerConnection != null) {
        // Create RTCIceCandidate from the received candidate string
        final candidate = RTCIceCandidate(
          candidateStr,
          sdpMid,
          sdpMLineIndex,
        );

        // Add the candidate to the peer connection
        session.peerConnection!.addCandidate(candidate).then((_) {
          GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
              .i('Peer :: Successfully added remote candidate');
        }).catchError((error) {
          GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
              .e('Peer :: Error adding remote candidate: $error');
          _txClient.emitStructuredErrorCode(
            TelnyxErrorCodes.sdpSendFailed,
            originalError: error,
            callId: callId,
          );
        });
      } else {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).w(
          'Peer :: No session or peer connection available for call $callId',
        );
        // Store the candidate for later if session is not ready yet
        final Session? pendingSession = _sessions[_selfId];
        if (pendingSession != null) {
          pendingSession.remoteCandidates.add(
            RTCIceCandidate(
              candidateStr,
              sdpMid,
              sdpMLineIndex,
            ),
          );
          GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
              .i('Peer :: Stored remote candidate for later processing');
        }
      }
    } catch (e) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .e('Peer :: Error handling remote candidate: $e');
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpSendFailed,
        originalError: e,
        callId: callId,
      );
    }
  }

  /// Starts ICE renegotiation process when ICE connection fails.
  ///
  /// Legacy path, used only when the per-call recovery monitor is disabled.
  /// [sessionId] is the signaling session id sent in `updateMedia`; the local
  /// peer session is always keyed by this peer's own id.
  Future<void> startIceRenegotiation(String callId, String sessionId) async {
    try {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .i('Peer :: Starting ICE renegotiation for call: $callId');
      final session = _sessions[_selfId];
      if (session != null) {
        onCallStateChange?.call(session, CallState.renegotiation);
        final peerConnection = session.peerConnection;
        if (peerConnection == null) {
          GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
              .e('Peer :: No peer connection found for session: $_selfId');
          return;
        }
        // Wait for candidates gathered for this offer, not the original ones.
        _lastCandidateTime = null;

        // Create constraints with IceRestart flag to force ICE restart
        final constraints = {
          'mandatory': {'IceRestart': true},
          'optional': [],
        };

        // Create new offer with ICE restart enabled
        final offer = await peerConnection.createOffer(constraints);

        // Set the local description with the new local SDP
        await peerConnection.setLocalDescription(offer);

        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
          'Peer :: Created new offer with ICE restart, waiting for ICE candidates...',
        );

        // Set up callback for when negotiation is complete
        _setOnNegotiationComplete(() async {
          // Get the complete SDP with ICE candidates from the peer connection
          final localDescription = await peerConnection.getLocalDescription();
          if (localDescription != null && localDescription.sdp != null) {
            _sendUpdateMediaMessage(callId, sessionId, localDescription.sdp!);
          } else {
            GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
                .e('Peer :: No local description found with ICE candidates');
          }
        });

        // Start negotiation timer
        _startNegotiationTimer();
      } else {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
            .e('Peer :: No session found for ID: $_selfId');
      }
    } catch (e) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .e('Peer :: Error during ICE renegotiation: $e');
      // Report ICE-restart failures through the structured error API.
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.iceRestartFailed,
        originalError: e,
        callId: callId,
      );
    }
  }

  /// Sends the updateMedia modify message with the new SDP
  void _sendUpdateMediaMessage(String callId, String sessionId, String sdp) {
    try {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .i('Peer :: Sending updateMedia message for call: $callId');

      // Create dialog params with required callID field
      final dialogParams = DialogParams(
        callID: callId,
        customHeaders: {}, // Empty custom headers as required
      );

      final modifyMessage = ModifyMessage(
        id: const Uuid().v4(),
        jsonrpc: '2.0',
        method: 'telnyx_rtc.modify',
        params: ModifyParams(
          action: 'updateMedia',
          sessid: sessionId,
          dialogParams: dialogParams,
          sdp: sdp,
        ),
      );

      final jsonMessage = jsonEncode(modifyMessage.toJson());
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .i('Peer :: Sending modify message: $jsonMessage');

      _socket.send(jsonMessage);
    } catch (e) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .e('Peer :: Error sending updateMedia message: $e');
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpSendFailed,
        originalError: e,
        callId: callId,
      );
    }
  }

  /// Handles the updateMedia response from the server
  Future<void> handleUpdateMediaResponse(UpdateMediaResponse response) async {
    try {
      if (response.action != 'updateMedia') {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
            .w('Peer :: Unexpected action in response: ${response.action}');
        return;
      }

      if (response.sdp.isEmpty) {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
            .e('Peer :: No SDP in updateMedia response');
        return;
      }

      final callId = response.callID;
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .i('Peer :: Received updateMedia response for call: $callId');

      final session = _sessions[_selfId];
      if (session == null) {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
            .e('Peer :: No session found for ID: $_selfId');
        return;
      }

      // Set the remote description to complete renegotiation
      final remoteDescription = RTCSessionDescription(response.sdp, 'answer');
      await session.peerConnection?.setRemoteDescription(remoteDescription);

      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).i(
        'Peer :: ICE renegotiation completed successfully for call: $callId',
      );
    } catch (e) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog)
          .e('Peer :: Error handling updateMedia response: $e');
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpSetRemoteDescriptionFailed,
        originalError: e,
        callId: response.callID,
      );
    }
  }

  // Per-call recovery surface.

  /// Test seam: installs [peerConnection] as this peer's live session.
  @visibleForTesting
  void attachPeerConnectionForTest(RTCPeerConnection peerConnection) {
    _sessions[_selfId] = Session(sid: _selfId, pid: _selfId)
      ..peerConnection = peerConnection;
  }

  RTCPeerConnection? get _recoveryPeerConnection =>
      _sessions[_selfId]?.peerConnection;

  /// Current ICE connection state of the live peer connection, used by the
  /// call recovery monitor to judge disconnected delays at fire time.
  RTCIceConnectionState? get recoveryIceConnectionState =>
      _recoveryPeerConnection?.iceConnectionState;

  /// Current peer connection state of the live peer connection.
  RTCPeerConnectionState? get recoveryPeerConnectionState =>
      _recoveryPeerConnection?.connectionState;

  /// Creates an ICE-restart offer on the existing peer connection and returns
  /// the local SDP once gathering of the new candidates has finished.
  ///
  /// Does not change the call state: recovery keeps the call ACTIVE. Throws
  /// when the offer cannot be created.
  Future<String> createIceRestartOffer(String callId) async {
    final peerConnection = _recoveryPeerConnection;
    if (peerConnection == null) {
      throw StateError('No peer connection for ICE restart');
    }
    try {
      final offer = await peerConnection.createOffer({
        'mandatory': {'IceRestart': true},
        'optional': [],
      });
      await peerConnection.setLocalDescription(offer);
      await waitForIceRestartGathering(() => peerConnection.iceGatheringState);
      final local = await peerConnection.getLocalDescription();
      final sdp = local?.sdp;
      if (sdp == null || sdp.isEmpty) {
        throw StateError('ICE restart offer has no local SDP');
      }
      GlobalLogger().i('Peer :: ICE restart offer ready for call $callId');
      return sdp;
    } catch (e) {
      GlobalLogger().e('Peer :: ICE restart offer failed: $e');
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.iceRestartFailed,
        originalError: e,
        callId: callId,
      );
      rethrow;
    }
  }

  /// Applies the `updateMedia` answer for an ICE restart. Unlike
  /// [handleUpdateMediaResponse], failures are rethrown so recovery can fall
  /// back instead of verifying media against an answer that was never set.
  Future<void> applyIceRestartAnswer(String callId, String sdp) async {
    final peerConnection = _recoveryPeerConnection;
    if (peerConnection == null) {
      throw StateError('No peer connection for ICE restart answer');
    }
    try {
      await peerConnection.setRemoteDescription(
        RTCSessionDescription(sdp, 'answer'),
      );
      GlobalLogger().i('Peer :: ICE restart answer applied for call $callId');
    } catch (e) {
      GlobalLogger().e('Peer :: ICE restart answer failed: $e');
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpSetRemoteDescriptionFailed,
        originalError: e,
        callId: callId,
      );
      rethrow;
    }
  }

  /// Total inbound audio RTP packets read directly from `getStats()`, so
  /// media verification works whether or not call reports are enabled.
  Future<int?> inboundAudioPacketsReceived() async {
    final peerConnection = _recoveryPeerConnection;
    if (peerConnection == null) return null;
    return inboundAudioPacketsFromReports(await peerConnection.getStats());
  }

  /// Selected candidate pair from live `getStats()`, captured when recovery
  /// falls back to reattach so a failed direct VPN path can be retried over
  /// relay. Independent of call reports.
  Future<CandidateEvidence?> selectedCandidateEvidence(String callId) async {
    final peerConnection = _recoveryPeerConnection;
    if (peerConnection == null) return null;
    return selectedCandidateEvidenceFromReports(
      await peerConnection.getStats(),
      callId: callId,
    );
  }

  /// Records a sanitized recovery lifecycle event in the call report.
  void recordRecoveryEvent(String event) {
    _callReportLogCollector?.addLog(
      level: 'info',
      message: 'call_recovery_$event',
    );
  }

  /// Applies audio codec preferences to the peer connection's audio transceiver.
  /// This method must be called before creating an offer or answer to ensure the
  /// preferred codecs are negotiated in the correct order.
  ///
  /// [peerConnection] The RTCPeerConnection instance to apply preferences to
  /// [preferredCodecs] List of preferred audio codec maps in order of preference
  Future<void> applyAudioCodecPreferences(
    RTCPeerConnection peerConnection,
    List<Map<String, dynamic>>? preferredCodecs,
  ) async {
    if (preferredCodecs == null || preferredCodecs.isEmpty) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).d(
        'Peer :: ApplyPreferredCodec :: No codec preferences provided, using defaults',
      );
      return;
    }

    try {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).d(
        'Peer :: ApplyPreferredCodec :: Attempting to apply ${preferredCodecs.length} codec preferences',
      );

      // Use CodecUtils to find the audio transceiver
      final audioTransceiver =
          await CodecUtils.findAudioTransceiver(peerConnection);

      if (audioTransceiver == null) {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).w(
          'Peer :: ApplyPreferredCodec :: No audio transceiver found, cannot apply codec preferences',
        );
        return;
      }

      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).d(
        'Peer :: ApplyPreferredCodec :: Audio transceiver found, converting codec maps to capabilities',
      );

      // Convert codec maps to capabilities
      final codecCapabilities =
          CodecUtils.convertAudioCodecMapsToCapabilities(preferredCodecs);

      if (codecCapabilities.isEmpty) {
        GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).w(
          'Peer :: No valid codec capabilities created, using defaults',
        );
        return;
      }

      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).d(
        'Peer :: ApplyPreferredCodec :: Applying ${codecCapabilities.length} codec capabilities to transceiver',
      );

      // Apply codec preferences to transceiver
      await audioTransceiver.setCodecPreferences(codecCapabilities);

      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).d(
        'Peer :: Successfully applied codec preferences. Order: ${codecCapabilities.map((c) => c.mimeType).toList()}',
      );
    } catch (e) {
      GlobalLogger(onReport: _txClient.callReportV2Owner.consoleLog).e(
        'Peer :: Error applying codec preferences: $e',
      );
    }
  }
}

/// The warn-level line for an ICE connection state that interrupts media
/// (like native's "ICE connection disconnected" warning); null otherwise.
@visibleForTesting
String? peerIceWarning(RTCIceConnectionState state) => switch (state) {
      RTCIceConnectionState.RTCIceConnectionStateDisconnected =>
        'Peer :: ICE connection disconnected - media interrupted',
      RTCIceConnectionState.RTCIceConnectionStateFailed =>
        'Peer :: ICE connection failed',
      _ => null,
    };

/// Drops the oversized RTP parameter extras rather than failing the
/// submission; a record that is too large even without them is skipped
/// (the KMP bridge rejects call_media_changed payloads over 16 KiB).
@visibleForTesting
Map<String, Object?>? v2BoundedMediaSnapshot(Map<String, Object?> payload) {
  final int size;
  try {
    size = v2MediaSnapshotSize(payload);
  } on JsonUnsupportedObjectError {
    // A value that is not JSON-shaped never reaches the bridge, and it must
    // not cost the other groups of the same sample.
    return null;
  }
  if (size <= 16 * 1024) return payload;
  final extra = payload['extra'];
  if (extra is! Map) return null;
  final reduced = Map.of(extra)
    ..remove('send_parameters')
    ..remove('receive_parameters');
  final bounded = reduced.isEmpty
      ? ({...payload}..remove('extra'))
      : {...payload, 'extra': reduced};
  return v2MediaSnapshotSize(bounded) <= 16 * 1024 ? bounded : null;
}

/// The UTF-8 JSON size of one media snapshot payload.
int v2MediaSnapshotSize(Map<String, Object?> payload) =>
    utf8.encode(jsonEncode(payload)).length;
