import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:telnyx_webrtc/utils/logging/global_logger.dart';
import 'package:telnyx_webrtc/utils/stats/call_report_collector.dart';

/// Lightweight `getStats()` poller that keeps the quality-warning monitor
/// (and the no-RTP recovery evidence it produces) running when call reports
/// are disabled via `Config.enableCallReports: false`.
///
/// Every [intervalMs] it builds a minimal [StatsInterval] holding only the
/// fields the monitor reads: RTT, jitter, packet/byte counters, audio levels
/// and the selected candidate pair. Nothing is buffered, logged, written to
/// disk or uploaded.
class QualityStatsSampler {
  /// Creates a sampler that reports each interval through [onStatsInterval].
  QualityStatsSampler({required this.onStatsInterval, this.intervalMs = 5000});

  /// Sampling interval in milliseconds.
  final int intervalMs;

  /// Receives every sampled interval.
  final void Function(StatsInterval interval) onStatsInterval;

  RTCPeerConnection? _peerConnection;
  Timer? _timer;
  DateTime? _intervalStart;
  bool _sampling = false;
  double? _prevInboundEnergy;
  double? _prevInboundDuration;
  double? _prevOutboundEnergy;
  double? _prevOutboundDuration;

  /// Starts sampling [peerConnection] every [intervalMs].
  void start(RTCPeerConnection peerConnection) {
    stop();
    _peerConnection = peerConnection;
    _intervalStart = DateTime.now();
    _timer = Timer.periodic(
      Duration(milliseconds: intervalMs),
      (_) => unawaited(sample()),
    );
  }

  /// Stops sampling. Safe to call more than once.
  void stop() {
    _timer?.cancel();
    _timer = null;
    _peerConnection = null;
  }

  /// Takes one sample and reports it, unless stopped meanwhile.
  @visibleForTesting
  Future<void> sample() async {
    final peerConnection = _peerConnection;
    if (peerConnection == null || _sampling) return;
    _sampling = true;
    try {
      final reports = await peerConnection.getStats();
      final now = DateTime.now();
      final interval = buildInterval(reports, start: _intervalStart ?? now);
      _intervalStart = now;
      if (identical(_peerConnection, peerConnection)) {
        onStatsInterval(interval);
      }
    } catch (error) {
      GlobalLogger().d('QualityStatsSampler: sampling failed: $error');
    } finally {
      _sampling = false;
    }
  }

  /// Maps a `getStats()` snapshot to the minimal [StatsInterval].
  @visibleForTesting
  StatsInterval buildInterval(List<StatsReport> reports, {DateTime? start}) {
    Map<dynamic, dynamic>? inbound;
    Map<dynamic, dynamic>? outbound;
    Map<dynamic, dynamic>? pair;
    String? pairId;
    String? transportPairId;
    final pairs = <String, Map<dynamic, dynamic>>{};
    final sources = <String, Map<dynamic, dynamic>>{};
    final tracks = <String, Map<dynamic, dynamic>>{};

    for (final report in reports) {
      final values = report.values;
      switch (report.type) {
        case 'inbound-rtp' when values['kind'] == 'audio':
          inbound = values;
        case 'outbound-rtp' when values['kind'] == 'audio':
          outbound = values;
        case 'candidate-pair':
          pairs[report.id] = values;
          if (values['nominated'] == true || values['state'] == 'succeeded') {
            pair = values;
            pairId = report.id;
          }
        case 'transport':
          transportPairId = values['selectedCandidatePairId'] as String?;
        case 'media-source':
          sources[report.id] = values;
        case 'track':
          tracks[report.id] = values;
      }
    }

    // Same precedence as CallReportCollector: the transport's selected pair
    // wins once it is usable.
    final transportPair = pairs[transportPairId];
    final transportPairState = transportPair?['state'];
    if (transportPair != null &&
        (transportPairState == 'succeeded' ||
            transportPairState == 'connected')) {
      pair = transportPair;
      pairId = transportPairId;
    }

    double? trackLevel(Map<dynamic, dynamic> rtp) =>
        _double(tracks[rtp['trackId']]?['audioLevel']);

    InboundAudioStats? inboundStats;
    if (inbound != null) {
      final jitter = _double(inbound['jitter']);
      inboundStats = InboundAudioStats(
        packetsReceived: _int(inbound['packetsReceived']),
        packetsLost: _int(inbound['packetsLost']),
        bytesReceived: _int(inbound['bytesReceived']),
        jitterAvg: jitter == null ? null : _round(jitter * 1000),
        audioLevelAvg: _round(
          _double(inbound['audioLevel']) ??
              _inboundEnergyLevel(inbound) ??
              trackLevel(inbound),
        ),
      );
    }

    OutboundAudioStats? outboundStats;
    if (outbound != null) {
      final source = sources[outbound['mediaSourceId']];
      outboundStats = OutboundAudioStats(
        bytesSent: _int(outbound['bytesSent']),
        audioLevelAvg: _round(
          _double(outbound['audioLevel']) ??
              _double(source?['audioLevel']) ??
              _outboundEnergyLevel(source) ??
              trackLevel(outbound),
        ),
      );
    }

    final now = DateTime.now();
    return StatsInterval(
      intervalStartUtc: (start ?? now).toUtc().toIso8601String(),
      intervalEndUtc: now.toUtc().toIso8601String(),
      audio: inboundStats == null && outboundStats == null
          ? null
          : AudioStats(inbound: inboundStats, outbound: outboundStats),
      connection: pair == null
          ? null
          : ConnectionStats(
              roundTripTimeAvg: _round(_double(pair['currentRoundTripTime'])),
              packetsSent: _int(pair['packetsSent']),
              packetsReceived: _int(pair['packetsReceived']),
              bytesSent: _int(pair['bytesSent']),
              bytesReceived: _int(pair['bytesReceived']),
            ),
      ice: pair == null ? null : IceStats(id: pairId),
    );
  }

  double? _inboundEnergyLevel(Map<dynamic, dynamic> stats) {
    final energy = _double(stats['totalAudioEnergy']);
    final duration = _double(stats['totalSamplesDuration']);
    if (energy == null || duration == null) return null;
    final level = _energyLevel(
      energy,
      duration,
      _prevInboundEnergy,
      _prevInboundDuration,
    );
    _prevInboundEnergy = energy;
    _prevInboundDuration = duration;
    return level;
  }

  double? _outboundEnergyLevel(Map<dynamic, dynamic>? source) {
    final energy = _double(source?['totalAudioEnergy']);
    final duration = _double(source?['totalSamplesDuration']);
    if (energy == null || duration == null) return null;
    final level = _energyLevel(
      energy,
      duration,
      _prevOutboundEnergy,
      _prevOutboundDuration,
    );
    _prevOutboundEnergy = energy;
    _prevOutboundDuration = duration;
    return level;
  }

  /// RMS level from cumulative energy deltas, as in CallReportCollector.
  static double? _energyLevel(
    double energy,
    double duration,
    double? previousEnergy,
    double? previousDuration,
  ) {
    if (previousEnergy == null || previousDuration == null) return null;
    final energyDelta = energy - previousEnergy;
    final durationDelta = duration - previousDuration;
    if (energyDelta < 0 || durationDelta <= 0) return null;
    return math.sqrt(energyDelta / durationDelta).clamp(0.0, 1.0);
  }

  /// Same 4-decimal rounding CallReportCollector applies to averages.
  static double? _round(double? value) =>
      value == null ? null : double.parse(value.toStringAsFixed(4));

  static double? _double(Object? value) => value is num
      ? value.toDouble()
      : (value is String ? double.tryParse(value) : null);

  static int? _int(Object? value) =>
      value is num ? value.toInt() : _double(value)?.toInt();
}
