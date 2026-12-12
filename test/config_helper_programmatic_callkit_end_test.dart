import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_flutter_webrtc/utils/config_helper.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('ConfigHelper.programmatic CallKit end marks', () {
    test('a fresh mark is consumed once', () async {
      await ConfigHelper.markProgrammaticCallKitEnd('call-1');

      expect(await ConfigHelper.hasProgrammaticCallKitEnd('call-1'), isTrue);
      expect(
        await ConfigHelper.consumeProgrammaticCallKitEnd('call-1'),
        isTrue,
      );
      expect(
        await ConfigHelper.consumeProgrammaticCallKitEnd('call-1'),
        isFalse,
      );
      expect(await ConfigHelper.hasProgrammaticCallKitEnd('call-1'), isFalse);
    });

    test('an expired mark is not consumed', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(
        'push_programmatic_end_call-1',
        DateTime.now().millisecondsSinceEpoch -
            const Duration(minutes: 2).inMilliseconds -
            1,
      );

      expect(await ConfigHelper.hasProgrammaticCallKitEnd('call-1'), isFalse);
      expect(
        await ConfigHelper.consumeProgrammaticCallKitEnd('call-1'),
        isFalse,
      );
      expect(prefs.getInt('push_programmatic_end_call-1'), isNotNull);
    });

    test('a mark is scoped to its call id', () async {
      await ConfigHelper.markProgrammaticCallKitEnd('call-1');

      expect(await ConfigHelper.hasProgrammaticCallKitEnd('call-2'), isFalse);
      expect(
        await ConfigHelper.consumeProgrammaticCallKitEnd('call-2'),
        isFalse,
      );
    });

    test('a missing call id is never reported', () async {
      expect(await ConfigHelper.hasProgrammaticCallKitEnd(null), isFalse);
      expect(await ConfigHelper.hasProgrammaticCallKitEnd(''), isFalse);
      expect(await ConfigHelper.consumeProgrammaticCallKitEnd(null), isFalse);
      expect(await ConfigHelper.consumeProgrammaticCallKitEnd(''), isFalse);

      await ConfigHelper.markProgrammaticCallKitEnd(null);
      await ConfigHelper.markProgrammaticCallKitEnd('');
    });
  });
}
