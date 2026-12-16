import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'dart:async';
import 'dart:io';

import 'package:telnyx_webrtc/tx_socket_ping_metrics.dart';
import 'package:telnyx_webrtc/utils/logging/global_logger.dart';
import 'package:telnyx_webrtc/utils/logging/log_collector.dart';
import 'package:telnyx_webrtc/utils/logging/log_redactor.dart';

/// Message callback for when a message is received
typedef OnMessageCallback = void Function(dynamic msg);

/// Close callback for when the connection is closed
typedef OnCloseCallback = void Function(int code, String reason);

/// Open callback for when the connection is opened
typedef OnOpenCallback = void Function();

/// TxSocket class to handle the WebSocket connection (dart:io implementation)
class TxSocket with TxSocketPingMetricsMixin {
  /// Default constructor that initializes the host address and logger
  TxSocket(this.hostAddress);

  String hostAddress;
  CallReportV2Owner? callReportV2Owner;

  /// Optional probe reported as `true` when the device currently has no
  /// network connectivity. An unannounced (non-client) socket close while the
  /// probe reports no connectivity is classified as `closed_by network` in the
  /// V2 `socket_closed` fact — the native KMP bridge maps `failed: true` to
  /// the network close — instead of `closed_by server`. Defaults to a probe
  /// that never reports a lost network (hosts and tests inject the real
  /// connectivity state; parity with the React Native SDK).
  Future<bool> Function() networkLostProbe = () async => false;

  /// Synchronous connectivity snapshot for the V2 `socket_failed`
  /// `extra.online` (JS `navigator.onLine`). The client injects its last
  /// reported connectivity state.
  bool Function() onlineNow = () => true;

  /// Whether the session will make another connect attempt after a failed
  /// one (V2 `socket_failed.will_retry`, JS `hasAutoReconnect()`): the
  /// client reports its offline recovery loop.
  bool Function() socketFailureWillRetry = () => false;

  WebSocket? _socket;
  late OnOpenCallback onOpen;
  late OnMessageCallback onMessage;
  late OnCloseCallback onClose;
  int _connectGeneration = 0;

  /// Consecutive connect attempts since the last socket that opened (JS
  /// `socket.attempt` within one reconnect chain).
  int _attempts = 0;

  /// Connect to the WebSocket server
  void connect() async {
    callReportV2Owner?.socketStarting(hostAddress);
    final generation = ++_connectGeneration;
    final attempt = ++_attempts;
    final startedAt = DateTime.now();
    final openCallback = onOpen;
    final messageCallback = onMessage;
    final closeCallback = onClose;

    try {
      // The reconnect identity in the URL is never INFO-logged (VSDK-1319
      // review): strip it from the log line before printing.
      GlobalLogger(onReport: callReportV2Owner?.consoleLog).i(
        'TxSocket :: connect : '
        '${LogCollector.stripVoiceSdkIdFromUrl(hostAddress)}',
      );

      final socket = await WebSocket.connect(hostAddress);
      if (!_isCurrentAttempt(generation)) {
        unawaited(socket.close());
        return;
      }

      _socket = socket;
      _attempts = 0;
      callReportV2Owner?.socketOpened(hostAddress);
      socket
        ..pingInterval = const Duration(seconds: 10)
        ..timeout(const Duration(seconds: 30));

      // Initialize connection tracking
      initializePingTracking();

      socket.listen(
        (dynamic data) {
          if (!_isActiveSocket(generation, socket)) return;

          callReportV2Owner?.signalingFrame(data, outbound: false);
          // Check if this is a ping/pong message
          if (isPingMessage(data)) {
            handlePingReceived();
          }
          messageCallback.call(data);
        },
        onDone: () {
          _onSocketDone(socket, generation, closeCallback);
        },
      );

      openCallback.call();
      if (!_isActiveSocket(generation, socket)) {
        unawaited(socket.close());
        return;
      }

      // Emit initial calculating state
      emitInitialMetrics();
    } catch (e) {
      if (!_isCurrentAttempt(generation)) return;

      // The socket never opened: JS reports `socket_failed`, never a
      // `socket_closed` (gap #2).
      callReportV2Owner?.socketFailed(
        attempt: attempt,
        willRetry: socketFailureWillRetry(),
        online: onlineNow(),
        elapsedMs: DateTime.now().difference(startedAt).inMilliseconds,
        errorType: e.runtimeType.toString(),
        legacyReason: e.toString(),
      );
      cleanPingIntervals();
      closeCallback.call(500, e.toString());
    }
  }

  /// Handles a socket that was closed from the remote side (or by the OS
  /// network stack): classifies the V2 `socket_closed` as network-driven when
  /// the device has no connectivity at that moment (E4), keeping the close
  /// code and reason in the payload.
  Future<void> _onSocketDone(
    WebSocket socket,
    int generation,
    OnCloseCallback closeCallback,
  ) async {
    if (!_isActiveSocket(generation, socket)) return;

    var lost = false;
    try {
      lost = await networkLostProbe() == true;
    } catch (_) {
      /* An unavailable probe keeps the previous `closed_by server` behavior. */
    }
    if (!_isActiveSocket(generation, socket)) return;

    callReportV2Owner?.socketClosed(
      code: socket.closeCode,
      reason: socket.closeReason,
      failed: lost,
    );
    cleanPingIntervals();
    closeCallback.call(
      socket.closeCode ?? 0,
      socket.closeReason ?? 'Closed for unknown reason',
    );
    if (identical(_socket, socket)) {
      _socket = null;
    }
  }

  /// Send data to the WebSocket server
  void send(dynamic data) {
    final socket = _socket;
    if (socket != null && socket.readyState == WebSocket.open) {
      socket.add(data);
      callReportV2Owner?.signalingFrame(data, outbound: true);
      GlobalLogger(onReport: callReportV2Owner?.consoleLog).i(
        'TxSocket :: Send : ${LogRedactor.redact(data?.toString() ?? '').trim()}',
      );
    } else {
      GlobalLogger(onReport: callReportV2Owner?.consoleLog).d(
        'WebSocket not connected, '
        'message ${LogRedactor.redact(data?.toString() ?? '')} not sent',
      );
    }
  }

  /// Close the WebSocket connection
  void close() {
    _connectGeneration++;
    cleanPingIntervals();
    final socket = _socket;
    _socket = null;
    if (socket != null) {
      callReportV2Owner?.socketClosed(byClient: true);
      unawaited(socket.close());
    }
  }

  /// Whether a socket opened by [connect] is still live (not yet closed).
  bool get isOpen => _socket != null;

  bool _isCurrentAttempt(int generation) {
    return generation == _connectGeneration;
  }

  bool _isActiveSocket(int generation, WebSocket socket) {
    return _isCurrentAttempt(generation) && identical(_socket, socket);
  }
}
