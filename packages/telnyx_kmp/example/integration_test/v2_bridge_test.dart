import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:telnyx_kmp/telnyx_kmp.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'real Flutter engine reaches one native KMP owner and survives rejected lease',
    (_) async {
      Future<TelnyxV2Client> configure() => TelnyxV2Client.configure(
        nativeClientKey: 'native-ingress-slot',
        sdkInstanceId: 'flutter-engine-fixture',
        sdkVersion: 'injected-fixture',
        osVersion: 'fixture',
        environment: 'development',
        captureOnly: true,
      );
      final first = await configure();
      final adopted = await configure();
      try {
        await first.configureSip('synthetic', 'must-never-appear-in-capture');
        await first.updateSignalingContext(
          generation: 1,
          voiceSdkId: 'voice',
          serverSessionId: 'server-session',
          loginType: 'sip_credentials',
        );
        final call = await first.beginCall('call-🦄\u0000');
        expect(await adopted.beginCall('call-🦄\u0000'), call);
        await adopted.submit([
          TelnyxV2Fact.sdkCreated(1),
          TelnyxV2Fact.callStarted(
            call,
            outbound: false,
            trickleIce: true,
            forceRelay: false,
            isReattach: false,
            iceServersCount: 2,
            customIceServers: false,
          ),
          TelnyxV2Fact.peerCreated(call),
          TelnyxV2Fact.callState(call, V2CallState.active),
          TelnyxV2Fact.stats(
            call,
            {'in.packetsReceived': 10, 'in.bytesReceived': 100},
            1000,
            candidatePairId: 'pair',
          ),
          TelnyxV2Fact.peerCreated(call),
          TelnyxV2Fact.stats(
            call,
            {'in.packetsReceived': 2, 'in.bytesReceived': 20},
            1000,
            candidatePairId: 'replacement',
          ),
          TelnyxV2Fact.callEnded(
            call,
            reason: V2CallEndReason.localHangup,
            lastState: V2CallState.active,
            answered: true,
            durationMs: 1000,
          ),
        ]);
        await expectLater(
          adopted.submit([TelnyxV2Fact.callState(call, V2CallState.active)]),
          throwsA(isA<PlatformException>()),
        );
        await first.submit([TelnyxV2Fact.appState(V2AppState.background)]);
        final frames = await adopted.capturedFrames();
        expect(frames.length, 8);
        final events = frames
            .map((frame) => (jsonDecode(frame) as Map)['params'] as Map)
            .toList();
        expect(
          events.map((event) => event['sequence']),
          List.generate(events.length, (i) => i + 1),
        );
        expect(events.map((event) => event['name']), [
          'login_started',
          'sdk_created',
          'call_started',
          'call_state',
          'call_metrics',
          'call_metrics',
          'call_ended',
          'app_state_changed',
        ]);
        expect(
          (events.singleWhere((e) => e['name'] == 'call_ended')['payload']
              as Map)['metrics_samples'],
          2,
        );
        expect(
          ((events.singleWhere((e) => e['name'] == 'call_ended')['payload']
                  as Map)['totals']
              as Map)['in_packets'],
          12,
        );
        expect((events.last['ids'] as Map).containsKey('call_id'), isFalse);
        expect(frames.join().contains('must-never-appear'), isFalse);
        expect(await first.capturedFrames(), frames);
      } finally {
        await first.shutdown();
      }
      await expectLater(
        adopted.capturedFrames(),
        throwsA(isA<PlatformException>()),
      );
      final restarted = await configure();
      expect(await restarted.capturedFrames(), isEmpty);
      await restarted.shutdown();
    },
  );
  testWidgets(
    'real native typed signaling ICE timing and console capture stays sanitized',
    (_) async {
      final owner = await TelnyxV2Client.configure(
        nativeClientKey: 'semantic-fixture',
        sdkInstanceId: 'semantic-fixture',
        sdkVersion: 'test',
        osVersion: 'test',
        captureOnly: true,
      );
      try {
        await owner.configureSip('fixture', 'never-leak-passwd');
        final call = await owner.beginCall('semantic-call');
        await owner.submit([
          TelnyxV2Fact.socketStarting('wss://example.test'),
          TelnyxV2Fact.socketOpened('wss://example.test'),
          TelnyxV2Fact.signalingFrame(
            '{"jsonrpc":"2.0","method":"login","params":{"login":"fixture","passwd":"never-leak-passwd"}}',
            outbound: true,
          ),
          TelnyxV2Fact.clientReady(),
          TelnyxV2Fact.clientReady(),
          TelnyxV2Fact.gateway('REGED'),
          TelnyxV2Fact.callStarted(
            call,
            outbound: true,
            trickleIce: false,
            forceRelay: false,
            isReattach: false,
            iceServersCount: 0,
            customIceServers: false,
          ),
          TelnyxV2Fact.callTiming(call, 'peer_created_ms', 12),
          TelnyxV2Fact.iceConnectionState(call, 'connected'),
          TelnyxV2Fact.consoleLog(
            'info',
            'fixture {"passwd":"never-leak-console"}',
          ),
          TelnyxV2Fact.socketClosed(
            code: 1000,
            reason: 'fixture',
            failed: false,
            byClient: true,
          ),
        ]);
        final frames = await owner.capturedFrames();
        expect(frames.join(), isNot(contains('never-leak-passwd')));
        expect(frames.join(), isNot(contains('never-leak-console')));
        final events = frames
            .map((frame) => (jsonDecode(frame) as Map)['params'] as Map)
            .toList();
        final names = events.map((event) => event['name']);
        expect(names.where((name) => name == 'client_ready').length, 1);
        expect(names, contains('call_media_changed'));
        expect(names, contains('call_timings'));
        expect(
          events.map((event) => event['sequence']),
          List.generate(events.length, (i) => i + 1),
        );
        await owner.configureAnonymous('ai_assistant', 'fixture');
        await owner.submit([TelnyxV2Fact.appState(V2AppState.foreground)]);
      } finally {
        await owner.shutdown();
      }
    },
  );
  testWidgets(
    'production Flutter SDK CallHandler reaches the real native reporting owner',
    (_) async {
      final client = TelnyxClient(
        connectivityChanges: () => const Stream.empty(),
        callReportV2: const CallReportV2Options(captureOnly: true),
      );
      try {
        final handler = CallHandler((_) {}, null);
        final call = Call(
          client.txSocket,
          client,
          'fixture-session',
          '',
          '',
          handler,
          () {},
          false,
        )..callId = 'real-sdk-call';
        handler.call = call;
        handler.changeState(CallState.active);
        await client.callReportV2Owner.capturedFrames();
        handler.changeState(CallState.done);
        await Future<void>.delayed(Duration.zero);
        final frames = await client.callReportV2Owner.capturedFrames();
        final events = frames
            .map((frame) => (jsonDecode(frame) as Map)['params'] as Map)
            .toList();
        final names = events.map((event) => event['name']);
        expect(
          names,
          containsAll([
            'sdk_created',
            'call_started',
            'call_state',
            'call_ended',
          ]),
        );
        expect(names.where((name) => name == 'call_ended').length, 1);
        expect(
          (events.singleWhere((e) => e['name'] == 'call_ended')['payload']
              as Map)['answered'],
          true,
        );
      } finally {
        client.dispose();
        await client.callReportV2Owner.capturedFrames();
      }
    },
  );
}
