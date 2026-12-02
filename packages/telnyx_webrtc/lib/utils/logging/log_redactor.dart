/// Redaction helper for log lines that leave the SDK before the [LogCollector]
/// sees them (VSDK-1320: the TxSocket send path logs every outgoing message,
/// including the Verto login with `passwd`/`login_token` credentials).
///
/// The global LogCollector redacts at `addEntry` time, but [GlobalLogger]
/// hands the same message to the app-provided `CustomLogger` FIRST, so a
/// value logged through the socket path reaches custom loggers unredacted.
/// `TxSocket` therefore redacts at source: credentials are masked before any
/// logger (or the collector) ever sees the line.
class LogRedactor {
  LogRedactor._();

  /// Matches JSON `"key":"value"` pairs whose key names a credential/secret.
  /// Mirrors the LogCollector `_secretKeyValue` key set (VSDK-473 pattern),
  /// plus the reconnect identity keys (VSDK-418) so push-registration
  /// payloads are also masked at the socket-log source.
  static final RegExp secretKeyValue = RegExp(
    r'("(?:login_token|loginToken|passwd|password|sipPassword|sip_password|token|secret|voice_sdk_id|voiceSdkId)"\s*:\s*")([^"]*)(")',
    caseSensitive: false,
  );

  /// Matches raw (non-JSON) `key: value` / `key=value` occurrences produced by
  /// Dart map `toString()` interpolation (keys unquoted). The `:`/`=` delimiter
  /// immediately after the key keeps innocuous prose mentioning the key name
  /// untouched.
  static final RegExp secretRawValue = RegExp(
    r'((?:login_token|loginToken|passwd|password|sipPassword|sip_password|voice_sdk_id|voiceSdkId)\s*[:=]\s*)([^\s,}\)"]+)',
    caseSensitive: false,
  );

  /// Redacts values of known sensitive keys from a log [message] so that
  /// credentials/tokens are never handed to a logger verbatim.
  static String redact(String message) {
    return message.replaceAllMapped(secretRawValue, (match) {
      return '${match[1]}***REDACTED***';
    }).replaceAllMapped(secretKeyValue, (match) {
      return '${match[1]}***REDACTED***${match[3]}';
    });
  }
}
