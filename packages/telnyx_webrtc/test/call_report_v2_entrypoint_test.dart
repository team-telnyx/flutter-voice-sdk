import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/peer/peer.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';
import 'package:telnyx_webrtc/utils/logging/global_logger.dart';

class _Socket extends TxSocket {
  _Socket() : super('wss://example.test');
  final sent = <String>[];
  @override
  void send(dynamic value) => sent.add(value as String);
  @override
  void close() {}
}

class _ConnectedClient extends TelnyxClient {
  _ConnectedClient(CallReportV2Options options)
      : super(
            connectivityChanges: () => const Stream.empty(),
            callReportV2: options);
  @override
  bool isConnected() => true;
}

class _DelayedFinalPeer extends Peer {
  _DelayedFinalPeer(TxSocket socket, TelnyxClient client)
      : super(socket, false, client, false, false);
  final finished = Completer<void>();
  double duration = 1000;
  @override
  double? get existingCallDurationMs => duration;
  @override
  Future<void> captureFinalV2Stats(String callId) => finished.future;
  @override
  Future<void> stopStats(String callId) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final nativeCalls = <MethodCall>[];
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    // The merged reconnect-identity store resolves through the secure-storage
    // channel; an unmocked channel reply lands on the event loop and races
    // the fire-and-forget credentialLogin's pumpEventQueue() below. Make the
    // storage deterministic, as the VSDK-1317 suites do.
    ReconnectTokenStore.setSecureBackendForTesting(
      InMemorySecureReconnectStorage(),
    );
    nativeCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      return switch (call.method) {
        'configure' => 'native-owner',
        'beginCall' => 'native-call-lease',
        'capturedFrames' => <String>[],
        _ => null
      };
    });
  });
  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  test(
      'actual client login and CallHandler forward typed facts without replacing V1 or signaling',
      () async {
    final socket = _Socket();
    final client = _ConnectedClient(const CallReportV2Options(
        captureOnly: true,
        sdkInstanceId: 'configured-instance',
        nativeClientKey: 'native-before-engine'))
      ..txSocket = socket;
    client.credentialLogin(CredentialConfig(
        sipUser: 'synthetic',
        sipPassword: 'synthetic-secret',
        sipCallerIDName: 'name',
        sipCallerIDNumber: 'number',
        debug: false,
        logLevel: LogLevel.none));
    // credentialLogin is fire-and-forget since VSDK-1197 (awaits reconnect identity checks).
    await pumpEventQueue();
    final login = jsonDecode(socket.sent.single) as Map;
    expect((login['params'] as Map)['sdk_instance_id'], 'configured-instance');
    expect((login['params'] as Map)['login'], 'synthetic');
    var callbackState = CallState.newCall;
    final handler = CallHandler((state) {
      callbackState = state;
    }, null);
    final call =
        Call(socket, client, 'server-session', '', '', handler, () {}, false)
          ..callId = 'server-call';
    handler.call = call;
    handler.changeState(CallState.active);
    await client.callReportV2Owner.capturedFrames();
    expect(callbackState, CallState.active);
    expect(nativeCalls.where((call) => call.method == 'configure').length, 1);
    expect((nativeCalls.first.arguments as Map)['nativeClientKey'],
        'native-before-engine');
    expect(nativeCalls.any((call) => call.method == 'configureSip'), isTrue);
    final submitted = nativeCalls
        .where((call) => call.method == 'submit')
        .expand((call) => (call.arguments as Map)['facts'] as List)
        .cast<Map>();
    expect(
        submitted.any((fact) =>
            fact['type'] == 'callState' &&
            fact['state'] == 'active' &&
            fact['callHandle'] == 'native-call-lease'),
        isTrue);
    expect(
        submitted.any((fact) =>
            fact.containsKey('sequence') ||
            fact.containsKey('sdk_instance_id')),
        isFalse);
    handler.changeState(CallState.done);
    handler.changeState(CallState.done);
    await Future<void>.delayed(Duration.zero);
    await client.callReportV2Owner.capturedFrames();
    expect(nativeCalls.where((call) => call.method == 'beginCall').length, 1);
    final ends = nativeCalls
        .where((call) => call.method == 'submit')
        .expand((call) => (call.arguments as Map)['facts'] as List)
        .cast<Map>();
    expect(
        ends.where((fact) => fact['type'] == 'callEndedWithCause').length, 1);
    expect(ends.where((fact) => fact['type'] == 'callStarted').length, 1);
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
    expect(nativeCalls.last.method, 'shutdown');
    expect(nativeCalls.any((call) => call.method == 'shutdown'), isTrue);
  });

  test('app visibility follows the Android process lifecycle', () {
    expect(v2AppForeground(null), isNull);
    expect(v2AppForeground(AppLifecycleState.resumed), isTrue);
    expect(v2AppForeground(AppLifecycleState.inactive), isTrue);
    expect(v2AppForeground(AppLifecycleState.hidden), isFalse);
    expect(v2AppForeground(AppLifecycleState.paused), isFalse);
    expect(v2AppForeground(AppLifecycleState.detached), isFalse);
    expect(v2AppStateFact(true, AppLifecycleState.inactive), isNull);
    expect(v2AppStateFact(false, AppLifecycleState.paused), isNull);
    expect(v2AppStateFact(true, AppLifecycleState.hidden), isNotNull);
    // Unknown baseline: a foreground start is silent, a background one not.
    expect(v2AppStateFact(null, AppLifecycleState.resumed), isNull);
    expect(v2AppStateFact(null, AppLifecycleState.paused), isNotNull);
  });

  test('blocked native startup keeps SDK ingress bounded and counts losses',
      () async {
    final startup = Completer<String>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'configure') return startup.future;
      if (call.method == 'beginCall') return 'lease';
      if (call.method == 'capturedFrames') return <String>[];
      return null;
    });
    final owner =
        CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));
    final binding = owner.beginCall('same-call',
        outbound: false, iceServersCount: 2, customIceServers: false);
    for (var i = 0; i < 1000; i++) {
      binding.state(CallState.active);
    }
    expect(owner.droppedIngress, greaterThan(800));
    startup.complete('owner');
    await owner.capturedFrames();
    owner.shutdown();
    await owner.capturedFrames();
  });
  test(
      'replacement rejects stale Call and peer callbacks, terminal never lazily creates zombies',
      () async {
    final owner =
        CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));
    final first = owner.beginCall('same',
        outbound: true, iceServersCount: 2, customIceServers: false);
    await owner.capturedFrames();
    final oldPeer = first.peerCreated();
    final newPeer = first.peerCreated();
    first.stats(oldPeer, {'in.packetsReceived': 1000}, 1000, 'old');
    first.stats(newPeer, {'in.packetsReceived': 2}, 1000, 'new');
    await owner.capturedFrames();
    final replacement = owner.beginCall('same',
        outbound: true, iceServersCount: 2, customIceServers: false);
    first.state(CallState.active);
    first.stats(newPeer, {'in.packetsReceived': 9999}, 1000, 'stale');
    replacement.state(CallState.active);
    expect(replacement.beginEnd(), isTrue);
    expect(replacement.beginEnd(), isFalse);
    replacement.ended(
        reason: 'local_hangup',
        lastState: CallState.active,
        answered: true,
        durationMs: 1000);
    replacement.state(CallState.done);
    replacement.state(CallState.done);
    await owner.capturedFrames();
    expect(nativeCalls.where((c) => c.method == 'beginCall').length, 2);
    expect(
        (nativeCalls.where((c) => c.method == 'beginCall').last.arguments
            as Map)['replace'],
        isTrue);
    final facts = nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .cast<Map>();
    expect(facts.where((f) => f['type'] == 'stats').length, 1);
    // The replacement ends the old segment like the JS attach recovery
    // (network_lost NORMAL_CLEARING/16 sdk:attach-recovery) before its own
    // terminal fact.
    final endedFacts =
        facts.where((f) => f['type'] == 'callEndedWithCause').toList();
    expect(endedFacts, hasLength(2));
    expect(endedFacts.first['reason'], 'network_lost');
    expect(endedFacts.first['cause'], 'NORMAL_CLEARING');
    expect(endedFacts.first['cause_code'], 16);
    expect(endedFacts.first['last_state'], 'recovering');
    expect(endedFacts.first['initiator'], 'sdk:attach-recovery');
    expect(endedFacts.last['reason'], 'local_hangup');
    owner.shutdown();
    await owner.capturedFrames();
  });

  test(
      'overflowing auth transition fails closed and shutdown bypasses ordinary saturated ingress',
      () async {
    final startup = Completer<String>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      if (call.method == 'configure') return startup.future;
      return null;
    });
    final owner =
        CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));
    final call = owner.beginCall('full',
        outbound: true, iceServersCount: 2, customIceServers: false);
    for (var i = 0; i < 140; i++) {
      call.state(CallState.active);
    }
    owner.configureAnonymous();
    expect(owner.enabled, isFalse);
    startup.complete('owner');
    await owner.capturedFrames();
    expect(nativeCalls.where((c) => c.method == 'shutdown').length, 1);
    expect(nativeCalls.any((c) => c.method == 'configureSip'), isFalse);
  });
  test('terminal overflow fails closed instead of leaking a native call lease',
      () async {
    final blocked = Completer<Object?>();
    var blocking = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      if (call.method == 'configure') return 'owner';
      if (call.method == 'beginCall') return 'lease';
      if (call.method == 'capturedFrames') return <String>[];
      if (blocking && call.method == 'submit') return blocked.future;
      return null;
    });
    final owner =
        CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));
    final call = owner.beginCall('full-end',
        outbound: true, iceServersCount: 2, customIceServers: false);
    await owner.capturedFrames();
    blocking = true;
    for (var i = 0; i < 140; i++) {
      call.state(CallState.active);
    }
    expect(call.beginEnd(), isTrue);
    call.ended(
        reason: 'local_hangup',
        lastState: CallState.active,
        answered: true,
        durationMs: 1000);
    expect(owner.enabled, isFalse);
    blocked.complete(null);
    await owner.capturedFrames();
    expect(nativeCalls.where((c) => c.method == 'shutdown').length, 1);
  });
  test(
      'background visibility records facts without parking an active VoIP telemetry owner',
      () async {
    final owner =
        CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));
    // Flutter steps through inactive/hidden/paused for one move to the
    // background: only the visibility changes are reported.
    owner.didChangeAppLifecycleState(AppLifecycleState.resumed);
    owner.didChangeAppLifecycleState(AppLifecycleState.inactive);
    owner.didChangeAppLifecycleState(AppLifecycleState.hidden);
    owner.didChangeAppLifecycleState(AppLifecycleState.paused);
    owner.didChangeAppLifecycleState(AppLifecycleState.hidden);
    owner.didChangeAppLifecycleState(AppLifecycleState.inactive);
    owner.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await owner.capturedFrames();
    expect(
        nativeCalls.any((c) => c.method == 'suspend' || c.method == 'resume'),
        isFalse);
    final facts = nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .cast<Map>();
    final appStates = facts.where((f) => f['type'] == 'appState').toList();
    expect(appStates.map((f) => f['state']), ['background', 'foreground']);
    expect(appStates.map((f) => (f['extra'] as Map)['trigger']),
        ['hidden', 'inactive']);
    expect((appStates.last['fields'] as Map)['previous_state'], 'background');
    // The visible baseline (seeded at attach or first observed) is the first
    // move's previous_state.
    expect((appStates.first['fields'] as Map)['previous_state'], 'foreground');
    owner.shutdown();
    await owner.capturedFrames();
  });

  test(
      'terminal event captures timestamp duration and answered before delayed final stats',
      () async {
    final socket = _Socket();
    final client =
        _ConnectedClient(const CallReportV2Options(captureOnly: true))
          ..txSocket = socket;
    final handler = CallHandler((_) {}, null);
    final call = Call(socket, client, 'session', '', '', handler, () {}, false)
      ..callId = 'delayed-end';
    handler.call = call;
    final peer = _DelayedFinalPeer(socket, client);
    call.peerConnection = peer;
    handler.changeState(CallState.ringing);
    await client.callReportV2Owner.capturedFrames();
    handler.changeState(CallState.done);
    final afterTerminal = DateTime.now().toUtc();
    peer.duration = 9999;
    handler.changeState(
        CallState.active); // stale late callback must not change answered.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    peer.finished.complete();
    await Future<void>.delayed(Duration.zero);
    await client.callReportV2Owner.capturedFrames();
    final facts = nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .cast<Map>();
    final ended = facts.singleWhere((f) => f['type'] == 'callEndedWithCause');
    expect(ended['duration_ms'], 1000);
    expect(ended['answered'], isFalse);
    expect(DateTime.parse(ended['timestamp'] as String).isAfter(afterTerminal),
        isFalse);
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test(
      'explicit logout parks telemetry and reauthentication replaces credentials before resume',
      () async {
    final client =
        _ConnectedClient(const CallReportV2Options(captureOnly: true))
          ..txSocket = _Socket();
    client.callReportV2Owner.configureSip('initial', 'old-secret');
    await client.callReportV2Owner.capturedFrames();
    nativeCalls.clear();
    client.disconnect();
    client.callReportV2Owner.configureToken('new-token');
    await client.callReportV2Owner.capturedFrames();
    expect(
        nativeCalls
            .where((c) => c.method != 'capturedFrames' && c.method != 'submit')
            .map((c) => c.method),
        ['suspend', 'signalingContext', 'configureToken', 'resume']);
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test('failed final stats still terminates the native lease exactly once',
      () async {
    final socket = _Socket();
    final client =
        _ConnectedClient(const CallReportV2Options(captureOnly: true))
          ..txSocket = socket;
    final handler = CallHandler((_) {}, null);
    final call = Call(socket, client, 'session', '', '', handler, () {}, false)
      ..callId = 'failed-final';
    handler.call = call;
    final peer = _DelayedFinalPeer(socket, client);
    call.peerConnection = peer;
    handler.changeState(CallState.active);
    await client.callReportV2Owner.capturedFrames();
    handler.changeState(CallState.done);
    peer.finished.completeError(StateError('stats unavailable'));
    await Future<void>.delayed(Duration.zero);
    await client.callReportV2Owner.capturedFrames();
    final facts = nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .cast<Map>();
    expect(facts.where((f) => f['type'] == 'callEndedWithCause').length, 1);
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test(
      'real signaling websocket forwards original frame and connection facts without changing delivery',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final received = Completer<String>();
    WebSocket? accepted;
    server.listen((request) async {
      accepted = await WebSocketTransformer.upgrade(request);
      accepted!.listen((frame) {
        if (!received.isCompleted) received.complete(frame as String);
        accepted!.add('{"jsonrpc":"2.0","method":"verto.ping"}');
      });
    });
    final owner = CallReportV2Owner(
        'fixture', const CallReportV2Options(captureOnly: true));
    final socket = TxSocket('ws://127.0.0.1:${server.port}')
      ..callReportV2Owner = owner;
    final opened = Completer<void>(), echoed = Completer<String>();
    socket.onOpen = () => opened.complete();
    socket.onMessage = (frame) {
      if (!echoed.isCompleted) echoed.complete(frame as String);
    };
    socket.onClose = (_, __) {};
    try {
      socket.connect();
      await opened.future.timeout(const Duration(seconds: 3));
      const frame =
          '{"jsonrpc":"2.0","method":"login","params":{"passwd":"synthetic-secret"}}';
      socket.send(frame);
      expect(await received.future.timeout(const Duration(seconds: 3)), frame);
      expect(await echoed.future.timeout(const Duration(seconds: 3)),
          contains('verto.ping'));
      socket.close();
      await owner.capturedFrames();
      final facts = nativeCalls
          .where((c) => c.method == 'submit')
          .expand((c) => (c.arguments as Map)['facts'] as List)
          .cast<Map>();
      // sdk_created waits for the environment to settle; this owner never
      // sets one and never logs in, so it stays held.
      expect(
          facts.where((f) => f['type'] != 'logEntry').map((f) => f['type']), [
        'socketStarting',
        'socketOpened',
        'signalingFrame',
        'signalingFrame',
        'socketClosed'
      ]);
      expect(
          facts
              .where((f) => f['type'] == 'signalingFrame')
              .map((f) => f['outbound']),
          [true, false]);
      expect(facts.last['byClient'], true);
    } finally {
      socket.close();
      owner.shutdown();
      await owner.capturedFrames();
      await accepted?.close();
      await server.close(force: true);
    }
  });
  test(
      'console mirroring is instance scoped and unowned global logs are not broadcast',
      () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      if (call.method == 'configure')
        return (call.arguments as Map)['nativeClientKey'];
      if (call.method == 'capturedFrames') return <String>[];
      return null;
    });
    final first = CallReportV2Owner('test',
        const CallReportV2Options(nativeClientKey: 'first', captureOnly: true));
    final second = CallReportV2Owner(
        'test',
        const CallReportV2Options(
            nativeClientKey: 'second', captureOnly: true));
    GlobalLogger(onReport: first.consoleLog).i('first-client-only');
    GlobalLogger(onReport: second.consoleLog).w('second-client-only');
    GlobalLogger().i('unowned-global');
    await first.capturedFrames();
    await second.capturedFrames();
    final submitted = nativeCalls
        .where((c) => c.method == 'submit')
        .map((c) => c.arguments as Map);
    final firstLogs = submitted
        .where((a) => a['session'] == 'first')
        .expand((a) => a['facts'] as List)
        .cast<Map>()
        .where((f) => f['type'] == 'logEntry');
    final secondLogs = submitted
        .where((a) => a['session'] == 'second')
        .expand((a) => a['facts'] as List)
        .cast<Map>()
        .where((f) => f['type'] == 'logEntry');
    expect(firstLogs.map((f) => f['message']), ['first-client-only']);
    expect(firstLogs.map((f) => f['level']), ['info']);
    expect(secondLogs.map((f) => f['message']), ['second-client-only']);
    expect(secondLogs.map((f) => f['level']), ['warn']);
    first.shutdown();
    second.shutdown();
    await first.capturedFrames();
    await second.capturedFrames();
  });
  test(
      'malformed and oversized host observations do not stop the native reporting owner',
      () async {
    final owner =
        CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));
    for (final frame in [
      'not-json',
      '[1,2]',
      '"primitive"',
      '{"oversize":"${'x' * (64 * 1024)}"}'
    ]) {
      owner.signalingFrame(frame, outbound: false);
    }
    owner.consoleLog('info', '🦄' * (16 * 1024));
    owner.signalingFrame('{"jsonrpc":"2.0","method":"verto.ping"}',
        outbound: false);
    await owner.capturedFrames();
    expect(owner.enabled, true);
    final facts = nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .cast<Map>();
    expect(facts.where((f) => f['type'] == 'signalingFrame').length, 1);
    expect(facts.where((f) => f['type'] == 'logEntry'), isEmpty);
    owner.shutdown();
    await owner.capturedFrames();
  });
  test(
      'existing latency measurements accumulate on the call binding '
      'and leave as one call_timings host event', () async {
    final client =
        _ConnectedClient(const CallReportV2Options(captureOnly: true));
    final handler = CallHandler((_) {}, null);
    final call =
        Call(client.txSocket, client, 'session', '', '', handler, () {}, false)
          ..callId = 'timed';
    handler.call = call;
    client.calls['timed'] = call;
    client.latencyTracker.startCallTracking('timed');
    client.latencyTracker.markCallMilestone('timed', 'peer_connection_created');
    client.latencyTracker.markCallMilestone('timed', 'ice_gathering_started');
    await client.callReportV2Owner.capturedFrames();
    final facts = nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .cast<Map>();
    // Marks accumulate on the binding; no per-milestone facts leave until the
    // one call_timings emission.
    expect(facts.where((f) => f['type'] == 'callTiming'), isEmpty);
    expect(
        facts.where(
            (f) => f['type'] == 'hostEvent' && f['event'] == 'call_timings'),
        isEmpty);
    client.dispose();
    await client.callReportV2Owner.capturedFrames();
  });

  test(
      'flushShutdown waits for a stalled drain, then submits queued facts before shutdown',
      () async {
    final stalled = Completer<String>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      if (call.method == 'configure') return stalled.future;
      return switch (call.method) {
        'beginCall' => 'native-call-lease',
        'capturedFrames' => <String>[],
        _ => null
      };
    });
    final owner =
        CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));
    final lease = owner.beginCall('flush-call',
        outbound: true, iceServersCount: 2, customIceServers: false);
    // Enqueue while the native owner startup is still stalled so the queued
    // fact can only reach the transport after the stall is released.
    lease.ended(
        reason: 'local_hangup',
        lastState: CallState.active,
        answered: true,
        durationMs: 1000);
    final flush = owner.flushShutdown(maxWait: const Duration(seconds: 3));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(nativeCalls.where((c) => c.method == 'submit'), isEmpty);
    expect(nativeCalls.where((c) => c.method == 'shutdown'), isEmpty);
    stalled.complete('native-owner');
    await flush;
    await pumpEventQueue();
    final submitted = nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .cast<Map>();
    expect(submitted.where((f) => f['type'] == 'callEndedWithCause').length, 1);
    expect(nativeCalls.where((c) => c.method == 'shutdown').length, 1);
  });

  test(
      'flushShutdown gives up after its deadline and shuts the owner down anyway',
      () async {
    final stalled = Completer<String>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      if (call.method == 'configure') return stalled.future;
      return switch (call.method) {
        'beginCall' => 'native-call-lease',
        'capturedFrames' => <String>[],
        _ => null
      };
    });
    final owner =
        CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));
    final lease = owner.beginCall('flush-call',
        outbound: true, iceServersCount: 2, customIceServers: false);
    lease.ended(
        reason: 'local_hangup',
        lastState: CallState.active,
        answered: true,
        durationMs: 1000);
    final flush =
        owner.flushShutdown(maxWait: const Duration(milliseconds: 60));
    await flush;
    // The owner is shut down (new facts are rejected) even though the drain
    // never got to run its queued operation.
    expect(owner.enabled, isFalse);
    stalled.complete('native-owner');
    await owner.capturedFrames();
  });

  test('a failed V2 submission is retried when the transport recovers',
      () async {
    var failSubmit = 2;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      if (call.method == 'configure') return 'native-owner';
      if (call.method == 'submit' && failSubmit-- > 0) {
        throw PlatformException(code: 'call_report_v2', message: 'down');
      }
      return null;
    });
    final owner =
        CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));
    owner.pushObservation(TelnyxV2Fact.pushRegistration(
        state: 'token_available',
        observationSource: 'sdk_entry',
        provider: 'fcm'));
    // Two failed attempts cost two retry delays (~4s); the third succeeds.
    await Future<void>.delayed(const Duration(seconds: 5));
    expect(owner.rejectedOperations, 0,
        reason: 'a transient transport failure must not reject the fact');
    final submits = nativeCalls.where((c) => c.method == 'submit').toList();
    expect(
      submits,
      hasLength(3),
      reason: 'the first attempts fail, the last one succeeds',
    );
    final submitted = (submits.last.arguments as Map)['facts'] as List;
    expect(submitted.single['type'], 'pushRegistration');
    owner.shutdown();
    await owner.capturedFrames();
  });
}
