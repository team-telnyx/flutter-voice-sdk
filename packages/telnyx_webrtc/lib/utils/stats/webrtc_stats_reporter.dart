import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:telnyx_webrtc/model/call_quality.dart';
import 'package:telnyx_webrtc/model/call_quality_metrics.dart';
import 'package:telnyx_webrtc/utils/logging/global_logger.dart';
import 'package:telnyx_webrtc/utils/stats/mos_calculator.dart';
import 'package:telnyx_webrtc/utils/stats/stats_parsing_helpers.dart';
import 'package:telnyx_webrtc/utils/stats/stats_message.dart';
import 'package:telnyx_webrtc/tx_socket.dart'
    if (dart.library.js) 'package:telnyx_webrtc/tx_socket_web.dart';
import 'package:telnyx_webrtc/utils/stats/webrtc_stats_event.dart';
import 'package:telnyx_webrtc/utils/stats/webrtc_stats_tag.dart';
import 'package:uuid/uuid.dart';

/// Callback for receiving call quality metrics updates
typedef CallQualityCallback = void Function(CallQualityMetrics metrics);

/// Class to handle the reporting of WebRTC stats to the server
/// via the provided [socket] and [peerConnection].
/// The [callId] and [peerId] are used to identify the call and peer respectively.
/// Call quality metrics are updated every 100ms for real-time UI updates.
/// Full stats are sent to the socket every 3 seconds to avoid overloading the connection.
/// The stats reporting can be started and stopped using the [startStatsReporting] and [stopStatsReporting] methods.
/// The collected stats are available in the Telnyx Portal for debugging purposes.
class WebRTCStatsReporter {
  /// Call quality update interval in milliseconds for real-time UI updates
  static const int callQualityIntervalMs = 100;

  /// Socket stats reporting interval in milliseconds to avoid overloading
  static const int socketStatsIntervalMs = 3000;

  /// Default constructor that initializes the WebRTCStatsReporter with the provided parameters
  WebRTCStatsReporter(
    this.socket,
    this.peerConnection,
    this.callId,
    this.peerId,
    this.sendStats, {
    this.onCallQualityChange,
  });

  final Queue<String> _messageQueue = Queue<String>();

  //File? _logFile;

  Timer? _callQualityTimer;
  Timer? _socketStatsTimer;
  Future<void>? _startStatsReportingFuture;
  bool _stopRequested = false;
  bool _isReporting = false;
  int _lifecycleGeneration = 0;
  bool debugReportStarted = false;
  final Uuid uuid = const Uuid();
  String debugStatsId = const Uuid().v4();

  final TxSocket socket;
  final RTCPeerConnection peerConnection;
  final String callId;
  final String peerId;
  final bool sendStats;

  /// Callback for call quality metrics updates
  final CallQualityCallback? onCallQualityChange;

  /*Future<void> _initializeLogFile() async {
    try {
      final directory = await getApplicationDocumentsDirectory();
      _logFile = File('${directory.path}/webrtc_stats_log.json');
      if (!_logFile!.existsSync()) {
        _logFile!.createSync();
      }
    } catch (e) {
      _logger.e('Error initializing log file: $e');
    }
  }*/

  void _enqueueMessage(String message) {
    if (!sendStats) {
      return;
    }
    _messageQueue.add(message);
    _processMessageQueue();
  }

  void _processMessageQueue() {
    while (_messageQueue.isNotEmpty) {
      final message = _messageQueue.removeFirst();
      socket.send(message);

      //ToDo(Oliver): leave this here to uncomment to test as needed
      // Append the message to the log file.
      /*try {
        _logFile?.writeAsStringSync('$message\n\n,', mode: FileMode.append);
      } catch (e) {
        _logger.e('Error writing message to log file: $e');
      }*/
    }
  }

  Future<void> startStatsReporting() {
    if (_stopRequested || _isReporting) {
      return _startStatsReportingFuture ?? Future<void>.value();
    }

    return _startStatsReportingFuture ??= _startStatsReporting(
      ++_lifecycleGeneration,
    );
  }

  Future<void> _startStatsReporting(int lifecycleGeneration) async {
    //ToDo(Oliver): leave this here to uncomment to test as needed
    //await _initializeLogFile();

    if (!debugReportStarted) {
      debugStatsId = uuid.v4();
      _sendStartDebugReport(debugStatsId);
    }

    await Future<void>.delayed(const Duration(seconds: 2));
    if (!_canStartTimers(lifecycleGeneration)) {
      return;
    }

    _sendAddConnectionMessage();
    await _setupPeerEventHandlers();
    if (!_canStartTimers(lifecycleGeneration)) {
      return;
    }

    // Start call quality updates every 100ms for real-time UI
    GlobalLogger().d(
      'Starting call quality updates every ${callQualityIntervalMs}ms',
    );
    _callQualityTimer = Timer.periodic(
      Duration(milliseconds: callQualityIntervalMs),
      (_) async {
        await _collectCallQualityMetrics();
      },
    );

    _isReporting = true;

    // Start socket stats reporting every 3 seconds to avoid overloading
    GlobalLogger().d(
      'Starting socket stats reporting every ${socketStatsIntervalMs}ms',
    );
    _socketStatsTimer = Timer.periodic(
      Duration(milliseconds: socketStatsIntervalMs),
      (_) async {
        await _collectAndSendStats();
      },
    );
  }

  bool _canStartTimers(int lifecycleGeneration) =>
      !_stopRequested && lifecycleGeneration == _lifecycleGeneration;

  void stopStatsReporting() {
    _stopRequested = true;
    _lifecycleGeneration++;

    if (debugReportStarted) {
      debugReportStarted = false;
      _sendStopDebugReport(debugStatsId);
    }
    _callQualityTimer?.cancel();
    _callQualityTimer = null;
    _socketStatsTimer?.cancel();
    _socketStatsTimer = null;
    _isReporting = false;
  }

  Future<void> _setupPeerEventHandlers() async {
    // flutter_webrtc keeps ONE callback per event: chain the SDK's own
    // handlers (call state, ICE recovery, V2 peer states and timings) instead
    // of replacing them when debug stats start.
    final previousAddStream = peerConnection.onAddStream;
    final previousRenegotiationNeeded = peerConnection.onRenegotiationNeeded;
    final previousIceCandidate = peerConnection.onIceCandidate;
    final previousSignalingState = peerConnection.onSignalingState;
    final previousIceConnectionState = peerConnection.onIceConnectionState;
    final previousIceGatheringState = peerConnection.onIceGatheringState;
    peerConnection
      ..onAddStream = (MediaStream stream) {
        previousAddStream?.call(stream);
        final streamData = {
          'streamId': stream.id,
          'audioTracks': stream.getAudioTracks().map((track) {
            return {'trackId': track.id, 'kind': track.kind};
          }).toList(),
          'videoTracks': stream.getVideoTracks().map((track) {
            return {'trackId': track.id, 'kind': track.kind};
          }).toList(),
        };
        _sendDebugReportData(
          event: WebRTCStatsEvent.onTrack,
          tag: WebRTCStatsTag.track,
          data: streamData,
        );
      }
      ..onRenegotiationNeeded = () {
        previousRenegotiationNeeded?.call();
        _sendDebugReportData(
          event: WebRTCStatsEvent.onNegotiationNeeded,
          tag: WebRTCStatsTag.connection,
          data: {},
        );
      }
      ..onIceCandidate = (RTCIceCandidate candidate) {
        previousIceCandidate?.call(candidate);
        final candidateData = {
          'candidate': candidate.candidate,
          'sdpMLineIndex': candidate.sdpMLineIndex,
          'sdpMid': candidate.sdpMid,
          'usernameFragment': StatParsingHelpers().parseUsernameFragment(
            candidate,
          ),
        };
        _sendDebugReportData(
          event: WebRTCStatsEvent.onIceCandidate,
          tag: WebRTCStatsTag.connection,
          data: candidateData,
        );
      }
      ..onSignalingState = (RTCSignalingState signalingState) async {
        previousSignalingState?.call(signalingState);
        RTCSessionDescription? localSdp;
        RTCSessionDescription? remoteSdp;

        try {
          localSdp = await peerConnection.getLocalDescription();
          remoteSdp = await peerConnection.getRemoteDescription();
        } catch (e) {
          GlobalLogger().e(
            'Error retrieving descriptions for Signaling State Stats: $e',
          );
        }

        // If both are null, just skip
        if (localSdp == null && remoteSdp == null) {
          return;
        }

        final description = {
          'signalingState': StatParsingHelpers().parseSignalingStateChange(
            signalingState,
          ),
          if (remoteSdp != null)
            'remoteDescription': {'type': remoteSdp.type, 'sdp': remoteSdp.sdp},
          if (localSdp != null)
            'localDescription': {'type': localSdp.type, 'sdp': localSdp.sdp},
        };

        _sendDebugReportData(
          event: WebRTCStatsEvent.onSignalingStateChange,
          tag: WebRTCStatsTag.connection,
          data: description,
        );
      }
      ..onIceConnectionState = (RTCIceConnectionState iceConnectionState) {
        previousIceConnectionState?.call(iceConnectionState);
        _sendDebugReportData(
          event: WebRTCStatsEvent.onIceConnectionStateChange,
          tag: WebRTCStatsTag.connection,
          data: {
            'iceConnectionState': StatParsingHelpers()
                .parseIceConnectionStateChange(iceConnectionState),
          },
        );
      }
      ..onIceGatheringState = (RTCIceGatheringState iceGatheringState) {
        previousIceGatheringState?.call(iceGatheringState);
        _sendDebugReportData(
          event: WebRTCStatsEvent.onIceGatheringStateChange,
          tag: WebRTCStatsTag.connection,
          data: {
            'iceGatheringState': StatParsingHelpers()
                .parseIceGatheringStateChange(iceGatheringState),
          },
        );
      };
  }

  /// Collects and sends full WebRTC stats to socket every 3 seconds
  Future<void> _collectAndSendStats() async {
    try {
      final stats = await peerConnection.getStats(null);

      final audioInboundStats = [];
      final audioOutboundStats = [];
      Map<String, dynamic>? succeededConnection;
      final statsObject = {};
      final Map<String, dynamic> mediaSourceStats = {};

      final timestamp =
          DateTime.now().toUtc().millisecondsSinceEpoch.toDouble();

      final Map<String, dynamic> localCandidates = {};
      final Map<String, dynamic> remoteCandidates = {};
      final List<Map<String, dynamic>> unresolvedCandidatePairs = [];

      // First pass: collect media-source stats
      for (var report in stats) {
        if (report.type == 'media-source') {
          final mediaSourceValues = report.values.cast<String, dynamic>();
          mediaSourceStats[report.id] = {
            ...mediaSourceValues,
            'id': report.id,
            'type': report.type,
            'timestamp': timestamp,
          };
          statsObject[report.id] = mediaSourceStats[report.id];
        }
      }

      // Second pass: process all other stats with media-source linking
      for (var report in stats) {
        switch (report.type) {
          case 'inbound-rtp':
            final inboundValues = report.values.cast<String, dynamic>();
            audioInboundStats.add({
              ...inboundValues,
              'timestamp': timestamp,
              'track': {},
            });
            statsObject[report.id] = {
              ...inboundValues,
              'id': report.id,
              'type': report.type,
              'timestamp': timestamp,
            };
            break;
          case 'outbound-rtp':
            final outboundValues = report.values.cast<String, dynamic>();
            final mediaSourceId = outboundValues['mediaSourceId'] as String?;
            Map<String, dynamic>? linkedTrack;

            // Link with media-source if available
            if (mediaSourceId != null &&
                mediaSourceStats.containsKey(mediaSourceId)) {
              linkedTrack = Map<String, dynamic>.from(
                mediaSourceStats[mediaSourceId]!,
              );
            } else {
              linkedTrack = _constructTrack(outboundValues, timestamp);
            }

            audioOutboundStats.add({
              ...outboundValues,
              'timestamp': timestamp,
              'track': linkedTrack ?? {},
            });
            statsObject[report.id] = {
              ...outboundValues,
              'id': report.id,
              'type': report.type,
              'timestamp': timestamp,
            };
            break;
          case 'remote-inbound-rtp':
            final remoteInboundValues = report.values.cast<String, dynamic>();
            statsObject[report.id] = {
              ...remoteInboundValues,
              'id': report.id,
              'type': report.type,
              'timestamp': timestamp,
            };
            break;
          case 'remote-outbound-rtp':
            final remoteOutboundValues = report.values.cast<String, dynamic>();
            statsObject[report.id] = {
              ...remoteOutboundValues,
              'id': report.id,
              'type': report.type,
              'timestamp': timestamp,
            };
            break;
          case 'media-source':
            // Already processed in first pass
            break;
          case 'local-candidate':
            final localCandidate = {
              ...report.values,
              'id': report.id,
              'type': report.type,
              'timestamp': timestamp,
            };
            localCandidates[report.id] = localCandidate;
            statsObject[report.id] = localCandidate;
            break;
          case 'remote-candidate':
            final remoteCandidate = {
              ...report.values,
              'id': report.id,
              'type': report.type,
              'timestamp': timestamp,
            };
            remoteCandidates[report.id] = remoteCandidate;
            statsObject[report.id] = remoteCandidate;
            break;
          case 'candidate-pair':
            final candidatePairValues = report.values.cast<String, dynamic>();
            final localCandidateId = candidatePairValues['localCandidateId'];
            final remoteCandidateId = candidatePairValues['remoteCandidateId'];

            final localCandidate = localCandidates[localCandidateId];
            final remoteCandidate = remoteCandidates[remoteCandidateId];

            final candidatePair = {
              'id': report.id,
              ...candidatePairValues,
              'timestamp': timestamp,
              'type': 'candidate-pair',
            };

            if (localCandidate != null && remoteCandidate != null) {
              candidatePair['localCandidateId'] = localCandidateId;
              candidatePair['remoteCandidateId'] = remoteCandidateId;
              candidatePair['local'] = localCandidate;
              candidatePair['remote'] = remoteCandidate;

              // Always set the succeededConnection to the most recent candidatePair
              succeededConnection = candidatePair.cast<String, dynamic>();

              statsObject[report.id] = candidatePair;
            } else {
              unresolvedCandidatePairs.add({
                'report': report,
                'timestamp': timestamp,
              });
            }
            break;
          default:
            statsObject[report.id] = {
              ...report.values,
              'id': report.id,
              'type': report.type,
              'timestamp': timestamp,
            };
        }
      }

      // Process unresolved candidate-pairs
      for (final unresolved in unresolvedCandidatePairs) {
        final report = unresolved['report'];
        final reportValues = report.values.cast<String, dynamic>();
        final localCandidateId = reportValues['localCandidateId'];
        final remoteCandidateId = reportValues['remoteCandidateId'];

        final localCandidate = localCandidates[localCandidateId];
        final remoteCandidate = remoteCandidates[remoteCandidateId];

        final candidatePair = {
          'id': report.id,
          ...reportValues,
          'timestamp': unresolved['timestamp'],
          'type': 'candidate-pair',
        };

        if (localCandidate != null && remoteCandidate != null) {
          candidatePair['localCandidateId'] = localCandidateId;
          candidatePair['remoteCandidateId'] = remoteCandidateId;
          candidatePair['local'] = localCandidate;
          candidatePair['remote'] = remoteCandidate;

          // Always set the succeededConnection to the most recent candidatePair
          succeededConnection = candidatePair.cast<String, dynamic>();

          statsObject[report.id] = candidatePair;
        } else {
          GlobalLogger().w(
            'Failed to resolve local or remote candidate for candidate-pair ${report.id}',
          );
        }
      }

      // Format the data
      final formattedData = {
        'audio': {'inbound': audioInboundStats, 'outbound': audioOutboundStats},
        'connection': succeededConnection ?? {},
      };

      final reportData = {
        'event': WebRTCStatsEvent.stats.value,
        'tag': WebRTCStatsTag.stats.value,
        'peerId': peerId,
        'connectionId': callId,
        'timestamp': DateTime.now().toUtc().toIso8601String(),
        'data': _normalizeData(formattedData),
        'statsObject': statsObject,
      };

      final message = DebugReportDataMessage(
        reportId: debugStatsId,
        reportData: reportData,
      );

      _enqueueMessage(jsonEncode(message.toJson()));
    } catch (e) {
      GlobalLogger().e('Error collecting stats: $e');
    }
  }

  Map<String, dynamic>? _constructTrack(
    Map<String, dynamic> reportValues,
    double timestamp,
  ) {
    if (!reportValues.containsKey('mediaSourceId')) {
      // Return null if media source info is not available
      return null;
    }

    return {
      'id': reportValues['mediaSourceId'],
      'timestamp': timestamp,
      'type': 'media-source',
      'kind': reportValues['kind'] ?? 'audio',
      'trackIdentifier': reportValues['trackIdentifier'],
      'audioLevel': reportValues['audioLevel'] ?? 0,
      'echoReturnLoss': reportValues['echoReturnLoss'],
      'echoReturnLossEnhancement': reportValues['echoReturnLossEnhancement'],
      'totalAudioEnergy': reportValues['totalAudioEnergy'] ?? 0,
      'totalSamplesDuration': reportValues['totalSamplesDuration'] ?? 0,
    };
  }

  void _sendAddConnectionMessage() {
    final message = DebugReportDataMessage(
      reportId: debugStatsId,
      reportData: {
        'event': WebRTCStatsEvent.addConnection.value,
        'tag': WebRTCStatsTag.peer.value,
        'peerId': peerId,
        'connectionId': callId,
        'data': {
          'peerConfiguration': StatParsingHelpers().getPeerConfiguration(
            peerConnection.getConfiguration,
          ),
          'options': {'peerId': peerId, 'pc': {}},
        },
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      },
    );

    _enqueueMessage(jsonEncode(message.toJson()));
  }

  void _sendStartDebugReport(String sessionId) {
    final message = DebugReportStartMessage(reportId: sessionId);
    debugReportStarted = true;
    _enqueueMessage(jsonEncode(message.toJson()));
  }

  void _sendStopDebugReport(String sessionId) {
    final message = DebugReportStopMessage(reportId: sessionId);
    _enqueueMessage(jsonEncode(message.toJson()));
  }

  void _sendDebugReportData({
    required WebRTCStatsEvent event,
    required WebRTCStatsTag tag,
    required dynamic data,
  }) {
    final reportData = {
      'event': event.value,
      'tag': tag.value,
      'peerId': peerId,
      'connectionId': callId,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
      'data': _normalizeData(data),
    };

    final message = DebugReportDataMessage(
      reportId: debugStatsId,
      reportData: reportData,
    );

    _enqueueMessage(jsonEncode(message.toJson()));
  }

  dynamic _normalizeData(dynamic data) {
    // Check if the `data` is a single key-value pair, return the value directly.
    if (data is Map<String, dynamic> && data.length == 1) {
      return data.values.first;
    }
    return data;
  }

  /// Collects call quality metrics every 100ms for real-time UI updates
  Future<void> _collectCallQualityMetrics() async {
    if (onCallQualityChange == null) return;

    try {
      final stats = await peerConnection.getStats(null);

      // Variables for call quality metrics
      double jitter = 0;
      double rtt = 0;
      double packetLoss = 0;
      double inboundAudioLevel = 0.0;
      double outboundAudioLevel = 0.0;
      Map<String, dynamic>? inboundAudioStats;
      Map<String, dynamic>? outboundAudioStats;
      Map<String, dynamic>? remoteInboundAudioStats;
      Map<String, dynamic>? remoteOutboundAudioStats;

      // First pass: collect media-source stats for audio level extraction
      final Map<String, Map<String, dynamic>> mediaSourceMap = {};
      for (var report in stats) {
        if (report.type == 'media-source') {
          final mediaSourceValues = report.values.cast<String, dynamic>();
          if (mediaSourceValues['kind'] == 'audio') {
            mediaSourceMap[report.id] = mediaSourceValues;
            // Extract outbound audio level from media-source
            outboundAudioLevel =
                (mediaSourceValues['audioLevel'] as num?)?.toDouble() ?? 0.0;
          }
        }
      }

      // Second pass: process other stats
      for (var report in stats) {
        switch (report.type) {
          case 'inbound-rtp':
            final inboundValues = report.values.cast<String, dynamic>();
            if (inboundValues['kind'] == 'audio') {
              inboundAudioLevel =
                  (inboundValues['audioLevel'] as num?)?.toDouble() ?? 0.0;

              // Extract packet loss if available (inbound stats are correct for this)
              if (inboundValues.containsKey('packetsLost') &&
                  inboundValues.containsKey('totalPacketsReceived')) {
                final packetsLost =
                    (inboundValues['packetsLost'] as num?)?.toDouble() ?? 0;
                final totalPackets =
                    (inboundValues['totalPacketsReceived'] as num?)
                            ?.toDouble() ??
                        1;
                if (totalPackets > 0) {
                  packetLoss = packetsLost / (totalPackets + packetsLost);
                }
              }
              inboundAudioStats = Map<String, dynamic>.from(inboundValues);
            }
            break;

          case 'outbound-rtp':
            final outboundValues = report.values.cast<String, dynamic>();
            if (outboundValues['kind'] == 'audio') {
              outboundAudioStats = Map<String, dynamic>.from(outboundValues);

              // Link with media-source if available for enhanced outbound stats
              final mediaSourceId = outboundValues['mediaSourceId'] as String?;
              if (mediaSourceId != null &&
                  mediaSourceMap.containsKey(mediaSourceId)) {
                final mediaSource = mediaSourceMap[mediaSourceId]!;
                outboundAudioStats['mediaSource'] = mediaSource;
                // Ensure we have the most accurate outbound audio level
                if (outboundAudioLevel == 0.0) {
                  outboundAudioLevel =
                      (mediaSource['audioLevel'] as num?)?.toDouble() ?? 0.0;
                }
              }
            }
            break;

          case 'remote-inbound-rtp':
            // Extract jitter and RTT from RTCP feedback (remote-inbound-rtp)
            // This aligns with Android and iOS SDK implementations for consistent
            // MOS calculation across platforms. Jitter from RTCP feedback represents
            // the network quality experienced by the remote end.
            final remoteInboundValues = report.values.cast<String, dynamic>();
            if (remoteInboundValues['kind'] == 'audio') {
              // Extract jitter from RTCP feedback (consistent with Android/iOS)
              jitter = (remoteInboundValues['jitter'] as num?)?.toDouble() ?? 0;
              rtt =
                  (remoteInboundValues['roundTripTime'] as num?)?.toDouble() ??
                      0;
              remoteInboundAudioStats = Map<String, dynamic>.from(
                remoteInboundValues,
              );
            }
            break;

          case 'remote-outbound-rtp':
            final remoteOutboundValues = report.values.cast<String, dynamic>();
            if (remoteOutboundValues['kind'] == 'audio') {
              remoteOutboundAudioStats = Map<String, dynamic>.from(
                remoteOutboundValues,
              );
            }
            break;

          case 'media-source':
            // Already processed in first pass
            break;
        }
      }

      // Calculate MOS and call quality metrics if we have valid data
      if (jitter > 0 || rtt > 0) {
        // Calculate MOS using the E-model
        final mos = MosCalculator.calculateMos(
          rtt: rtt,
          jitter: jitter,
          packetLoss: packetLoss,
        );

        // Determine call quality based on MOS
        final quality = CallQuality.fromMos(mos);

        // Create call quality metrics object
        final metrics = CallQualityMetrics(
          jitter: jitter,
          rtt: rtt,
          mos: mos,
          quality: quality,
          inboundAudioLevel: inboundAudioLevel,
          outboundAudioLevel: outboundAudioLevel,
          inboundAudio: inboundAudioStats,
          outboundAudio: outboundAudioStats,
          remoteInboundAudio: remoteInboundAudioStats,
          remoteOutboundAudio: remoteOutboundAudioStats,
        );

        // Notify via callback for real-time UI updates
        onCallQualityChange!(metrics);
      }
    } catch (e) {
      GlobalLogger().e('Error collecting call quality metrics: $e');
    }
  }
}
