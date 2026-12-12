import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_kmp/telnyx_kmp.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/model/call_termination_reason.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final nativeCalls = <MethodCall>[];
  setUp(() {
    SharedPreferences.setMockInitialValues({});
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
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      channel,
      null,
    ),
  );

  CallTerminationReason cause(String? name, {int? code, int? sip}) =>
      CallTerminationReason(
        cause: name,
        causeCode: code,
        sipCode: sip,
      );

  V2CallEndReason classify({
    String reason = 'remote_hangup',
    CallTerminationReason? termination,
    bool answered = false,
    bool outbound = false,
  }) =>
      CallReportV2Owner.classifyEndReason(
        reason: reason,
        termination: termination,
        answered: answered,
        outbound: outbound,
      );

  test('network_lost and failed pass through like the JS SDK', () {
    expect(classify(reason: 'network_lost'), V2CallEndReason.networkLost);
    expect(classify(reason: 'failed'), V2CallEndReason.failed);
  });

  test('answered local hangup stays local_hangup', () {
    expect(
      classify(
        reason: 'local_hangup',
        answered: true,
        outbound: true,
        termination: cause(
          'NORMAL_CLEARING',
          code: 16,
          sip: 200,
        ),
      ),
      V2CallEndReason.localHangup,
    );
    expect(
      classify(
        reason: 'local_hangup',
        answered: true,
        outbound: false,
      ),
      V2CallEndReason.localHangup,
    );
  });

  test('unanswered local hangup splits rejected and cancelled', () {
    expect(
      classify(
        reason: 'local_hangup',
        answered: false,
        outbound: false,
      ),
      V2CallEndReason.rejected,
    );
    expect(
      classify(
        reason: 'local_hangup',
        answered: false,
        outbound: true,
      ),
      V2CallEndReason.cancelled,
    );
  });

  test('remote busy causes map to busy', () {
    for (final termination in [
      cause('USER_BUSY', code: 17),
      cause('USER_BUSY', sip: 486),
      cause('USER_BUSY', sip: 600),
      cause('UNKNOWN_CAUSE', code: 17, sip: 486),
    ]) {
      expect(
        classify(termination: termination, outbound: true),
        V2CallEndReason.busy,
        reason: 'termination: $termination',
      );
    }
  });

  test('remote CALL_REJECTED_BUSY maps to busy', () {
    expect(
      classify(termination: cause('CALL_REJECTED_BUSY', code: 17)),
      V2CallEndReason.busy,
    );
    expect(
      classify(termination: cause('CALL_REJECTED_BUSY', sip: 486)),
      V2CallEndReason.busy,
    );
  });

  test('remote no-answer causes map to no_answer', () {
    for (final termination in [
      cause('NO_ANSWER'),
      cause('NO_USER_RESPONSE', code: 18),
      cause('USER_ALERTING_NO_ANSWER', code: 19),
      cause('ORIGINATOR_CANCEL_TIMEOUT', code: 487, sip: 408),
      cause('NO_USER_RESPONSE', sip: 480),
      cause('NO_USER_RESPONSE', sip: 408),
    ]) {
      expect(
        classify(termination: termination, outbound: true),
        V2CallEndReason.noAnswer,
        reason: 'termination: $termination',
      );
    }
  });

  test('remote CALL_REJECTED and 603 stay remote_hangup like JS', () {
    expect(
      classify(termination: cause('CALL_REJECTED', code: 21)),
      V2CallEndReason.remoteHangup,
    );
    expect(
      classify(termination: cause('CALL_REJECTED', sip: 603)),
      V2CallEndReason.remoteHangup,
    );
  });

  test('remote ends without a recognizable cause stay remote_hangup', () {
    expect(
      classify(termination: cause('NORMAL_CLEARING', code: 16, sip: 200)),
      V2CallEndReason.remoteHangup,
    );
    expect(classify(termination: null), V2CallEndReason.remoteHangup);
    expect(
      classify(reason: 'unknown', termination: null),
      V2CallEndReason.remoteHangup,
    );
  });

  test('remote 487 ORIGINATOR_CANCEL stays remote_hangup like JS', () {
    expect(
      classify(termination: cause('ORIGINATOR_CANCEL', code: 487, sip: 487)),
      V2CallEndReason.remoteHangup,
    );
  });

  test('the sip reason phrase travels with the call_ended fact', () async {
    final owner =
        CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));
    final call = owner.beginCall(
      'sip-reason-call',
      outbound: true,
      iceServersCount: 2,
      customIceServers: false,
    );
    await owner.capturedFrames();
    expect(call.beginEnd(), isTrue);
    call.ended(
      reason: 'remote_hangup',
      lastState: CallState.ringing,
      answered: false,
      durationMs: 0,
      termination: const CallTerminationReason(
        cause: 'CALL_REJECTED',
        causeCode: 21,
        sipCode: 603,
        sipReason: 'Call rejected',
      ),
    );
    await owner.capturedFrames();
    final facts = nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .cast<Map>()
        .where((f) => f['type'] == 'callEndedWithCause');
    expect(facts.single['sip_reason'], 'Call rejected');
    owner.shutdown();
    await owner.capturedFrames();
  });

  test('ended observations carry the classified reason on the fact', () async {
    final owner =
        CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));
    final call = owner.beginCall(
      'busy-fact-call',
      outbound: true,
      iceServersCount: 2,
      customIceServers: false,
    );
    await owner.capturedFrames();
    expect(call.beginEnd(), isTrue);
    call.ended(
      reason: 'remote_hangup',
      lastState: CallState.active,
      answered: false,
      durationMs: 0,
      termination: cause(
        'USER_BUSY',
        code: 17,
        sip: 486,
      ),
      initiator: 'remote:telnyx_rtc.bye',
    );
    await owner.capturedFrames();
    final facts = nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .cast<Map>()
        .where((f) => f['type'] == 'callEndedWithCause');
    expect(facts.single['reason'], 'busy');
    expect(facts.single['answered'], isFalse);
    expect(facts.single['cause'], 'USER_BUSY');
    expect(facts.single['cause_code'], 17);
    expect(facts.single['sip_code'], 486);
    expect(facts.single['initiator'], 'remote:telnyx_rtc.bye');
    owner.shutdown();
    await owner.capturedFrames();
  });

  test('inbound decline reports rejected', () async {
    final owner =
        CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));
    final call = owner.beginCall(
      'decline-fact-call',
      outbound: false,
      iceServersCount: 2,
      customIceServers: false,
    );
    await owner.capturedFrames();
    expect(call.beginEnd(), isTrue);
    call.ended(
      reason: 'local_hangup',
      lastState: CallState.ringing,
      answered: false,
      durationMs: 0,
      initiator: 'app:call.hangup',
    );
    await owner.capturedFrames();
    final facts = nativeCalls
        .where((c) => c.method == 'submit')
        .expand((c) => (c.arguments as Map)['facts'] as List)
        .cast<Map>()
        .where((f) => f['type'] == 'callEndedWithCause');
    expect(facts.single['reason'], 'rejected');
    expect(facts.single['initiator'], 'app:call.hangup');
    owner.shutdown();
    await owner.capturedFrames();
  });
}
