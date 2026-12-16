import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

/// An ICE-gathering burst (one trickle candidate frame plus several log lines
/// per candidate) must not cost the frames that close it: a trickle answer's
/// `telnyx_rtc.endOfCandidates` was sent on the wire but never mirrored,
/// because forwarded log lines had filled the bounded ingress queue.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final submits = <List<Map>>[];
  Completer<String>? startup;

  setUp(() {
    submits.clear();
    startup = Completer<String>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'configure') return startup!.future;
      if (call.method == 'beginCall') return 'lease';
      if (call.method == 'capturedFrames') return <String>[];
      if (call.method == 'submit') {
        submits.add(((call.arguments as Map)['facts'] as List).cast<Map>());
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  String frame(String method) => jsonEncode({
        'jsonrpc': '2.0',
        'id': method,
        'method': method,
        'params': {
          'dialogParams': {'callID': 'call-1'},
        },
      });

  List<Map> facts() => submits.expand((batch) => batch).toList();

  test('a structured fact takes the slot of a queued log line when full',
      () async {
    final owner = CallReportV2Owner('test', const CallReportV2Options());
    owner.logRateCap = V2LogRateCap(capacity: 100000, perSecond: 100000);
    for (var i = 0; i < 200; i++) {
      owner.consoleLog('info', 'burst line $i');
    }
    final droppedBefore = owner.droppedIngress;
    expect(droppedBefore, greaterThan(0));
    owner.signalingFrame(frame('telnyx_rtc.endOfCandidates'), outbound: true);
    expect(owner.droppedIngress, droppedBefore + 1);
    startup!.complete('owner');
    await owner.capturedFrames();

    final all = facts();
    final frames = all.where((f) => f['type'] == 'signalingFrame').toList();
    expect(frames, hasLength(1));
    expect(frames.single['text'], contains('telnyx_rtc.endOfCandidates'));
    // The frame keeps its place after the surviving log lines.
    expect(all.last['type'], 'signalingFrame');
    final logs = all.where((f) => f['type'] == 'logEntry').toList();
    // The drain holds line 0 in flight; the oldest queued line yields.
    final messages = logs.map((f) => f['message']).toList();
    expect(messages, contains('burst line 0'));
    expect(messages, isNot(contains('burst line 1')));
    owner.shutdown();
  });

  test('log lines never evict each other or a structured fact', () async {
    final owner = CallReportV2Owner('test', const CallReportV2Options());
    owner.logRateCap = V2LogRateCap(capacity: 100000, perSecond: 100000);
    for (var i = 0; i < 200; i++) {
      owner.signalingFrame(frame('telnyx_rtc.candidate'), outbound: true);
    }
    expect(owner.droppedIngress, greaterThan(0));
    final droppedBefore = owner.droppedIngress;
    owner.consoleLog('info', 'late line');
    owner.signalingFrame(frame('telnyx_rtc.endOfCandidates'), outbound: true);
    expect(owner.droppedIngress, droppedBefore + 2);
    startup!.complete('owner');
    await owner.capturedFrames();
    final all = facts();
    expect(all.where((f) => f['type'] == 'logEntry'), isEmpty);
    expect(
        all.where((f) =>
            f['type'] == 'signalingFrame' &&
            '${f['text']}'.contains('endOfCandidates')),
        isEmpty);
    owner.shutdown();
  });

  test('queued plain facts leave in ordered bridge batches', () async {
    final owner = CallReportV2Owner('test', const CallReportV2Options());
    owner.logRateCap = V2LogRateCap(capacity: 100000, perSecond: 100000);
    for (var i = 0; i < 120; i++) {
      owner.consoleLog('info', 'line $i');
    }
    startup!.complete('owner');
    await owner.capturedFrames();
    final lines = facts()
        .where((f) => f['type'] == 'logEntry')
        .map((f) => f['message'])
        .toList();
    expect(lines, [for (var i = 0; i < 120; i++) 'line $i']);
    expect(submits.length, lessThan(10));
    expect(submits.every((batch) => batch.length <= 50), isTrue);
    owner.shutdown();
  });

  test('a refused batch falls back to one fact per submit', () async {
    var refuse = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'configure') return startup!.future;
      if (call.method == 'capturedFrames') return <String>[];
      if (call.method == 'submit') {
        final batch = ((call.arguments as Map)['facts'] as List).cast<Map>();
        if (batch.length > 1 && refuse) {
          refuse = false;
          throw PlatformException(code: 'bad', message: 'one bad fact');
        }
        submits.add(batch);
      }
      return null;
    });
    final owner = CallReportV2Owner('test', const CallReportV2Options());
    owner.logRateCap = V2LogRateCap(capacity: 100000, perSecond: 100000);
    for (var i = 0; i < 3; i++) {
      owner.consoleLog('info', 'line $i');
    }
    startup!.complete('owner');
    await owner.capturedFrames();
    expect(submits.map((batch) => batch.length), [1, 1, 1]);
    expect(facts().map((f) => f['message']), ['line 0', 'line 1', 'line 2']);
    owner.shutdown();
  });
}
