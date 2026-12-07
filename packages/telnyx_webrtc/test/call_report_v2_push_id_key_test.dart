import 'package:flutter_test/flutter_test.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

void main() {
  CallReportV2Owner owner() =>
      CallReportV2Owner('test', const CallReportV2Options(captureOnly: true));

  test('an id adopted by call id is reused when resolved with a voice sdk id', () {
    final o = owner();
    o.adoptPushId(pushId: 'receipt-id', callId: 'call-1');
    expect(o.pushIdFor(voiceSdkId: 'vsdk-1', callId: 'call-1'), 'receipt-id');
    expect(o.pushIdFor(callId: 'call-1'), 'receipt-id');
  });

  test('an id adopted with both keys is reused by call id alone', () {
    final o = owner();
    o.adoptPushId(pushId: 'receipt-id', voiceSdkId: 'vsdk-1', callId: 'call-1');
    expect(o.pushIdFor(callId: 'call-1'), 'receipt-id');
  });

  test('a minted id stays stable across keys for the same call', () {
    final o = owner();
    final minted = o.pushIdFor(voiceSdkId: 'vsdk-2', callId: 'call-2');
    expect(o.pushIdFor(callId: 'call-2'), minted);
    expect(o.pushIdFor(voiceSdkId: 'vsdk-2', callId: 'call-2'), minted);
  });

  test('different calls keep different ids', () {
    final o = owner();
    final a = o.pushIdFor(callId: 'call-a');
    final b = o.pushIdFor(callId: 'call-b');
    expect(a, isNot(b));
  });
}
