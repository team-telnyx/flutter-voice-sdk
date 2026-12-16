import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';

class _Socket extends TxSocket {
  _Socket() : super('wss://example.test');
  @override
  void send(dynamic value) {}
  @override
  void close() {}
}

class _ConnectedClient extends TelnyxClient {
  _ConnectedClient(CallReportV2Options options)
      : super(
            connectivityChanges: () => const Stream.empty(),
            callReportV2: options);
}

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
  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  group('environmentForSignalingHost', () {
    test('the DEV signaling host reports development', () {
      expect(
        CallReportV2Owner.environmentForSignalingHost(
            'wss://rtcdev.telnyx.com:443'),
        'development',
      );
      expect(
        CallReportV2Owner.environmentForSignalingHost(
            'rtcdev.telnyx.com'),
        'development',
      );
    });

    test('production hosts and unknown values report production', () {
      expect(
        CallReportV2Owner.environmentForSignalingHost(
            'wss://rtc.telnyx.com:443'),
        'production',
      );
      expect(
        CallReportV2Owner.environmentForSignalingHost(
            'wss://region.rtc.telnyx.com:443'),
        'production',
      );
      expect(CallReportV2Owner.environmentForSignalingHost(null), 'production');
    });

    test('an explicit non-default environment wins over host derivation', () {
      expect(
        const CallReportV2Options(environment: 'development')
            .resolvedEnvironment('wss://rtc.telnyx.com:443'),
        'development',
      );
      // The default value is indistinguishable from an explicit
      // `production`, so the DEV host derivation applies either way.
      expect(
        const CallReportV2Options(environment: 'production')
            .resolvedEnvironment('wss://rtcdev.telnyx.com:443'),
        'development',
      );
      expect(
        const CallReportV2Options().resolvedEnvironment(null),
        'production',
      );
    });

    test('a client reports the environment derived from its signaling host',
        () async {
      final client = _ConnectedClient(const CallReportV2Options(
          captureOnly: true, sdkInstanceId: 'env-client'));
      final configure = nativeCalls.firstWhere((c) => c.method == 'configure');
      expect((configure.arguments as Map)['environment'], 'production');
      client.dispose();
      await client.callReportV2Owner.capturedFrames();
    });

    test('sdk_created waits for the settled environment and flushes once',
        () async {
      final owner = CallReportV2Owner(
          'fixture', const CallReportV2Options(captureOnly: true));
      await owner.capturedFrames();
      final firstConfigure =
          nativeCalls.firstWhere((c) => c.method == 'configure');
      expect((firstConfigure.arguments as Map)['environment'], 'production');
      expect(
        nativeCalls
            .where((c) => c.method == 'submit')
            .expand((c) => (c.arguments as Map)['facts'] as List)
            .where((fact) => (fact as Map)['type'] == 'sdkCreated'),
        isEmpty,
        reason: 'sdk_created waits for the environment to settle',
      );

      owner.setEnvironment('development');
      await owner.capturedFrames();
      final configures =
          nativeCalls.where((c) => c.method == 'configure').toList();
      expect(configures.length, 2);
      expect((configures.last.arguments as Map)['environment'], 'development');
      final sdkCreatedSubmits = nativeCalls
          .where((c) =>
              c.method == 'submit' &&
              ((c.arguments as Map)['facts'] as List)
                  .any((fact) => (fact as Map)['type'] == 'sdkCreated'))
          .toList();
      expect(sdkCreatedSubmits.length, 1);
      expect(nativeCalls.indexOf(sdkCreatedSubmits.single),
          greaterThan(nativeCalls.indexOf(configures.last)));
      owner.shutdown();
      await owner.capturedFrames();
    });

    test(
        'without setEnvironment, the first login emits exactly one sdk_created',
        () async {
      final owner = CallReportV2Owner(
          'fixture', const CallReportV2Options(captureOnly: true));
      owner.configureSip('login', 'password');
      await owner.capturedFrames();
      final submitted = nativeCalls
          .where((c) => c.method == 'submit')
          .expand((c) => (c.arguments as Map)['facts'] as List)
          .cast<Map>()
          .toList();
      final sdkCreated =
          submitted.where((fact) => fact['type'] == 'sdkCreated').toList();
      expect(sdkCreated.length, 1);
      expect(submitted.first['type'], 'sdkCreated');
      final configureSipIndex =
          nativeCalls.indexWhere((c) => c.method == 'configureSip');
      expect(
        nativeCalls.indexWhere((c) => c.method == 'submit'),
        lessThan(configureSipIndex),
      );
      owner.shutdown();
      await owner.capturedFrames();
    });
  });
}
