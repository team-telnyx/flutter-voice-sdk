import 'dart:io';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:telnyx_flutter_webrtc/firebase_options.dart';
import 'package:telnyx_flutter_webrtc/utils/custom_sdk_logger.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/region.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

class Profile {
  final bool isTokenLogin;
  final String token;
  final String sipUser;
  final String sipPassword;
  final String sipCallerIDName;
  final String sipCallerIDNumber;
  final String? notificationToken;
  final bool isDebug;
  final Region region;
  final bool fallbackOnRegionFailure;
  final bool forceRelayCandidate;

  Profile({
    required this.isTokenLogin,
    this.token = '',
    this.sipUser = '',
    this.sipPassword = '',
    this.sipCallerIDName = '',
    this.sipCallerIDNumber = '',
    this.notificationToken = '',
    this.isDebug = false,
    this.region = Region.auto,
    this.fallbackOnRegionFailure = true,
    this.forceRelayCandidate = false,
  });

  factory Profile.fromJson(Map<String, dynamic> json) {
    return Profile(
      isTokenLogin: json['isTokenLogin'] as bool,
      token: json['token'] as String? ?? '',
      sipUser: json['sipUser'] as String? ?? '',
      sipPassword: json['sipPassword'] as String? ?? '',
      sipCallerIDName: json['sipCallerIDName'] as String? ?? '',
      sipCallerIDNumber: json['sipCallerIDNumber'] as String? ?? '',
      notificationToken: json['notificationToken'] as String? ?? '',
      isDebug: json['isDebug'] as bool? ?? false,
      region: Region.values.firstWhere(
        (r) => r.value == (json['region'] as String? ?? 'auto'),
        orElse: () => Region.auto,
      ),
      fallbackOnRegionFailure: json['fallbackOnRegionFailure'] as bool? ?? true,
      forceRelayCandidate: json['forceRelayCandidate'] as bool? ?? false,
    );
  }

  /// Serializable form used by [ProfileProvider] to persist profiles.
  ///
  /// The secret fields ([token], [sipPassword] and [notificationToken]) are
  /// intentionally omitted: they belong in [SecureCredentialStore] (iOS
  /// Keychain / Android EncryptedSharedPreferences), never in the plaintext
  /// SharedPreferences blobs this map feeds.
  Map<String, dynamic> toJson() {
    return {
      'isTokenLogin': isTokenLogin,
      'sipUser': sipUser,
      'sipCallerIDName': sipCallerIDName,
      'sipCallerIDNumber': sipCallerIDNumber,
      'isDebug': isDebug,
      'region': region.value,
      'fallbackOnRegionFailure': fallbackOnRegionFailure,
      'forceRelayCandidate': forceRelayCandidate,
    };
  }

  Profile copyWith({
    bool? isTokenLogin,
    String? token,
    String? sipUser,
    String? sipPassword,
    String? sipCallerIDName,
    String? sipCallerIDNumber,
    String? notificationToken,
    bool? isDebug,
    Region? region,
    bool? fallbackOnRegionFailure,
    bool? forceRelayCandidate,
  }) {
    return Profile(
      isTokenLogin: isTokenLogin ?? this.isTokenLogin,
      token: token ?? this.token,
      sipUser: sipUser ?? this.sipUser,
      sipPassword: sipPassword ?? this.sipPassword,
      sipCallerIDName: sipCallerIDName ?? this.sipCallerIDName,
      sipCallerIDNumber: sipCallerIDNumber ?? this.sipCallerIDNumber,
      notificationToken: notificationToken ?? this.notificationToken,
      isDebug: isDebug ?? this.isDebug,
      region: region ?? this.region,
      fallbackOnRegionFailure:
          fallbackOnRegionFailure ?? this.fallbackOnRegionFailure,
      forceRelayCandidate: forceRelayCandidate ?? this.forceRelayCandidate,
    );
  }

  Future<String?> getNotificationTokenForPlatform() async {
    var token;

    if (kIsWeb) {
      return null;
    }

    if (defaultTargetPlatform == TargetPlatform.android) {
      // If no apps are initialized, initialize one now.
      if (Firebase.apps.isEmpty) {
        await Firebase.initializeApp(
          options: kIsWeb ? DefaultFirebaseOptions.currentPlatform : null,
        );
      }
      token = (await FirebaseMessaging.instance.getToken())!;
    } else if (Platform.isIOS) {
      token = await FlutterCallkitIncoming.getDevicePushTokenVoIP();
    }
    return token;
  }

  Future<Config> toTelnyxConfig() async {
    if (isTokenLogin) {
      return TokenConfig(
        sipToken: token,
        sipCallerIDName: sipCallerIDName,
        sipCallerIDNumber: sipCallerIDNumber,
        notificationToken: await getNotificationTokenForPlatform() ?? '',
        debug: isDebug,
        logLevel: LogLevel.all,
        customLogger: CustomSDKLogger(),
        region: region,
        fallbackOnRegionFailure: fallbackOnRegionFailure,
        forceRelayCandidate: forceRelayCandidate,
      );
    } else {
      return CredentialConfig(
        sipUser: sipUser,
        sipPassword: sipPassword,
        sipCallerIDName: sipCallerIDName,
        sipCallerIDNumber: sipCallerIDNumber,
        notificationToken: await getNotificationTokenForPlatform() ?? '',
        debug: isDebug,
        logLevel: LogLevel.all,
        customLogger: CustomSDKLogger(),
        region: region,
        fallbackOnRegionFailure: fallbackOnRegionFailure,
        forceRelayCandidate: forceRelayCandidate,
      );
    }
  }
}
