/// Tests for VSDK-1320: redact login secrets in the raw socket send log.
///
/// `tx_socket.dart:98` logs every outgoing message, including the Verto login
/// carrying `passwd` / `login_token`, before the global [LogCollector] can
/// redact it — so an app-provided [CustomLogger] receives the credentials
/// verbatim. The cure redacts at source in the `TxSocket` send paths via the
/// [LogRedactor] helper, mirroring the VSDK-1319 two-pattern contract:
/// a JSON `"key":"value"` alternation and a raw (Dart map `toString`)
/// `key: value` / `key=value` pattern gated on the delimiter.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/logging/global_logger.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';
import 'package:telnyx_webrtc/utils/logging/log_redactor.dart';
import 'package:telnyx_webrtc/utils/logging/custom_logger.dart';

/// Recording custom logger that captures every (level, message) pair.
class _RecordingLogger implements CustomLogger {
  final List<({LogLevel level, String message})> calls = [];

  @override
  void log(LogLevel level, String message) {
    calls.add((level: level, message: message));
  }

  @override
  void setLogLevel(LogLevel level) {
    // no-op
  }

  void reset() => calls.clear();
}

void main() {
  group('VSDK-1320: LogRedactor JSON patterns', () {
    test('redacts JSON passwd value (snake_case)', () {
      const message =
          '{"method":"verto.login","params":{"login":"1001","passwd":"s3cret!"}}';
      final redacted = LogRedactor.redact(message);
      expect(redacted, contains('"passwd":"***REDACTED***"'));
      expect(redacted, isNot(contains('s3cret!')));
    });

    test('redacts JSON login_token and camelCase loginToken values', () {
      const message =
          '{"login_token":"tok-123","loginToken":"tok-456","params":{}}';
      final redacted = LogRedactor.redact(message);
      expect(redacted, contains('"login_token":"***REDACTED***"'));
      expect(redacted, contains('"loginToken":"***REDACTED***"'));
      expect(redacted, isNot(contains('tok-123')));
      expect(redacted, isNot(contains('tok-456')));
    });

    test('leaves non-secret JSON keys untouched', () {
      const message =
          '{"method":"verto.login","params":{"login":"1001","sessid":"sess-1"}}';
      expect(LogRedactor.redact(message), equals(message));
    });
  });

  group('VSDK-1320: LogRedactor raw (toString) patterns', () {
    test('redacts raw login_token: value produced by Dart map toString', () {
      const message =
          'TxSocket :: Send : {login_token: tok-789, method: login}';
      final redacted = LogRedactor.redact(message);
      expect(redacted, contains('login_token: ***REDACTED***'));
      expect(redacted, isNot(contains('tok-789')));
    });

    test('redacts raw passwd= value (equals delimiter)', () {
      const message = 'login failed for passwd=p@ssw0rd, retrying';
      final redacted = LogRedactor.redact(message);
      expect(redacted, contains('passwd=***REDACTED***'));
      expect(redacted, isNot(contains('p@ssw0rd')));
    });

    test('redacts raw identity keys (voice_sdk_id / voiceSdkId)', () {
      const message = 'PushMetaData: {voice_sdk_id: vsid-9, call_id: c1} and '
          '{"voiceSdkId":"vsid-10"}';
      final redacted = LogRedactor.redact(message);
      expect(redacted, contains('voice_sdk_id: ***REDACTED***'));
      expect(redacted, contains('"voiceSdkId":"***REDACTED***"'));
      expect(redacted, isNot(contains('vsid-9')));
      expect(redacted, isNot(contains('vsid-10')));
    });

    test('leaves innocuous prose mentioning a key name untouched', () {
      const message = 'login secrets are redacted from socket send logs';
      expect(LogRedactor.redact(message), equals(message));
    });

    test('leaves substring mentions without delimiters untouched', () {
      const message = 'the login_token field was dropped from the wire';
      expect(LogRedactor.redact(message), equals(message));
    });

    test('empty message round-trips unchanged', () {
      expect(LogRedactor.redact(''), equals(''));
    });
  });

  group('VSDK-1320: TxSocket send path redaction', () {
    test('not-connected send() logs the redacted debug message', () {
      final recording = _RecordingLogger();
      final original = GlobalLogger.logger;
      GlobalLogger.logger = recording;
      addTearDown(() => GlobalLogger.logger = original);

      TxSocket('ws://invalid.example:1')
        ..onOpen = () {}
        ..onMessage = (_) {}
        ..onClose = (_, __) {}
        ..send(
          '{"method":"verto.login","params":{"passwd":"s3cret!","login_token":"tok-1"}}',
        );

      expect(recording.calls, hasLength(1));
      final entry = recording.calls.single;
      expect(entry.level, equals(LogLevel.debug));
      expect(entry.message, contains('WebSocket not connected'));
      expect(entry.message, contains('"passwd":"***REDACTED***"'));
      expect(entry.message, contains('"login_token":"***REDACTED***"'));
      expect(entry.message, isNot(contains('s3cret!')));
      expect(entry.message, isNot(contains('tok-1')));
    });

    test('connected socket send() logs the redacted info message', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final accepted = Completer<WebSocket>();
      server.listen((request) async {
        final ws = await WebSocketTransformer.upgrade(request);
        accepted.complete(ws);
        ws.listen((_) {}, onDone: ws.close);
      });

      final recording = _RecordingLogger();
      final original = GlobalLogger.logger;
      GlobalLogger.logger = recording;
      addTearDown(() => GlobalLogger.logger = original);

      final opened = Completer<void>();
      final socket = TxSocket('ws://127.0.0.1:${server.port}')
        ..onOpen = opened.complete
        ..onMessage = (_) {}
        ..onClose = (_, __) {}
        ..connect();
      final peer = await accepted.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          fail('local WebSocket server did not accept the connection');
        },
      );
      await opened.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          fail('TxSocket onOpen never fired');
        },
      );
      addTearDown(() => socket.close());

      recording.reset();
      socket.send(
        '{"method":"verto.login","params":{"passwd":"s3cret!","login_token":"tok-2"}}',
      );

      final entry = recording.calls.single;
      expect(entry.level, equals(LogLevel.info));
      expect(entry.message, startsWith('TxSocket :: Send :'));
      expect(entry.message, contains('"passwd":"***REDACTED***"'));
      expect(entry.message, contains('"login_token":"***REDACTED***"'));
      expect(entry.message, isNot(contains('s3cret!')));
      expect(entry.message, isNot(contains('tok-2')));

      await peer.close();
    });
  });

  group('VSDK-1320: shared key constant + hardened patterns (review feedback)',
      () {
    test('redacts raw token and secret values (shared key set)', () {
      const message = 'auth built with token: abc123 and secret=hunter2';
      final redacted = LogRedactor.redact(message);
      expect(redacted, contains('token: ***REDACTED***'));
      expect(redacted, contains('secret=***REDACTED***'));
      expect(redacted, isNot(contains('abc123')));
      expect(redacted, isNot(contains('hunter2')));
    });

    test('redacts JSON values containing escaped quotes in full', () {
      const message = '{"login_token":"say \\"hi\\" now"}';
      final redacted = LogRedactor.redact(message);
      expect(redacted, contains('"login_token":"***REDACTED***"'));
      expect(redacted, isNot(contains('hi')));
      expect(redacted, isNot(contains('now')));
    });

    test('preserves a closing bracket after a raw value', () {
      const message = 'credentials: [token: abc123]';
      final redacted = LogRedactor.redact(message);
      expect(redacted, equals('credentials: [token: ***REDACTED***]'));
    });

    test('redacts the token-login message shape before TxSocket send', () {
      const message =
          'Token Login Message {"method":"verto.login","params":{"login_token":"tok-77","grant_type":"password"}}';
      final redacted = LogRedactor.redact(message);
      expect(redacted, startsWith('Token Login Message '));
      expect(redacted, contains('"login_token":"***REDACTED***"'));
      expect(redacted, isNot(contains('tok-77')));
      // grant_type is a grant-type name, not a credential: untouched.
      expect(redacted, contains('"grant_type":"password"'));
    });
  });
}
