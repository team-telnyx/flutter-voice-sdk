import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_flutter_webrtc/view/telnyx_client_view_model.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/model/call_state.dart';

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
            _ => null,
          };
        });
  });

  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  Future<List<Map>> submittedFacts() async {
    await Future<void>.delayed(Duration.zero);
    return nativeCalls
        .where((call) => call.method == 'submit')
        .expand((call) => (call.arguments as Map)['facts'] as List)
        .cast<Map>()
        .toList();
  }

  List<Map> hostUiEndActions(List<Map> facts) => facts
      .where(
        (fact) =>
            fact['type'] == 'callAction' &&
            fact['action'] == 'end' &&
            fact['observationSource'] == 'host_ui',
      )
      .toList();

  (TelnyxClientViewModel, Call) vmWithCallInState(CallState state) {
    final viewModel = TelnyxClientViewModel();
    final call = Call(
      viewModel.telnyxClient.txSocket,
      viewModel.telnyxClient,
      viewModel.telnyxClient.sessid,
      '',
      '',
      CallHandler((_) {}, null),
      () {},
      false,
    )..callId = 'call-1';
    call
      ..callHandler.call = call
      ..callState = state;
    viewModel.telnyxClient.calls['call-1'] = call;
    return (viewModel, call);
  }

  test('reports the CallKit end while the call is live', () async {
    final (viewModel, call) = vmWithCallInState(CallState.active);

    expect(viewModel.shouldReportAndroidCallKitEnd('call-1'), isTrue);
    expect(viewModel.shouldReportAndroidCallKitEnd(null), isFalse);
    expect(viewModel.shouldReportAndroidCallKitEnd('call-2'), isFalse);

    viewModel.endCall();
    final facts = await submittedFacts();

    expect(hostUiEndActions(facts), hasLength(1));
    viewModel.telnyxClient.dispose();
    await viewModel.telnyxClient.callReportV2Owner.capturedFrames();
  });

  test(
    'reports the CallKit end exactly once across plugin re-emission',
    () async {
      final (viewModel, call) = vmWithCallInState(CallState.active);

      viewModel.endCall();
      // The SDK teardown marks the call done; flutter_callkit_incoming then
      // re-emits actionCallEnded for the torn-down call, and that plugin
      // event carries no user intent.
      call.callHandler.changeState(CallState.done);
      expect(viewModel.shouldReportAndroidCallKitEnd('call-1'), isFalse);
      viewModel.endCall();
      final facts = await submittedFacts();

      expect(hostUiEndActions(facts), hasLength(1));
      viewModel.telnyxClient.dispose();
      await viewModel.telnyxClient.callReportV2Owner.capturedFrames();
    },
  );

  test('does not report the CallKit end for a call already done', () async {
    final (viewModel, call) = vmWithCallInState(CallState.active);
    call.callHandler.changeState(CallState.done);

    expect(viewModel.shouldReportAndroidCallKitEnd('call-1'), isFalse);

    viewModel.endCall();
    final facts = await submittedFacts();

    expect(hostUiEndActions(facts), isEmpty);
    viewModel.telnyxClient.dispose();
    await viewModel.telnyxClient.callReportV2Owner.capturedFrames();
  });

  test('does not report the CallKit end when no call is attached', () async {
    final viewModel = TelnyxClientViewModel();

    expect(viewModel.shouldReportAndroidCallKitEnd('call-1'), isFalse);
    expect(viewModel.shouldReportAndroidCallKitEnd(null), isFalse);

    viewModel.endCall();
    final facts = await submittedFacts();

    expect(hostUiEndActions(facts), isEmpty);
    viewModel.telnyxClient.dispose();
    await viewModel.telnyxClient.callReportV2Owner.capturedFrames();
  });
}
