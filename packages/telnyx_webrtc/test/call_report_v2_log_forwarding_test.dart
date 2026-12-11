import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'package:telnyx_webrtc/utils/logging/global_logger.dart';

/// OVN-FLP-2: forwarded SDK log lines leave as categorized `logs` events with
/// the shared level vocabulary, under a 16 KiB per-line size cap and a
/// 50 lines/s (burst 100) token-bucket rate cap that summarizes its drops.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final nativeCalls = <MethodCall>[];

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      return switch (call.method) {
        'configure' => 'native-owner',
        'capturedFrames' => <String>[],
        _ => null,
      };
    });
  });

  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  List<Map> logFacts() => nativeCalls
      .where((c) => c.method == 'submit')
      .expand((c) => (c.arguments as Map)['facts'] as List)
      .whereType<Map>()
      .where((f) => f['type'] == 'logEntry')
      .toList();

  CallReportV2Owner logOwner(String id) {
    final owner = CallReportV2Owner(
      'test',
      CallReportV2Options(captureOnly: true, sdkInstanceId: id),
    );
    addTearDown(owner.shutdown);
    return owner;
  }

  test('maps the SDK logger levels onto the shared vocabulary', () async {
    final owner = logOwner('instance-log-levels');
    const expected = {
      'trace': 'debug',
      'verbose': 'debug',
      'debug': 'debug',
      'info': 'info',
      'warn': 'warn',
      'warning': 'warn',
      'error': 'error',
    };
    for (final level in expected.keys) {
      owner.consoleLog(level, 'level-$level message');
    }
    owner.consoleLog('verto', 'never mapped');
    owner.consoleLog('none', 'never mapped');
    owner.consoleLog('fatal', 'never mapped');
    await pumpEventQueue();
    final facts = logFacts();
    expect(facts, hasLength(expected.length));
    expect(facts.map((f) => f['level']).toList(), expected.values.toList());
    expect(facts.map((f) => f['message']).toList(),
        [for (final level in expected.keys) 'level-$level message']);
  });

  test('forwards SDK warnings and errors at their logger level', () async {
    final owner = logOwner('instance-log-warning');
    GlobalLogger(onReport: owner.consoleLog).w('degraded connection');
    GlobalLogger(onReport: owner.consoleLog).e('media failed');
    GlobalLogger(onReport: owner.consoleLog).i('connected');
    GlobalLogger(onReport: owner.consoleLog).d('internal detail');
    await pumpEventQueue();
    final levels = [for (final f in logFacts()) f['level']];
    expect(levels, ['warn', 'error', 'info', 'debug']);
  });

  test('skips oversized lines instead of truncating them', () async {
    final owner = logOwner('instance-log-size');
    owner.consoleLog('info', 'x' * (16 * 1024 + 1));
    owner.consoleLog('info', 'x' * (16 * 1024));
    await pumpEventQueue();
    final messages = [for (final f in logFacts()) f['message'] as String];
    expect(messages, hasLength(1));
    expect(messages.single.length, 16 * 1024);
  });

  test('rate cap drops beyond the burst and summarizes on refill', () async {
    final owner = logOwner('instance-log-rate');
    for (var i = 0; i < 120; i++) {
      owner.consoleLog('info', 'flood $i');
    }
    final duringBurst = logFacts();
    expect(duringBurst, hasLength(100));
    expect(
        duringBurst
            .every((f) => (f['message'] as String).startsWith('flood')),
        isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    owner.consoleLog('info', 'after the refill');
    await pumpEventQueue();
    final summaries = logFacts()
        .where((f) => (f['message'] as String).startsWith('V2 log rate cap'))
        .toList();
    expect(summaries, hasLength(1));
    expect(summaries.single['level'], 'info');
    expect(summaries.single['message'], 'V2 log rate cap: dropped 20 lines');
    expect(
      logFacts().where((f) => f['message'] == 'after the refill'),
      hasLength(1),
    );
  });
}
