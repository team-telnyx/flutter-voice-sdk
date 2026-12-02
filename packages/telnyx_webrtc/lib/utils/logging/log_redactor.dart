/// Redaction helper for log lines that leave the SDK before the [LogCollector]
/// sees them (VSDK-1320: the TxSocket send path logs every outgoing message,
/// including the Verto login with `passwd`/`login_token` credentials).
///
/// The global LogCollector redacts at `addEntry` time, but [GlobalLogger]
/// hands the same message to the app-provided `CustomLogger` FIRST, so a
/// value logged through the socket path reaches custom loggers unredacted.
/// `TxSocket` therefore redacts at source: credentials are masked before any
/// logger (or the collector) ever sees the line.
///
/// The secret-key alternation is a single shared constant, also used by
/// `LogCollector._secretKeyValue` (VSDK-1320 review feedback: the collector
/// and source-level patterns previously drifted — the raw pattern lacked
/// `token` and `secret`).
class LogRedactor {
  LogRedactor._();

  /// Secret-key alternation shared with `LogCollector._secretKeyValue` so the
  /// collector-side and source-level patterns cannot drift apart.
  static const String secretKeyAlternation =
      r'login_token|loginToken|passwd|password|sipPassword|sip_password|token|secret';

  /// Identity keys (VSDK-418 reconnect identity) are redacted at the source
  /// level too, so push-registration payloads are masked in socket logs. The
  /// collector-side counterparts ship with the VSDK-1319 redaction layer.
  static const String identityKeyAlternation = 'voice_sdk_id|voiceSdkId';

  /// Key alternation used by the source-level patterns: secret keys plus the
  /// identity keys.
  static const String _sourceKeyAlternation =
      '$secretKeyAlternation|$identityKeyAlternation';

  /// Matches JSON `"key":"value"` pairs whose key names a credential/secret.
  /// The value body tolerates `\"` escapes (`(?:[^"\\]|\\.)*`), so a value
  /// containing escaped quotes is redacted in full instead of leaking the
  /// tail after the first quote.
  static final RegExp secretKeyValue = RegExp(
    r'("(?:' + _sourceKeyAlternation + r')"\s*:\s*")((?:[^"\\]|\\.)*)(")',
    caseSensitive: false,
  );

  /// Matches raw (non-JSON) `key: value` / `key=value` occurrences produced by
  /// Dart map `toString()` interpolation (keys unquoted). The `:`/`=`
  /// delimiter immediately after the key keeps innocuous prose mentioning the
  /// key name untouched, and the value class stops at `]` so a closing
  /// bracket is preserved.
  static final RegExp secretRawValue = RegExp(
    r'((?:' + _sourceKeyAlternation + r')\s*[:=]\s*)([^\s,}\)\]"]+)',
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
