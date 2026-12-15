import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:telnyx_webrtc/utils/stats/call_report_collector.dart';
import 'package:telnyx_webrtc/utils/stats/quality_stats_sampler.dart';

import 'helpers/call_report_fakes.dart';

List<StatsReport> _snapshot({
  int bytesReceived = 4000,
  double inboundEnergy = 0.5,
  double inboundDuration = 10,
}) =>
    [
      StatsReport('pair-old', 'candidate-pair', 0, {
        'nominated': true,
        'currentRoundTripTime': 0.9,
        'bytesReceived': 1,
      }),
      StatsReport('pair-1', 'candidate-pair', 0, {
        'state': 'succeeded',
        'currentRoundTripTime': 0.12345,
        'bytesSent': 3000,
        'bytesReceived': bytesReceived,
      }),
      StatsReport('transport-1', 'transport', 0, {
        'selectedCandidatePairId': 'pair-1',
      }),
      StatsReport('in-1', 'inbound-rtp', 0, {
        'kind': 'audio',
        'packetsReceived': 200,
        'packetsLost': 4,
        'bytesReceived': bytesReceived,
        'jitter': 0.0123,
        'totalAudioEnergy': inboundEnergy,
        'totalSamplesDuration': inboundDuration,
      }),
      StatsReport('in-video', 'inbound-rtp', 0, {'kind': 'video'}),
      StatsReport('src-1', 'media-source', 0, {'audioLevel': 0.25}),
      StatsReport('out-1', 'outbound-rtp', 0, {
        'kind': 'audio',
        'bytesSent': 3000,
        'mediaSourceId': 'src-1',
      }),
    ];

void main() {
  group('QualityStatsSampler', () {
    test('maps the fields the quality-warning monitor reads', () {
      final sampler = QualityStatsSampler(onStatsInterval: (_) {});

      final interval = sampler.buildInterval(_snapshot());

      expect(interval.ice?.id, 'pair-1');
      expect(interval.connection?.roundTripTimeAvg, 0.1235);
      expect(interval.connection?.bytesSent, 3000);
      expect(interval.connection?.bytesReceived, 4000);
      expect(interval.audio?.inbound?.packetsReceived, 200);
      expect(interval.audio?.inbound?.packetsLost, 4);
      expect(interval.audio?.inbound?.jitterAvg, 12.3);
      expect(interval.audio?.outbound?.audioLevelAvg, 0.25);
      // Energy-based level needs a previous sample.
      expect(interval.audio?.inbound?.audioLevelAvg, isNull);

      final next = sampler.buildInterval(
        _snapshot(inboundEnergy: 0.6, inboundDuration: 11),
      );
      expect(next.audio?.inbound?.audioLevelAvg, 0.3162);
    });

    test('matches CallReportCollector for monitor inputs', () {
      final collector = CallReportCollector()
        ..processStatsReportsForTesting(_snapshot());
      final expected = collector.createStatsEntryForTesting();

      final actual = QualityStatsSampler(onStatsInterval: (_) {})
          .buildInterval(_snapshot());

      expect(actual.ice?.id, expected.ice?.id);
      expect(
        actual.connection?.bytesReceived,
        expected.connection?.bytesReceived,
      );
      expect(actual.connection?.bytesSent, expected.connection?.bytesSent);
      expect(
        actual.audio?.inbound?.jitterAvg,
        expected.audio?.inbound?.jitterAvg,
      );
      expect(
        actual.audio?.inbound?.packetsLost,
        expected.audio?.inbound?.packetsLost,
      );
      expect(
        actual.audio?.outbound?.audioLevelAvg,
        expected.audio?.outbound?.audioLevelAvg,
      );
    });

    test('reports samples until stopped', () async {
      final intervals = <StatsInterval>[];
      final peerConnection = StaticStatsPeerConnection();
      final sampler = QualityStatsSampler(
        intervalMs: 60000,
        onStatsInterval: intervals.add,
      )..start(peerConnection);

      await sampler.sample();
      expect(intervals, hasLength(1));
      expect(intervals.single.connection?.bytesReceived, 1000);

      sampler.stop();
      await sampler.sample();
      expect(intervals, hasLength(1));
      expect(peerConnection.getStatsCalls, 1);
    });
  });
}
