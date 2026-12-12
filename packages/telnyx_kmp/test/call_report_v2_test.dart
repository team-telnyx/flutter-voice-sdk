import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telnyx_kmp/telnyx_kmp.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('call-report-v2-test');
  final calls = <MethodCall>[];
  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'configure' => 'native-session',
        'beginCall' => 'opaque-call-lease',
        'capturedFrames' => <String>[],
        _ => null
      };
    });
  });
  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  Future<TelnyxV2Client> owner() => TelnyxV2Client.configure(
      nativeClientKey: 'push-owned-client',
      sdkInstanceId: 'instance',
      sdkVersion: 'test',
      osVersion: 'synthetic',
      captureOnly: true,
      channel: channel);

  test(
      'typed batches keep native owner handle and original callback timestamps',
      () async {
    final client = await owner();
    final handle = await client.beginCall('server-call');
    final fact = TelnyxV2Fact.callState(handle, V2CallState.active);
    await client.submit([fact]);
    final args = calls.last.arguments as Map;
    expect(args['session'], 'native-session');
    final value = (args['facts'] as List).single as Map;
    expect(value['callHandle'], 'opaque-call-lease');
    expect(value['state'], 'active');
    expect(DateTime.parse(value['timestamp'] as String).isUtc, isTrue);
    expect(value.containsKey('sequence'), isFalse);
    expect(value.containsKey('sdk_instance_id'), isFalse);
    await client.shutdown();
    expect(calls.last.method, 'shutdown');
  });
  test('oversize count and bytes reject before the native channel', () async {
    final client = await owner();
    final count = calls.length;
    expect(
        () => client.submit(List.generate(
            101, (_) => TelnyxV2Fact.appState(V2AppState.background))),
        throwsArgumentError);
    expect(
        () => client.submit([
              TelnyxV2Fact.stats('lease', {'x' * (256 * 1024): 1}, 1000)
            ]),
        throwsArgumentError);
    expect(calls.length, count);
    await client.submit([TelnyxV2Fact.appState(V2AppState.foreground)]);
    expect(calls.last.method, 'submit');
  });
  test(
      'native failures reject the operation without preventing the next valid call',
      () async {
    final client = await owner();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'submit') throw PlatformException(code: 'stale_lease');
      return <String>[];
    });
    await expectLater(
        client.submit([TelnyxV2Fact.callState('stale', V2CallState.active)]),
        throwsA(isA<PlatformException>()));
    expect(await client.capturedFrames(), isEmpty);
  });
}
