import 'package:flutter_test/flutter_test.dart';
import 'package:telnyx_flutter_webrtc/utils/android_callkit_surface_reporting.dart';

void main() {
  group('AndroidCallKitSurfaceReporting.shouldReportDecline', () {
    test('reports a decline for a call that is still ringing', () {
      expect(
        AndroidCallKitSurfaceReporting.shouldReportDecline(
          declinedCallId: 'call-1',
          ringingCallId: 'call-1',
          answeredCallId: null,
          ignoreCallKitEvent: false,
        ),
        isTrue,
      );
    });

    test('does not report a decline for the call that was answered', () {
      expect(
        AndroidCallKitSurfaceReporting.shouldReportDecline(
          declinedCallId: 'call-1',
          ringingCallId: null,
          answeredCallId: 'call-1',
          ignoreCallKitEvent: false,
        ),
        isFalse,
      );
    });

    test('does not report a decline for a call ended locally', () {
      expect(
        AndroidCallKitSurfaceReporting.shouldReportDecline(
          declinedCallId: 'call-1',
          ringingCallId: null,
          answeredCallId: 'call-1',
          ignoreCallKitEvent: false,
        ),
        isFalse,
      );
    });

    test('reports a decline when no current call matches the event id', () {
      expect(
        AndroidCallKitSurfaceReporting.shouldReportDecline(
          declinedCallId: 'call-2',
          ringingCallId: null,
          answeredCallId: 'call-1',
          ignoreCallKitEvent: false,
        ),
        isTrue,
      );
    });

    test('reports a decline when the event carries no call id', () {
      expect(
        AndroidCallKitSurfaceReporting.shouldReportDecline(
          declinedCallId: null,
          ringingCallId: null,
          answeredCallId: 'call-1',
          ignoreCallKitEvent: false,
        ),
        isTrue,
      );
    });

    test('never reports a decline suppressed by the stale-event guard', () {
      expect(
        AndroidCallKitSurfaceReporting.shouldReportDecline(
          declinedCallId: 'call-1',
          ringingCallId: 'call-1',
          answeredCallId: null,
          ignoreCallKitEvent: true,
        ),
        isFalse,
      );
    });
  });
}
