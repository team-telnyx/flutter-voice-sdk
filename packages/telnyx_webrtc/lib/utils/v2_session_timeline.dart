import 'dart:convert';

import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/tx_ice_server.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

/// Call Report V2 session events the KMP 0.2.10 bridge never synthesizes
/// itself: `sdk_creation_started`, `session_timings` and `gateway_check_*`.
/// Shapes follow @telnyx/webrtc-telemetry 0.3.1 (the JS SDK 2.28.2
/// telemetry) and the React Native port (#187, OVN-RNP-1); the Android
/// plugin decodes each payload with the strict KMP contract serializer, so
/// nothing here can widen the wire contract.

typedef V2HostEventEmit = void Function(
  String event,
  Map<String, Object?> payload,
);

/// Drops null values (JS `defined`).
Map<String, Object?> v2Defined(Map<String, Object?> value) => {
      for (final e in value.entries)
        if (e.value != null) e.key: e.value
    };

const _secretKeys = {
  'password',
  'passwd',
  'token',
  'login_token',
  'telemetry_token',
  'access_token',
  'refresh_token',
  'jwt',
  'authorization',
  'credential',
};

/// JS isSecretKey, plus any key ending in token/password/secret (the push
/// device token never leaks; RN #187 does the same). Separators and case are
/// ignored ("sipPassword", "notification_token").
bool v2IsSecretKey(String key) {
  final snake = key
      .replaceAllMapped(RegExp('([a-z0-9])([A-Z])'), (m) => '${m[1]}_${m[2]}')
      .toLowerCase()
      .replaceAll('-', '_');
  return _secretKeys.contains(snake) ||
      RegExp(r'(token|password|secret|credential)$').hasMatch(snake);
}

/// Removes "user:password@" from URLs (JS stripUrlCredentials).
String v2StripUrlCredentials(String text) => text.replaceAllMapped(
      RegExp(r'([a-z][a-z0-9+.-]*://)[^/@\s]*@', caseSensitive: false),
      (m) => m[1]!,
    );

/// JS rawClientOptions: the options as given, secrets replaced by
/// "[REDACTED]", functions by "[function]", URL credentials stripped.
Map<String, Object?> v2RawClientOptions(Map<String, Object?> options) {
  Object? describe(Object? value, int depth) {
    if (value == null) return null;
    if (value is Function) return '[function]';
    if (value is String) return v2StripUrlCredentials(value);
    if (value is num) return value.isFinite ? value : null;
    if (value is bool) return value;
    if (depth > 20) return '[circular]';
    if (value is Iterable) {
      return [for (final item in value) describe(item, depth + 1)];
    }
    if (value is Map) {
      return {
        for (final e in value.entries)
          if (e.value != null)
            '${e.key}': v2IsSecretKey('${e.key}') && e.value != ''
                ? '[REDACTED]'
                : describe(e.value, depth + 1),
      };
    }
    return value.toString();
  }

  final raw = describe(options, 0);
  return raw is Map<String, Object?> ? raw : <String, Object?>{};
}

/// The client options as the Flutter app gave them (the [Config] fields).
Map<String, Object?> v2ClientOptionsOf(Config config) => {
      if (config is CredentialConfig) ...{
        'sipUser': config.sipUser,
        'sipPassword': config.sipPassword,
      },
      if (config is TokenConfig) 'sipToken': config.sipToken,
      'sipCallerIDName': config.sipCallerIDName,
      'sipCallerIDNumber': config.sipCallerIDNumber,
      'notificationToken': config.notificationToken,
      'autoReconnect': config.autoReconnect,
      'logLevel': config.logLevel.name,
      'debug': config.debug,
      'customLogger': config.customLogger == null ? null : '[function]',
      'ringTonePath': config.ringTonePath,
      'ringbackPath': config.ringbackPath,
      'region': config.region.value,
      'fallbackOnRegionFailure': config.fallbackOnRegionFailure,
      'forceRelayCandidate': config.forceRelayCandidate,
      'pushWhenActive': config.pushWhenActive,
      'iceServers': config.iceServers
          ?.map(
            (s) => {
              'urls': s.urls,
              'username': s.username,
              'credential': s.credential,
            },
          )
          .toList(),
      'prefetchIceCandidates': config.prefetchIceCandidates,
      'autoRecoverCalls': config.autoRecoverCalls,
      'hangupOnBeforeUnload': config.hangupOnBeforeUnload,
      'maxReconnectAttempts': config.maxReconnectAttempts,
      'enableStructuredErrors': config.enableStructuredErrors,
      'enableSignalingHealthMonitor': config.enableSignalingHealthMonitor,
      'mediaPermissionsRecovery': config.mediaPermissionsRecovery == null
          ? null
          : {
              'enabled': config.mediaPermissionsRecovery!.enabled,
              'timeout': config.mediaPermissionsRecovery!.timeout,
            },
      'pushNotificationEnvironment': config.pushNotificationEnvironment,
    };

/// JS toIceServerInits: one entry per URL, credential presence only.
List<Map<String, Object?>> v2IceServerInfos(List<TxIceServer> servers) => [
      for (final server in servers)
        for (final url in server.urls)
          if (url.isNotEmpty)
            {
              'url': v2StripUrlCredentials(url),
              'has_credential': (server.credential ?? '').isNotEmpty,
            },
    ];

String _v2LogLevel(Config config) {
  if (config.debug) return 'debug';
  return switch (config.logLevel) {
    LogLevel.none => 'off',
    LogLevel.error => 'error',
    LogLevel.warning => 'warn',
    LogLevel.debug || LogLevel.verto || LogLevel.all => 'debug',
    LogLevel.info => 'info',
  };
}

/// JS SessionTelemetry.sdkOptions() for the Flutter client (contract
/// SdkOptions). [effectiveIceServers] are the servers the client will use.
Map<String, Object?> v2SdkOptions(
  Config config,
  List<TxIceServer> effectiveIceServers, {
  required String pushProvider,
}) {
  final token = config is TokenConfig;
  final login = config is CredentialConfig ? config.sipUser : null;
  return {
    'login': token ? null : login,
    'debug': config.debug,
    'login_type': token
        ? 'token'
        : (login ?? '').toLowerCase().startsWith('gencred')
            ? 'gencred'
            : 'sip_credentials',
    'explicit_rtc_provided': false,
    'use_canary': null,
    'skip_trailing': false,
    'region': config.region.value,
    'keep_connection_alive_on_socket_close': false,
    'hangup_on_before_unload': null,
    'trickle_ice': false,
    'prefetch_ice_candidates': config.prefetchIceCandidates,
    'force_relay_candidate': config.forceRelayCandidate,
    'muted_mic_on_start': false,
    'push_when_active': config.pushWhenActive,
    'early_sdp_answer': false,
    'media_permissions_recovery':
        config.mediaPermissionsRecovery?.enabled ?? false,
    'ice_servers': v2IceServerInfos(effectiveIceServers),
    'custom_ice_servers': (config.iceServers ?? const []).isNotEmpty,
    'push_provider':
        (config.notificationToken ?? '').isNotEmpty ? pushProvider : 'none',
    'log_level': _v2LogLevel(config),
    'telemetry_enabled': true,
    'auto_reconnect': config.autoReconnect ?? true,
  };
}

const _gatewayStates = {
  'UNREGED',
  'TRYING',
  'REGISTER',
  'REGED',
  'UNREGISTER',
  'FAILED',
  'FAIL_WAIT',
  'EXPIRED',
  'NOREG',
  'TIMEOUT',
  'DOWN',
  'ATTACHED',
};

/// JS toGatewayState: the contract enum, UNKNOWN for anything else.
String v2GatewayState(String raw) =>
    _gatewayStates.contains(raw.toUpperCase()) ? raw.toUpperCase() : 'UNKNOWN';

class _Chain {
  _Chain(this.startedAt, this.isReconnect);
  final int startedAt;
  final bool isReconnect;
  int? appWaitMs, firstSocketAt, socketConnectedAt;
  int? firstLoginAt, loginSucceededAt;
  int socketAttempts = 0, loginAttempts = 0;
}

/// JS SessionTelemetry's connect chain (session.ts `_ensureChain` /
/// `clientReady`): one chain per connect or reconnect, closed by
/// client_ready with one `session_timings`; plus the numbered gatewayState
/// polls (`gateway_check_*`), renumbered after every login. Driven from the
/// signaling frames the reporting owner already observes.
class V2SessionTimeline {
  /// [now] and [creationStartedAt] (epoch ms) are injectable for tests.
  V2SessionTimeline(
    this._emit, {
    int Function()? now,
    int? creationStartedAt,
  }) : _now = now ?? (() => DateTime.now().millisecondsSinceEpoch) {
    this.creationStartedAt = creationStartedAt ?? _now();
  }

  final V2HostEventEmit _emit;
  final int Function() _now;

  /// When SDK creation started (JS `time_to_ready_ms` origin), epoch ms.
  late final int creationStartedAt;
  int? _createdAt;
  bool _hasConnected = false;
  _Chain? _chain;
  int _gatewayCheckNumber = 0;
  final _gatewayChecks = <String, (int, int)>{};
  final _loginRequests = <String>{};

  /// SDK creation finished (JS `app_wait_ms` origin).
  void created() => _createdAt ??= _now();

  _Chain _ensureChain() {
    var chain = _chain;
    if (chain != null) return chain;
    final now = _now();
    chain = _Chain(now, _hasConnected);
    if (!_hasConnected && _createdAt != null) {
      chain.appWaitMs = (now - _createdAt!).clamp(0, 1 << 52);
    }
    _hasConnected = true;
    return _chain = chain;
  }

  /// The app asked to connect.
  void connectCalled() => _ensureChain();

  /// A signaling socket attempt starts.
  void socketStarting() {
    final chain = _ensureChain();
    chain.socketAttempts += 1;
    chain.firstSocketAt ??= _now();
  }

  /// The signaling socket opened.
  void socketOpened() => _chain?.socketConnectedAt = _now();

  /// One signaling frame, as the reporting owner sees it.
  void frame(Map<String, dynamic> message, {required bool outbound}) {
    final id = message['id']?.toString();
    final method = message['method'];
    if (outbound) {
      if (method == 'login' || method == 'anonymous_login') {
        if (id != null) _loginRequests.add(id);
        final chain = _ensureChain();
        chain.loginAttempts += 1;
        chain.firstLoginAt ??= _now();
      } else if (method == 'telnyx_rtc.gatewayState' && id != null) {
        _gatewayCheckStarted(id);
      }
      return;
    }
    if (id == null || method != null) return;
    if (_loginRequests.remove(id)) {
      if (message['result'] is Map) _loginSucceeded();
      return;
    }
    if (!_gatewayChecks.containsKey(id)) return;
    final result = message['result'];
    final params = result is Map ? result['params'] : null;
    if (params is Map && params['state'] is String) {
      _gatewayCheckSucceeded(id, params);
    } else {
      final error = message['error'];
      _gatewayCheckFailed(
        id,
        name: 'GatewayStateError',
        message: error is Map
            ? '${error['message'] ?? 'Invalid gateway state response'}'
            : 'Invalid gateway state response',
        code: error is Map && error['code'] != null ? '${error['code']}' : null,
      );
    }
  }

  void _loginSucceeded() {
    _ensureChain().loginSucceededAt = _now();
    _gatewayCheckNumber = 0;
  }

  /// Right after client_ready: the step times, then the chain closes.
  void clientReady() {
    final chain = _chain;
    if (chain == null) return;
    final now = _now();
    int? since(int? from, int? to) =>
        from != null && to != null ? (to - from).clamp(0, 1 << 52) : null;
    _emit(
      'session_timings',
      v2Defined({
        'is_reconnect': chain.isReconnect,
        'time_to_ready_ms': (now - creationStartedAt).clamp(0, 1 << 52),
        'connect_to_ready_ms': (now - chain.startedAt).clamp(0, 1 << 52),
        'app_wait_ms': chain.appWaitMs,
        'socket_connect_ms':
            since(chain.firstSocketAt, chain.socketConnectedAt),
        'login_ms': since(chain.firstLoginAt, chain.loginSucceededAt),
        'login_to_ready_ms': since(chain.loginSucceededAt, now),
        'socket_attempts': chain.socketAttempts,
        'login_attempts': chain.loginAttempts,
      }),
    );
    _chain = null;
  }

  void _gatewayCheckStarted(String rpcId) {
    final number = ++_gatewayCheckNumber;
    _gatewayChecks[rpcId] = (number, _now());
    _emit('gateway_check_started', {
      'check_number': number,
      'extra': {'rpc_id': rpcId},
    });
  }

  void _gatewayCheckSucceeded(String rpcId, Map params) {
    final check = _gatewayChecks.remove(rpcId);
    if (check == null) return;
    final raw = '${params['state'] ?? ''}';
    Object? serverResult;
    try {
      serverResult = jsonDecode(jsonEncode(params));
    } catch (_) {}
    _emit('gateway_check_succeeded', {
      'check_number': check.$1,
      'state': v2GatewayState(raw),
      'raw_state': raw,
      'response_time_ms': (_now() - check.$2).clamp(0, 1 << 52),
      'extra': v2Defined({'rpc_id': rpcId, 'server_result': serverResult}),
    });
  }

  void _gatewayCheckFailed(
    String rpcId, {
    required String name,
    required String message,
    String? code,
  }) {
    final check = _gatewayChecks.remove(rpcId);
    if (check == null) return;
    _emit('gateway_check_failed', {
      'check_number': check.$1,
      'error': v2Defined({'name': name, 'message': message, 'code': code}),
      'will_retry': false,
      'extra': {
        'rpc_id': rpcId,
        'response_time_ms': (_now() - check.$2).clamp(0, 1 << 52),
      },
    });
  }
}
