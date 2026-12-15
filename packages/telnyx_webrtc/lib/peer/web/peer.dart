import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/config.dart';
import 'package:telnyx_webrtc/config/debug_output.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/model/tx_ice_server.dart';
import 'package:telnyx_webrtc/model/jsonrpc.dart';
import 'package:telnyx_webrtc/model/socket_method.dart';
import 'package:telnyx_webrtc/model/verto/receive/received_message_body.dart';
import 'package:telnyx_webrtc/model/verto/receive/update_media_response.dart';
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
import 'package:telnyx_webrtc/utils/string_utils.dart';
import 'package:telnyx_webrtc/utils/sdp_utils.dart';
import 'package:telnyx_webrtc/utils/stats/webrtc_stats_reporter.dart';
import 'package:telnyx_webrtc/utils/stats/call_report_collector.dart';
import 'package:telnyx_webrtc/utils/stats/call_report_log_collector.dart';
import 'package:telnyx_webrtc/utils/version_utils.dart';
import 'package:uuid/uuid.dart';
import 'package:telnyx_webrtc/model/audio_constraints.dart';
import 'package:telnyx_webrtc/utils/call_timing_benchmark.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error_factory.dart';
import 'package:telnyx_webrtc/model/errors/media_permission_recovery.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_warning_codes.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error_codes.dart';
import 'package:telnyx_webrtc/src/recovery/call_recovery_monitor.dart';
import 'package:telnyx_webrtc/src/recovery/ice_restart_support.dart';

/// Function signature for acquiring a local media stream, allowing tests to
/// inject a deterministic `getUserMedia` implementation (web parity, VSDK-417).
typedef GetUserMediaFn = Future<MediaStream> Function(
  Map<String, dynamic> constraints,
);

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

  final TxSocket _socket;
  final TelnyxClient _txClient;
  final bool _debug;
  final bool _forceRelayCandidate;
  final bool _useTrickleIce;
  final AudioConstraints? _audioConstraints;
  final bool _initialMuteState;
  final List<TxIceServer> _iceServerList;

  /// Random numeric ID for this peer (like the mobile version).
  final String _selfId = randomNumeric(6);

  /// Add negotiation timer fields
  Timer? _negotiationTimer;
  DateTime? _lastCandidateTime;
  static const int _negotiationTimeout =
      1000; // 1000ms timeout for negotiation -- Longer on Web
  Function()? _onNegotiationComplete;

  // Add trickle ICE end-of-candidates timer fields.
  // This is a SAFETY-NET fallback timer only — the primary end-of-candidates
  // signal is `RTCIceGatheringStateComplete` (handled in `onIceGatheringState`).
  // See VSUP-279 / GH #297 for context on the 500ms -> 5s fallback change.
  Timer? _trickleIceTimer;
  static const int _trickleIceFallbackTimeoutMs =
      5000; // 5s fallback after the last candidate
  String? _currentTrickleCallId;
  bool _endOfCandidatesSent = false;

  /// Sessions by session-id.
  final Map<String, Session> _sessions = {};

  /// Current active session
  Session? currentSession;

  /// Local and remote streams.
  MediaStream? _localStream;
  final List<MediaStream> _remoteStreams = <MediaStream>[];

  /// Track previous ICE connection state for renegotiation logic
  RTCIceConnectionState? _previousIceConnectionState;

  /// Optional stats reporter (for debug).
  WebRTCStatsReporter? _statsManager;

  /// Call report collector for post-call reporting; null when call reports
  /// are disabled (`Config.enableCallReports: false`).
  CallReportCollector? _callReportCollector;

  /// Whether the latest call diagnostics justify relay-only recovery.
  bool get shouldForceRelayForRecovery =>
      _callReportCollector?.shouldForceRelayCandidateForRecovery() ?? false;
  CallReportLogCollector? _callReportLogCollector;

  /// Cached [ClientSummary] built at call start so [postCallReport] can
  /// include it in the final [CallSummary] without needing the original
  /// [Config] reference.
  ClientSummary? _clientSummary;
  String? _callReportTelnyxSessionId;
  String? _callReportTelnyxLegId;

  /// Renderers for Web
  final RTCVideoRenderer _localRenderer = RTCVideoRenderer();
  final RTCVideoRenderer _remoteRenderer = RTCVideoRenderer();

  /// Called when the signaling state of the peer changes.
  Function(SignalingState state)? onSignalingStateChange;

  /// Called when the call state changes for a given session.
  Function(Session session, CallState state)? onCallStateChange;

  /// Called when the local media stream becomes available.
  Function(MediaStream stream)? onLocalStream;

  /// Called when a remote media stream is added to a session.
  Function(Session session, MediaStream stream)? onAddRemoteStream;

  /// Called when a remote media stream is removed from a session.
  Function(Session session, MediaStream stream)? onRemoveRemoteStream;

  /// Called when the set of active peers is updated.
  Function(dynamic event)? onPeersUpdate;

  /// Called when a data channel message is received for a session.
  Function(Session session, RTCDataChannel dc, RTCDataChannelMessage data)?
      onDataChannelMessage;

  /// Called when a data channel is opened for a session.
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
    GlobalLogger().i(
      'Web Peer :: Using ICE servers (${servers.length}): ${servers.map((s) => s.urls.first).join(', ')}',
    );
    return {
      'iceServers': servers.map((server) => server.toWebRTCMap()).toList(),
    };
  }

  /// Builds the ICE configuration based on the forceRelayCandidate setting
  Map<String, dynamic> _buildIceConfiguration() {
    final config = Map<String, dynamic>.from(_iceServers);

    if (_forceRelayCandidate) {
      // When forceRelayCandidate is enabled, only use TURN relay candidates
      config['iceTransportPolicy'] = 'relay';
      GlobalLogger().i(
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

  /// Closes all peer connections, local streams, and the socket connection.
  Future<void> close() async {
    await _cleanSessions();
    _socket.close();
  }

  /// Closes the current session (based on _selfId).
  void closeSession() {
    final session = _sessions[_selfId];
    if (session != null) {
      GlobalLogger().d('Session end success');
      _closeSession(session);
    } else {
      GlobalLogger().d('Session end failed');
    }
  }

  /// Mutes or unmutes the microphone.
  void muteUnmuteMic() {
    if (_localStream != null) {
      final audioTracks = _localStream!.getAudioTracks();
      if (audioTracks.isNotEmpty) {
        final bool enabled = audioTracks[0].enabled;
        audioTracks[0].enabled = !enabled;
      } else {
        GlobalLogger()
            .w('Peer :: No audio tracks available :: Unable to Mute / Unmute');
      }
    } else {
      GlobalLogger().d('Peer :: No local stream :: Unable to Mute / Unmute');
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
        GlobalLogger().d('Peer :: Microphone mute state set to: $muted');
      } else {
        GlobalLogger()
            .w('Peer :: No audio tracks available :: Unable to set mute state');
      }
    } else {
      GlobalLogger().d('Peer :: No local stream :: Unable to set mute state');
    }
  }

  /// Enables or disables the speakerphone.
  /// [enable] True to enable speakerphone, false to disable.
  void enableSpeakerPhone(bool enable) {
    if (kIsWeb) {
      // On web, .enableSpeakerphone(...) is still available on recent flutter_webrtc
      GlobalLogger().d('Peer :: Speaker Enabled :: $enable');
      if (_localStream != null) {
        final audioTracks = _localStream!.getAudioTracks();
        if (audioTracks.isNotEmpty) {
          audioTracks[0].enableSpeakerphone(enable);
        } else {
          GlobalLogger().w(
            'Peer :: No audio tracks available :: Unable to toggle speaker mode',
          );
        }
      }
      return;
    }

    if (_localStream != null) {
      final audioTracks = _localStream!.getAudioTracks();
      if (audioTracks.isNotEmpty) {
        audioTracks[0].enableSpeakerphone(enable);
        GlobalLogger().d('Peer :: Speaker Enabled :: $enable');
      } else {
        GlobalLogger().w(
          'Peer :: No audio tracks available :: Unable to toggle speaker mode',
        );
      }
    } else {
      GlobalLogger().d(
        'Peer :: No local stream :: Unable to toggle speaker mode',
      );
    }
  }

  /// Initiates a new call.
  ///
  /// [callerName] The name of the caller.
  /// [callerNumber] The number of the caller.
  /// [destinationNumber] The number to call.
  /// [clientState] The client state information.
  /// [callId] The unique ID for this call.
  /// [telnyxSessionId] The Telnyx session ID.
  /// [customHeaders] Custom headers to include in the invite.
  /// [preferredCodecs] Optional list of preferred audio codecs.
  Future<void> invite(
    String callerName,
    String callerNumber,
    String destinationNumber,
    String clientState,
    String callId,
    String telnyxSessionId,
    Map<String, String> customHeaders, {
    List<Map<String, dynamic>>? preferredCodecs,
  }) async {
    final sessionId = _selfId;
    final session = await _createSession(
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

    // Indicate a new outbound call is created
    onCallStateChange?.call(session, CallState.newCall);
  }

  Future<void> _createOffer(
    Session session,
    String media,
    String callerName,
    String callerNumber,
    String destinationNumber,
    String clientState,
    String callId,
    String telnyxSessionId,
    Map<String, String> customHeaders,
    List<Map<String, dynamic>>? preferredCodecs,
  ) async {
    try {
      // For trickle ICE, set up immediate candidate sending first
      if (_useTrickleIce) {
        session.peerConnection?.onIceCandidate = (candidate) async {
          if (candidate.candidate != null) {
            // Cache the candidate for call report ICE stats
            _callReportCollector?.cacheIceCandidate(
              candidate: candidate.candidate!,
              sdpMid: candidate.sdpMid,
              sdpMLineIndex: candidate.sdpMLineIndex,
              isLocal: true,
            );

            GlobalLogger().i(
              'Trickle ICE: Sending candidate immediately: ${candidate.candidate}',
            );
            _sendCandidate(callId, candidate);

            // Reset the trickle ICE timer when a candidate is generated
            _startTrickleIceTimer(callId);
          } else {
            GlobalLogger().i(
              'Trickle ICE: Sending end of candidates (natural completion)',
            );
            _sendEndOfCandidatesAndCleanup(callId);
          }
        };
      }

      // Apply codec preferences before creating offer
      if (preferredCodecs != null && preferredCodecs.isNotEmpty) {
        await applyAudioCodecPreferences(
          session.peerConnection!,
          preferredCodecs,
        );
      }

      // Add any remote candidates that arrived early
      if (session.remoteCandidates.isNotEmpty) {
        for (var candidate in session.remoteCandidates) {
          if (candidate.candidate != null) {
            GlobalLogger().i('adding remote candidate: $candidate');
            await session.peerConnection?.addCandidate(candidate);
          }
        }
        session.remoteCandidates.clear();
      }

      String? sdpUsed = '';

      if (_useTrickleIce) {
        // For trickle ICE, create offer without waiting for ICE gathering
        final description = await session.peerConnection!.createOffer(
          _dcConstraints,
        );
        CallTimingBenchmark.mark('offer_created');

        // For trickle ICE, add trickle support to SDP before setting local description
        final modifiedSdp =
            SdpUtils.addTrickleIceCapability(description.sdp!, _useTrickleIce);
        final modifiedDescription =
            RTCSessionDescription(modifiedSdp, description.type!);

        // Set local description but don't wait for candidates
        await session.peerConnection!.setLocalDescription(modifiedDescription);
        CallTimingBenchmark.mark('local_offer_sdp_set');

        // Get the SDP immediately from the original description (before candidate gathering)
        sdpUsed = modifiedSdp;
      } else {
        // Traditional ICE gathering
        final description = await session.peerConnection!.createOffer(
          _dcConstraints,
        );
        CallTimingBenchmark.mark('offer_created');
        await session.peerConnection!.setLocalDescription(description);
        CallTimingBenchmark.mark('local_offer_sdp_set');
      }

      // Send INVITE immediately for trickle ICE, or after delay for regular ICE
      Future<void> sendInvite() async {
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
        );

        final inviteParams = InviteParams(
          dialogParams: dialogParams,
          sdp: sdpUsed,
          sessid: session.sid,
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
        _send(jsonInviteMessage);
      }

      if (_useTrickleIce) {
        // Send INVITE immediately for trickle ICE
        await sendInvite();
        CallTimingBenchmark.mark('invite_sent');
      } else {
        // Traditional ICE gathering - use negotiation timer
        _lastCandidateTime = DateTime.now();
        _setOnNegotiationComplete(() async {
          CallTimingBenchmark.mark('ice_gathering_complete');
          // Re-fetch SDP after candidates have been gathered
          final localDesc = await session.peerConnection?.getLocalDescription();
          if (localDesc != null) {
            sdpUsed = localDesc.sdp;
          }
          await sendInvite();
          CallTimingBenchmark.mark('invite_sent');
        });
      }
    } catch (e) {
      GlobalLogger().e('Peer :: _createOffer error: $e');
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpCreateOfferFailed,
        originalError: e,
        callId: callId,
      );
    }
  }

  /// Called if you receive an "answer" sdp from the server
  /// (e.g., bridging a call scenario).
  /// [sdp] The SDP string of the remote description.
  void remoteSessionReceived(String sdp) async {
    CallTimingBenchmark.start(isOutbound: true);

    // Extract and cache remote ICE candidates from the SDP
    _callReportCollector?.cacheIceCandidatesFromSdp(sdp, isLocal: false);

    final session = _sessions[_selfId];
    if (session != null) {
      try {
        await session.peerConnection?.setRemoteDescription(
          RTCSessionDescription(sdp, 'answer'),
        );
      } catch (e) {
        GlobalLogger().e(
          'Web Peer :: setRemoteDescription failed in remoteSessionReceived: $e',
        );
        // Note: we can't reliably resolve the callId here because
        // Call.peerConnection is typed against the mobile Peer class on VM;
        // emit without callId so the session-scoped listeners still see it.
        _txClient.emitStructuredErrorCode(
          TelnyxErrorCodes.sdpSetRemoteDescriptionFailed,
          originalError: e,
        );
        rethrow;
      }
      CallTimingBenchmark.mark('remote_answer_sdp_set');

      // Process any queued candidates after setting remote SDP
      if (session.remoteCandidates.isNotEmpty) {
        GlobalLogger().i(
          'Web Peer :: Processing queued remote candidates after remote SDP',
        );
        for (var candidate in session.remoteCandidates) {
          if (candidate.candidate != null) {
            GlobalLogger().i(
              'Web Peer :: Adding queued candidate: ${candidate.candidate}',
            );
            await session.peerConnection?.addCandidate(candidate);
          }
        }
        session.remoteCandidates.clear();
        GlobalLogger()
            .i('Web Peer :: Cleared queued candidates after processing');
      }

      onCallStateChange?.call(session, CallState.active);
    }
  }

  /// Accepts an incoming call.
  ///
  /// [callerName] The name of the caller.
  /// [callerNumber] The number of the caller.
  /// [destinationNumber] The destination number (usually the current user's number).
  /// [clientState] The client state information.
  /// [callId] The unique ID for this call.
  /// [invite] The incoming invite parameters containing the SDP offer.
  /// [customHeaders] Custom headers to include in the answer.
  /// [isAttach] Whether this is an attach call.
  /// [answeredDeviceToken] Optional device token for push notification identification.
  Future<void> accept(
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
    final sessionId = _selfId;
    final session = await _createSession(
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

    // Set the remote SDP from the inbound INVITE
    try {
      await session.peerConnection?.setRemoteDescription(
        RTCSessionDescription(invite.sdp, 'offer'),
      );
    } catch (e) {
      GlobalLogger().e(
        'Web Peer :: setRemoteDescription failed in accept(): $e',
      );
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpSetRemoteDescriptionFailed,
        originalError: e,
        callId: callId,
      );
      rethrow;
    }
    CallTimingBenchmark.mark('remote_sdp_set');

    // Process any queued candidates after setting remote SDP
    if (session.remoteCandidates.isNotEmpty) {
      GlobalLogger().i(
        'Web Peer :: Processing queued remote candidates after setting remote SDP in accept',
      );
      for (var candidate in session.remoteCandidates) {
        if (candidate.candidate != null) {
          GlobalLogger()
              .i('Web Peer :: Adding queued candidate: ${candidate.candidate}');
          await session.peerConnection?.addCandidate(candidate);
        }
      }
      session.remoteCandidates.clear();
      GlobalLogger().i(
        'Web Peer :: Cleared queued candidates after processing in accept',
      );
    }

    // Create and send the Answer (or Attach)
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
      // ICE candidate callback
      if (_useTrickleIce) {
        // For trickle ICE, send candidates immediately
        session.peerConnection?.onIceCandidate = (candidate) async {
          GlobalLogger().i(
            'Trickle ICE :: onIceCandidate in _createAnswer: ${candidate.candidate}',
          );
          if (candidate.candidate != null) {
            // Cache the candidate for call report ICE stats
            _callReportCollector?.cacheIceCandidate(
              candidate: candidate.candidate!,
              sdpMid: candidate.sdpMid,
              sdpMLineIndex: candidate.sdpMLineIndex,
              isLocal: true,
            );

            GlobalLogger().i(
              'Trickle ICE: Sending candidate immediately: ${candidate.candidate}',
            );
            CallTimingBenchmark.markFirstCandidate();
            _sendCandidate(callId, candidate);

            // (Re)arm the trickle ICE FALLBACK timer. The primary signal is
            // `RTCIceGatheringStateComplete`; this is only a safety net for
            // platforms/networks where that callback never fires (VSUP-279).
            _startTrickleIceTimer(callId);
          } else {
            GlobalLogger().i(
              'Trickle ICE: Sending end of candidates (natural completion)',
            );
            _sendEndOfCandidatesAndCleanup(callId);
          }
        };
      } else {
        // Original ICE candidate callback for non-trickle ICE
        session.peerConnection?.onIceCandidate = (candidate) async {
          GlobalLogger().i(
            'Web Peer :: onIceCandidate in _createAnswer received: ${candidate.candidate}',
          );
          if (candidate.candidate != null) {
            // Cache the candidate for call report ICE stats
            _callReportCollector?.cacheIceCandidate(
              candidate: candidate.candidate!,
              sdpMid: candidate.sdpMid,
              sdpMLineIndex: candidate.sdpMLineIndex,
              isLocal: true,
            );

            final candidateString = candidate.candidate.toString();
            final isValidCandidate =
                candidateString.contains('stun.telnyx.com') ||
                    candidateString.contains('turn.telnyx.com');

            if (isValidCandidate) {
              GlobalLogger().i(
                'Web Peer :: Valid ICE candidate: $candidateString',
              );
              // Only add valid candidates and reset timer
              await session.peerConnection?.addCandidate(candidate);
              _lastCandidateTime = DateTime.now();
            } else {
              GlobalLogger().i(
                'Web Peer :: Ignoring non-STUN/TURN candidate: $candidateString',
              );
            }
          } else {
            GlobalLogger().i('Web Peer :: onIceCandidate: complete');
          }
        };
      }

      // Handle answer creation based on trickle ICE mode
      if (_useTrickleIce) {
        // For trickle ICE, create answer without waiting for ICE gathering
        final description = await session.peerConnection!.createAnswer(
          _dcConstraints,
        );
        CallTimingBenchmark.mark('local_answer_created');

        // For trickle ICE, add trickle support to SDP before setting local description
        final modifiedSdp =
            SdpUtils.addTrickleIceCapability(description.sdp!, _useTrickleIce);
        final modifiedDescription =
            RTCSessionDescription(modifiedSdp, description.type!);

        // Set local description but don't wait for candidates
        await session.peerConnection!.setLocalDescription(modifiedDescription);
        CallTimingBenchmark.mark('local_sdp_set');

        // For trickle ICE, send answer immediately
        await _sendAnswerMessage(
          session,
          callId,
          callerNumber,
          destinationNumber,
          clientState,
          customHeaders,
          isAttach,
          modifiedSdp, // Pass the SDP directly to avoid getting it later
          answeredDeviceToken,
        );
        CallTimingBenchmark.mark('answer_sent');
      } else {
        // Traditional ICE gathering
        final description = await session.peerConnection!.createAnswer(
          _dcConstraints,
        );
        await session.peerConnection!.setLocalDescription(description);

        // For regular ICE, start candidate gathering and wait for negotiation to complete
        _lastCandidateTime = DateTime.now();
        _setOnNegotiationComplete(() async {
          await _sendAnswerMessage(
            session,
            callId,
            callerNumber,
            destinationNumber,
            clientState,
            customHeaders,
            isAttach,
            null, // No pre-generated SDP for traditional ICE
            answeredDeviceToken,
          );
        });
      }
    } catch (e) {
      GlobalLogger().e('Peer :: _createAnswer error: $e');
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpCreateAnswerFailed,
        originalError: e,
        callId: callId,
      );
    }
  }

  /// Sends the answer message
  Future<void> _sendAnswerMessage(
    Session session,
    String callId,
    String callerNumber,
    String destinationNumber,
    String clientState,
    Map<String, String> customHeaders,
    bool isAttach, [
    String? preGeneratedSdp,
    String? answeredDeviceToken,
  ]) async {
    String? sdpUsed = '';

    // Use pre-generated SDP for trickle ICE, otherwise get from peer connection
    if (preGeneratedSdp != null) {
      sdpUsed = preGeneratedSdp;
    } else {
      final localDesc = await session.peerConnection?.getLocalDescription();
      if (localDesc != null) {
        sdpUsed = localDesc.sdp;
      }
    }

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
  }

  /// Creates a local media stream (audio only for web).
  ///
  /// [media] The type of media to create (currently ignored, defaults to audio).
  /// Returns a [Future] that completes with the [MediaStream].
  Future<MediaStream> createStream(
    String media, {
    bool isAnswer = false,
    String? callId,
  }) async {
    GlobalLogger().i('Peer :: Creating stream');
    final Map<String, dynamic> mediaConstraints = {
      'audio': (_audioConstraints ?? AudioConstraints.enabled()).toMap(),
      'video': false,
    };
    final getUserMedia =
        getUserMediaOverride ?? navigator.mediaDevices.getUserMedia;
    try {
      final MediaStream stream = await getUserMedia(mediaConstraints);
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

  /// Handles a `getUserMedia` failure with structured error classification and,
  /// for enabled inbound-answer paths, the media-permission recovery flow
  /// (VSDK-417). Mirrors the native [Peer] implementation for web parity.
  Future<MediaStream> _handleGetUserMediaFailure({
    required Object error,
    required GetUserMediaFn getUserMedia,
    required Map<String, dynamic> mediaConstraints,
    required bool isAnswer,
    required String callId,
  }) async {
    final int errorCode = classifyMediaErrorCode(error);
    final recovery = _txClient.mediaPermissionsRecovery;

    if (recovery != null && recovery.enabled && isAnswer) {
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
      _txClient.emitTelnyxMediaRecoveryError(flow.toEvent());

      final result = await flow.result;
      flow.dispose();

      switch (result) {
        case MediaRecoveryResult.resumed:
          try {
            final MediaStream stream = await getUserMedia(mediaConstraints);
            onLocalStream?.call(stream);
            recovery.onSuccess?.call();
            return stream;
          } catch (retryError) {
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

    _txClient.emitStructuredErrorCode(
      errorCode,
      originalError: error,
      callId: callId,
    );
    throw error;
  }

  /// Initializes the local and remote video renderers.
  Future<void> initRenderers() async {
    await _localRenderer.initialize();
    await _remoteRenderer.initialize();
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
    GlobalLogger().i(
      'Web Peer :: _createSession => sid=$sessionId, callId=$callId',
    );

    final newSession = session ?? Session(sid: sessionId, pid: peerId);
    currentSession = newSession;

    late RTCPeerConnection pc;

    // Parallelize media stream and peer connection creation for faster setup
    if (media != 'data') {
      // Run both operations in parallel since they are independent
      final results = await Future.wait([
        createStream(
          media,
          isAnswer: direction == 'inbound',
          callId: callId,
        ),
        createPeerConnection(
          {
            ..._buildIceConfiguration(),
            ...{'sdpSemantics': sdpSemantics},
          },
          _dcConstraints,
        ),
      ]);

      _localStream = results[0] as MediaStream;
      CallTimingBenchmark.mark('media_stream_acquired');

      pc = results[1] as RTCPeerConnection;
      CallTimingBenchmark.mark('peer_connection_created');

      // Apply initial mute state if requested
      if (_initialMuteState && _localStream != null) {
        final audioTracks = _localStream!.getAudioTracks();
        if (audioTracks.isNotEmpty) {
          audioTracks[0].enabled = false;
          GlobalLogger()
              .d('Peer :: Applied initial mute state on stream creation');
        }
      }

      // Set up local renderer (web-only)
      await initRenderers();
      _localRenderer.srcObject = _localStream;
    } else {
      // Data-only mode: just create peer connection
      pc = await createPeerConnection(
        {
          ..._buildIceConfiguration(),
          ...{'sdpSemantics': sdpSemantics},
        },
        _dcConstraints,
      );
      CallTimingBenchmark.mark('peer_connection_created');
    }

    // If we want the same plan-b/unified-plan logic as mobile:
    if (media != 'data') {
      switch (sdpSemantics) {
        case 'plan-b':
          // Plan B
          pc.onAddStream = (MediaStream stream) {
            GlobalLogger().i('Peer :: onAddStream => plan-b');
            onAddRemoteStream?.call(newSession, stream);
            _remoteStreams.add(stream);
            _remoteRenderer.srcObject = stream;
          };
          await pc.addStream(_localStream!);
          break;

        case 'unified-plan':
        default:
          // Unified Plan
          pc.onTrack = (event) {
            GlobalLogger().i(
              'Peer :: onTrack => kind=${event.track.kind}, streams=${event.streams.length}',
            );
            if (event.streams.isNotEmpty) {
              onAddRemoteStream?.call(newSession, event.streams[0]);
              _remoteStreams.add(event.streams[0]);
              _remoteRenderer.srcObject = event.streams[0];
            }
          };
          _localStream!.getTracks().forEach((track) {
            pc.addTrack(track, _localStream!);
          });
          break;
      }
    }

    // ICE callbacks - this will be overridden in _createOffer/_createAnswer for trickle ICE
    pc
      ..onIceCandidate = (candidate) async {
        GlobalLogger().i(
          'Web Peer :: onIceCandidate in _createSession received: ${candidate.candidate}',
        );
        if (candidate.candidate != null) {
          // Cache the candidate for call report ICE stats
          _callReportCollector?.cacheIceCandidate(
            candidate: candidate.candidate!,
            sdpMid: candidate.sdpMid,
            sdpMLineIndex: candidate.sdpMLineIndex,
            isLocal: true,
          );

          final candidateString = candidate.candidate.toString();
          final isValidCandidate =
              candidateString.contains('stun.telnyx.com') ||
                  candidateString.contains('turn.telnyx.com');

          if (isValidCandidate) {
            GlobalLogger().i(
              'Web Peer :: Valid ICE candidate: $candidateString',
            );
            // Add valid candidates
            await pc.addCandidate(candidate);
          } else {
            GlobalLogger().i(
              'Web Peer :: Ignoring non-STUN/TURN candidate: $candidateString',
            );
          }
        } else {
          GlobalLogger().i('Web Peer :: onIceCandidate: complete');
        }
      }
      ..onIceConnectionState = (state) {
        GlobalLogger().i('Peer :: ICE Connection State change :: $state');
        // Benchmark all ICE connection state transitions
        CallTimingBenchmark.mark('ice_state_${state.name}');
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

            // Restore speakerphone state after ICE connection is established
            // This is important for network reconnection scenarios where the call state should be preserved
            final bool shouldEnableSpeaker = currentCall?.speakerPhone ?? false;
            if (shouldEnableSpeaker) {
              Future.delayed(const Duration(milliseconds: 100), () {
                currentCall?.enableSpeakerPhone(true);
                GlobalLogger().i(
                  'Web Peer :: Restored speakerphone state: enabled',
                );
              });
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
            // Structured warning for lost ICE connectivity (VSDK-415 parity).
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
      }
      ..onConnectionState = (state) {
        GlobalLogger().i('Peer :: Peer Connection State change :: $state');
        CallTimingBenchmark.mark('peer_state_${state.name}');
        _txClient.calls[callId]?.recoveryMonitor
            ?.onPeerConnectionStateChanged(state);
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          final Call? currentCall = _txClient.calls[callId];
          currentCall?.callHandler.changeState(CallState.active);
          onCallStateChange?.call(newSession, CallState.active);
          CallTimingBenchmark.end();
        } else if (state ==
            RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          // Native/web parity (VSDK-415/416): structured warning + route to
          // the single recovery authority.
          _txClient.handlePeerConnectionFailed(callId);
        }
      }
      ..onSignalingState = (state) {
        GlobalLogger().i('Peer :: Signaling State change :: $state');
        // Log to call report
        _callReportLogCollector?.logSignalingStateChanged(
          callId: callId,
          state: state.name,
        );
      }
      ..onIceGatheringState = (state) {
        GlobalLogger().i('Peer :: ICE Gathering State change :: $state');
        // Primary trickle-ICE end-of-candidates signal.
        // The null-candidate callback (see onIceCandidate) and this gathering
        // state callback both route through `_sendEndOfCandidatesAndCleanup`,
        // which is idempotent via `_endOfCandidatesSent`. See VSUP-279 / GH #297
        // for the macOS relay-gather race that motivated this change.
        if (state == RTCIceGatheringState.RTCIceGatheringStateComplete &&
            _useTrickleIce) {
          _sendEndOfCandidatesAndCleanup(callId);
        }
        // Log to call report
        _callReportLogCollector?.logIceGatheringStateChanged(
          callId: callId,
          state: state.name,
        );
      }
      ..onRemoveStream = (stream) {
        GlobalLogger().i('Peer :: onRemoveStream => ${stream.id}');
        onRemoveRemoteStream?.call(newSession, stream);
        _remoteStreams.removeWhere((it) => it.id == stream.id);
      }
      ..onDataChannel = (channel) {
        _addDataChannel(newSession, channel);
      };

    newSession.peerConnection = pc;

    // Start stats asynchronously (non-blocking) to avoid delaying call setup
    unawaited(
      startStats(
        callId,
        peerId,
        pc,
        onCallQualityChange: onCallQualityChange,
        direction: direction,
        destinationNumber: destinationNumber,
        callerNumber: callerNumber,
      ),
    );

    return newSession;
  }

  void _addDataChannel(Session session, RTCDataChannel channel) {
    channel
      ..onDataChannelState = (state) {
        GlobalLogger().i('Peer :: DataChannel State => $state');
      }
      ..onMessage = (RTCDataChannelMessage data) {
        onDataChannelMessage?.call(session, channel, data);
      };
    session.dc = channel;
    onDataChannel?.call(session, channel);
  }

  /// Call report configuration options (set from Config)
  CallReportOptions _callReportOptions = const CallReportOptions();
  String _callReportLogLevel = 'debug';
  int _callReportMaxLogEntries = 1000;

  /// Set call report configuration from Config.
  ///
  /// When [enableCallReports] is false no [CallReportCollector] is created,
  /// so no call report (intermediate segment or final upload) is sent.
  void setCallReportConfig({
    int callReportInterval = 5000,
    String callReportLogLevel = 'debug',
    int callReportMaxLogEntries = 1000,
    bool enableCallReports = true,
    int callReportFlushInterval = 180000,
    DebugOutput debugOutput = DebugOutput.socket,
  }) {
    _callReportOptions = CallReportOptions(
      intervalMs: callReportInterval,
      enabled: enableCallReports,
      flushIntervalMs: callReportFlushInterval,
      outputMode: debugOutput,
    );
    _callReportLogLevel = callReportLogLevel;
    _callReportMaxLogEntries = callReportMaxLogEntries;
  }

  /// Test seam: the options the next call report collector is built with.
  @visibleForTesting
  CallReportOptions get callReportOptionsForTest => _callReportOptions;

  /// Test seam: the active call report collector, null when disabled.
  @visibleForTesting
  CallReportCollector? get callReportCollectorForTest => _callReportCollector;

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

  /// Starts collecting WebRTC statistics for the given call and peer
  /// connection, reporting call quality updates via [onCallQualityChange].
  Future<bool> startStats(
    String callId,
    String peerId,
    RTCPeerConnection pc, {
    CallQualityCallback? onCallQualityChange,
    String? direction,
    String? destinationNumber,
    String? callerNumber,
  }) async {
    // Create log collector (its entries only ever ship inside a call report)
    _callReportLogCollector = _callReportOptions.enabled
        ? CallReportLogCollector(
            maxEntries: _callReportMaxLogEntries,
            logLevel: _callReportLogLevel,
          )
        : null;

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

    // Call report collector (for post-call reporting), unless disabled via
    // Config.enableCallReports.
    final callReportCollector = _callReportOptions.enabled
        ? CallReportCollector(
            options: _callReportOptions,
            logCollector: _callReportLogCollector,
          )
        : null;
    _callReportCollector = callReportCollector;
    if (callReportCollector == null) {
      GlobalLogger().d(
        'Peer :: Call reports disabled; CallReportCollector not started for $callId',
      );
    } else {
      callReportCollector.start(pc);
      GlobalLogger().d('Peer :: CallReportCollector started for $callId');
    }

    final callReportId = _txClient.callReportId;
    final host = _txClient.socketHost;
    if (callReportCollector != null && callReportId != null && host != null) {
      callReportCollector.storeUploadConfig(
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

    // Only start WebRTC stats reporter if debug mode is enabled
    if (!_debug) {
      GlobalLogger().d(
        'Peer :: Stats manager will NOT start; debug mode not enabled.',
      );
      return true; // Call report collection (if enabled) started
    }
    _statsManager = WebRTCStatsReporter(
      _socket,
      pc,
      callId,
      peerId,
      _txClient.isDebug(),
      onCallQualityChange: onCallQualityChange,
    );
    await _statsManager?.startStatsReporting();
    GlobalLogger().d('Peer :: Stats Manager started for callId=$callId');
    return true;
  }

  /// Stops WebRTC statistics reporting for the given call ID.
  /// Awaits final stats collection to ensure no data is lost.
  /// [callId] The ID of the call for which to stop stats.
  Future<void> stopStats(String callId) async {
    // Stop call report collector (if enabled) - await to capture final stats
    final callReportCollector = _callReportCollector;
    if (callReportCollector != null) {
      await callReportCollector.stop();
      GlobalLogger().i('Peer :: CallReportCollector stopped for $callId');
    }

    // Stop WebRTC stats reporter if it was started
    if (_debug) {
      _statsManager?.stopStatsReporting();
      GlobalLogger().i('Peer :: Stats Manager stopped for $callId');
    }
  }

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
    final callReportCollector = _callReportCollector;
    if (callReportCollector == null) {
      GlobalLogger().d(
        'Peer :: No call report collector to post '
        '(enableCallReports: ${_callReportOptions.enabled})',
      );
      return;
    }

    final callReportId = _txClient.callReportId;
    final host = _txClient.socketHost;

    if (callReportId == null) {
      GlobalLogger()
          .d('Peer :: Cannot post call report: callReportId not available');
      return;
    }

    if (host == null) {
      GlobalLogger()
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
    callReportCollector.storeUploadConfig(
      callReportId: callReportId,
      host: host,
      summary: summary,
      voiceSdkId: _txClient.voiceSdkId,
    );

    await callReportCollector.postReport(
      summary: summary,
      callReportId: callReportId,
      host: host,
      voiceSdkId: _txClient.voiceSdkId,
    );
  }

  Future<void> _cleanSessions() async {
    if (_localStream != null) {
      for (var track in _localStream!.getTracks()) {
        await track.stop();
      }
      await _localStream!.dispose();
      _localStream = null;
    }
    _sessions
      ..forEach((key, sess) async {
        await sess.peerConnection?.close();
        await sess.peerConnection?.dispose();
        await sess.dc?.close();
      })
      ..clear();
    _statsManager?.stopStatsReporting();
  }

  Future<void> _closeSession(Session session) async {
    // Stop local stream
    if (_localStream != null) {
      for (var track in _localStream!.getTracks()) {
        await track.stop();
      }
      await _localStream!.dispose();
      _localStream = null;
    }
    // Stop stats
    unawaited(stopStats(session.sid));
    // Close peer connection
    if (session.peerConnection != null) {
      await session.peerConnection?.close();
      await session.peerConnection?.dispose();
    }
    // Close data channel
    await session.dc?.close();

    // Clean up trickle ICE timer when session is closed
    _stopTrickleIceTimer();
  }

  void _send(dynamic event) {
    _socket.send(event);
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
        GlobalLogger().d(
          'Time since last candidate: ${timeSinceLastCandidate}ms',
        );

        if (timeSinceLastCandidate >= _negotiationTimeout) {
          GlobalLogger().d('Negotiation timeout reached');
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
          GlobalLogger().i(
            'Web Peer :: Trickle ICE fallback timeout reached (${_trickleIceFallbackTimeoutMs}ms) - sending end of candidates',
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
      GlobalLogger().i(
        'Web Peer :: End of candidates sent and timer cleaned up for call $callId',
      );
    }
  }

  /// Sends an ICE candidate via WebSocket
  void _sendCandidate(String callId, RTCIceCandidate candidate) {
    try {
      final candidateParams = CandidateParams(
        dialogParams: CandidateDialogParams(callID: callId),
        candidate: candidate.candidate,
        sdpMid: candidate.sdpMid ?? '0',
        sdpMLineIndex: candidate.sdpMLineIndex ?? 0,
      );

      final candidateMessage = CandidateMessage(
        id: const Uuid().v4(),
        jsonrpc: JsonRPCConstant.jsonrpc,
        method: SocketMethod.candidate,
        params: candidateParams,
      );

      final String jsonCandidateMessage = jsonEncode(candidateMessage);
      GlobalLogger().i(
        'Web Peer :: Sending trickle ICE candidate: ${candidate.candidate}',
      );
      _send(jsonCandidateMessage);
    } catch (e) {
      GlobalLogger().e('Web Peer :: Error sending trickle ICE candidate: $e');
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpSendFailed,
        originalError: e,
        callId: callId,
      );
    }
  }

  /// Sends end of candidates signal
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
      GlobalLogger().i('Web Peer :: Sending end of candidates signal');
      _send(jsonEndOfCandidatesMessage);
    } catch (e) {
      GlobalLogger().e('Web Peer :: Error sending end of candidates: $e');
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpSendFailed,
        originalError: e,
        callId: callId,
      );
    }
  }

  /// Handles remote ICE candidates received via WebSocket
  void handleRemoteCandidate(
    String callId,
    String candidateStr,
    String? sdpMid,
    int? sdpMLineIndex,
  ) async {
    // Cache the remote candidate for call report ICE stats
    _callReportCollector?.cacheIceCandidate(
      candidate: candidateStr,
      sdpMid: sdpMid,
      sdpMLineIndex: sdpMLineIndex,
      isLocal: false,
    );

    final session = _sessions[_selfId];
    if (session?.peerConnection != null) {
      try {
        final candidate = RTCIceCandidate(
          candidateStr,
          sdpMid,
          sdpMLineIndex,
        );
        await session!.peerConnection!.addCandidate(candidate);
        GlobalLogger().i(
          'Web Peer :: Added remote candidate: $candidateStr',
        );
      } catch (e) {
        GlobalLogger().e(
          'Web Peer :: Error adding remote candidate: $e',
        );
        _txClient.emitStructuredErrorCode(
          TelnyxErrorCodes.sdpSendFailed,
          originalError: e,
          callId: callId,
        );
      }
    }
  }

  /// Starts ICE renegotiation process when ICE connection fails
  ///
  /// Legacy path, used only when the per-call recovery monitor is disabled.
  /// [sessionId] is the signaling session id sent in `updateMedia`; the local
  /// peer session is always keyed by this peer's own id.
  Future<void> startIceRenegotiation(String callId, String sessionId) async {
    try {
      GlobalLogger()
          .i('Web Peer :: Starting ICE renegotiation for call: $callId');
      final session = _sessions[_selfId];
      if (session != null) {
        onCallStateChange?.call(session, CallState.renegotiation);
        final peerConnection = session.peerConnection;
        if (peerConnection == null) {
          GlobalLogger().e(
            'Web Peer :: No peer connection found for session: $_selfId',
          );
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

        GlobalLogger().i(
          'Web Peer :: Created new offer with ICE restart, waiting for ICE candidates...',
        );

        // Set up callback for when negotiation is complete
        _setOnNegotiationComplete(() async {
          // Get the complete SDP with ICE candidates from the peer connection
          final localDescription = await peerConnection.getLocalDescription();
          if (localDescription != null && localDescription.sdp != null) {
            _sendUpdateMediaMessage(callId, sessionId, localDescription.sdp!);
          } else {
            GlobalLogger().e(
              'Web Peer :: No local description found with ICE candidates',
            );
          }
        });

        // Start negotiation timer
        _startNegotiationTimer();
      }
    } catch (e) {
      GlobalLogger().e('Web Peer :: Error during ICE renegotiation: $e');
      // Match native by reporting through the structured error API.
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
      GlobalLogger()
          .i('Web Peer :: Sending updateMedia message for call: $callId');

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
      GlobalLogger().i('Web Peer :: Sending modify message: $jsonMessage');

      _socket.send(jsonMessage);
    } catch (e) {
      GlobalLogger().e('Web Peer :: Error sending updateMedia message: $e');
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
        GlobalLogger()
            .w('Web Peer :: Unexpected action in response: ${response.action}');
        return;
      }

      if (response.sdp.isEmpty) {
        GlobalLogger().e('Web Peer :: No SDP in updateMedia response');
        return;
      }

      final callId = response.callID;
      GlobalLogger()
          .i('Web Peer :: Received updateMedia response for call: $callId');

      // Find the session for this call
      final session = _sessions.values.firstWhere(
        (s) => s.sid == callId,
        orElse: () => throw Exception('Session not found for call: $callId'),
      );

      // Set the remote description to complete renegotiation
      final remoteDescription = RTCSessionDescription(response.sdp, 'answer');
      await session.peerConnection?.setRemoteDescription(remoteDescription);

      GlobalLogger().i(
        'Web Peer :: ICE renegotiation completed successfully for call: $callId',
      );
    } catch (e) {
      GlobalLogger().e('Web Peer :: Error handling updateMedia response: $e');
      _txClient.emitStructuredErrorCode(
        TelnyxErrorCodes.sdpSetRemoteDescriptionFailed,
        originalError: e,
        callId: response.callID,
      );
    }
  }

  // Per-call recovery surface.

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
      GlobalLogger().i('Web Peer :: ICE restart offer ready for call $callId');
      return sdp;
    } catch (e) {
      GlobalLogger().e('Web Peer :: ICE restart offer failed: $e');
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
      GlobalLogger()
          .i('Web Peer :: ICE restart answer applied for call $callId');
    } catch (e) {
      GlobalLogger().e('Web Peer :: ICE restart answer failed: $e');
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
      GlobalLogger().d(
        'Web Peer :: No codec preferences provided, using defaults',
      );
      return;
    }

    try {
      GlobalLogger().d(
        'Web Peer :: Attempting to apply ${preferredCodecs.length} codec preferences',
      );

      // Use CodecUtils to find the audio transceiver
      final audioTransceiver =
          await CodecUtils.findAudioTransceiver(peerConnection);

      if (audioTransceiver == null) {
        GlobalLogger().w(
          'Web Peer :: No audio transceiver found, cannot apply codec preferences',
        );
        return;
      }

      GlobalLogger().d(
        'Web Peer :: Audio transceiver found, converting codec maps to capabilities',
      );

      // Convert codec maps to capabilities
      final codecCapabilities =
          CodecUtils.convertAudioCodecMapsToCapabilities(preferredCodecs);

      if (codecCapabilities.isEmpty) {
        GlobalLogger().w(
          'Web Peer :: No valid codec capabilities created, using defaults',
        );
        return;
      }

      GlobalLogger().d(
        'Web Peer :: Applying ${codecCapabilities.length} codec capabilities to transceiver',
      );

      // Apply codec preferences to transceiver
      await audioTransceiver.setCodecPreferences(codecCapabilities);

      GlobalLogger().d(
        'Web Peer :: Successfully applied codec preferences. Order: ${codecCapabilities.map((c) => c.mimeType).toList()}',
      );
    } catch (e) {
      GlobalLogger().e(
        'Web Peer :: Error applying codec preferences: $e',
      );
    }
  }
}
