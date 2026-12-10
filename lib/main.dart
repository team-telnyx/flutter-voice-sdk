import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:telnyx_flutter_webrtc/provider/profile_provider.dart';
import 'package:telnyx_flutter_webrtc/utils/background_detector.dart';
import 'package:telnyx_flutter_webrtc/view/screen/home_screen.dart';
import 'package:telnyx_flutter_webrtc/view/telnyx_client_view_model.dart';
import 'package:logger/logger.dart';
import 'package:provider/provider.dart';
import 'package:telnyx_webrtc/model/push_notification.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_flutter_webrtc/utils/theme.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_flutter_webrtc/service/diagnostics_latency_service.dart';
import 'package:telnyx_flutter_webrtc/service/diagnostics_log_service.dart';
import 'package:telnyx_flutter_webrtc/service/platform_push_service.dart';
import 'package:telnyx_flutter_webrtc/service/android_push_notification_handler.dart'
    show androidBackgroundMessageHandler;

import 'package:telnyx_flutter_webrtc/firebase_options.dart';

final logger = Logger();
final txClientViewModel = TelnyxClientViewModel();

/// Single shared instance so the UI footer and every connect path (manual
/// login, push answer/decline, assistant login) read the same persisted
/// environment flag. Constructed lazily on first access, after
/// [WidgetsFlutterBinding.ensureInitialized] has run in main().
final profileProvider = ProfileProvider();

class AppInitializer {
  static final AppInitializer _instance = AppInitializer._internal();
  bool _isInitialized = false;

  factory AppInitializer() {
    return _instance;
  }

  AppInitializer._internal();

  bool get isInitialized => _isInitialized;

  Future<void> initialize() async {
    if (!_isInitialized) {
      _isInitialized = true;

      // Install the SDK log collector before anything else logs, so the
      // Diagnostics view opens onto a populated buffer rather than only what
      // happened after it was opened. The SDK ships LogCollector and a global
      // slot for it but never installs one.
      DiagnosticsLogService.instance.install();

      // Likewise start retaining latency metrics now. The tracker's stream is
      // broadcast with no replay, so anything emitted before the diagnostics
      // view opens — registration in particular — is lost unless captured here.
      DiagnosticsLatencyService.instance.attach(
        txClientViewModel.latencyTracker,
      );

      logger.i('[AppInitializer] Initializing...');

      // Initialize Firebase first, ensuring it's ready before platform handlers use it.
      try {
        await Firebase.initializeApp(
          options: kIsWeb ? DefaultFirebaseOptions.currentPlatform : null,
        );
        logger.i('[AppInitializer] Firebase Core Initialized successfully.');
      } catch (e) {
        logger.e('[AppInitializer] Firebase Core Initialization failed: $e');
      }

      // Delegate to platform-specific push handler for initialization
      // This will set up FCM listeners, CallKit listeners, etc.
      await PlatformPushService.handler.initialize();
    } else {
      logger.i('[AppInitializer] Already initialized.');
    }
  }
}

// Android Only - Push Notifications
// This global function remains as an entry point for Firebase background messages on Android.
// It will now delegate to the annotated top-level function in android_push_notification_handler.dart.
@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  logger.i(
    '[Background Notification]. Received background message: ${message.data}',
  );
  await androidBackgroundMessageHandler(message);
}

@pragma('vm:entry-point')
Future<void> main() async {
  await runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();

      // Catch Flutter framework errors
      FlutterError.onError = (FlutterErrorDetails details) {
        FlutterError.presentError(details);
        logger.e(
          'Caught Flutter error: ${details.exception}',
          stackTrace: details.stack,
        );
        PlatformPushService.handler.clearPushData();
      };

      // Catch other platform errors (e.g., Dart errors outside Flutter)
      PlatformDispatcher.instance.onError = (error, stack) {
        logger.e('Caught Platform error: $error', stackTrace: stack);
        PlatformPushService.handler.clearPushData();
        return true;
      };

      // Attach the shared provider before any handler can trigger a connect,
      // so gated connect paths await the persisted environment flag.
      txClientViewModel.attachProfileProvider(profileProvider);

      if (!AppInitializer()._isInitialized) {
        await AppInitializer().initialize();
      }
      FirebaseMessaging.onBackgroundMessage(
        _firebaseMessagingBackgroundHandler,
      );
      runApp(
        BackgroundDetector(
          skipWeb: true,
          onLifecycleEvent: (AppLifecycleState state) {
            if (state == AppLifecycleState.resumed) {
              logger.i(
                '[BackgroundDetector] We are in the foreground, checking for pending push answer',
              );
              // When the app was already running but backgrounded (e.g. screen
              // locked), answering an incoming push call is stored as an accept
              // intent (setPushMetaData isAnswer: true) from the FCM background
              // isolate. _MyAppState.initState does not run again in this case,
              // so consume the pending accept here and reconnect to auto-answer.
              _consumePendingPushAnswer();
            } else if (state == AppLifecycleState.paused) {
              logger.i(
                '[BackgroundDetector] We are in the background, DISCONNECTING',
              );
              txClientViewModel.disconnect();
            }
          },
          child: const MyApp(),
        ),
      );
    },
    (error, stack) {
      logger.e('Caught Zoned error: $error', stackTrace: stack);
      PlatformPushService.handler.clearPushData();
    },
  );
}

/// Consumes a pending "answer" intent that was stored by the FCM background
/// isolate while the app was backgrounded (e.g. the screen was locked). Because
/// the background isolate does not share static state or the widget tree with
/// the main isolate, the accept is persisted via [TelnyxClient.setPushMetaData]
/// and only actioned once the app returns to the foreground.
Future<void> _consumePendingPushAnswer() async {
  if (kIsWeb) return;
  try {
    final pushData = await TelnyxClient.getPushData();
    if (pushData == null || pushData['isAnswer'] != true) {
      return;
    }
    // Avoid double-processing if the answer is already being handled (e.g. the
    // main-isolate CallKit listener already picked up the accept event).
    if (txClientViewModel.callState == CallStateStatus.connectingToCall ||
        txClientViewModel.callState == CallStateStatus.ongoingCall) {
      logger.i(
        '[_consumePendingPushAnswer] Answer already in progress, skipping.',
      );
      return;
    }
    logger.i('[_consumePendingPushAnswer] Consuming pending push answer.');
    // Clear the stored intent so we don't re-trigger on a subsequent resume.
    TelnyxClient.clearPushMetaData();
    await handlePush(Map<dynamic, dynamic>.from(pushData));
  } catch (e) {
    logger.e('[_consumePendingPushAnswer] Error consuming push answer: $e');
  }
}

Future<void> handlePush(Map<dynamic, dynamic> data) async {
  logger.i('[handlePush] Started. Raw data: $data');
  txClientViewModel.setPushCallStatus(true);

  // Check if this is an answer action from push notification
  final bool isAnswer = data['isAnswer'] == true;
  if (isAnswer) {
    logger.i(
      '[handlePush] Answer action detected - setting call state to connectingToCall',
    );
    // Suppress the lifecycle-driven auto-disconnect while we reconnect and
    // auto-answer. This flag lives in the main isolate; setting it in the FCM
    // background isolate (via NotificationService) has no effect here, so a
    // paused/resumed churn on a locked device would otherwise tear down the
    // in-progress reconnect. Cleared again in resetCallInfo() when the call ends.
    BackgroundDetector.ignore = true;
    txClientViewModel.callState = CallStateStatus.connectingToCall;
  }

  PushMetaData? pushMetaData;
  if (defaultTargetPlatform == TargetPlatform.android) {
    pushMetaData = PushMetaData.fromJson(data);
  } else if (Platform.isIOS) {
    pushMetaData = PushMetaData.fromJson(data);
  }
  logger.i('[handlePush] Before txClientViewModel.getConfig()');
  final config = await txClientViewModel.getConfig();
  logger.i('[handlePush] Created PushMetaData: ${pushMetaData?.toJson()}');
  txClientViewModel
    ..handlePushNotification(
      pushMetaData!,
      config is CredentialConfig ? config : null,
      config is TokenConfig ? config : null,
    )
    ..observeResponses();
  logger.i('[handlePush] Processing complete. Call state should update soon.');
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  // Set once a cold-start handoff is being processed so the retry loop (and
  // the lifecycle-resumed consume) cannot process the same delivery twice.
  bool _coldStartHandoffBeingProcessed = false;

  Future<void> _consumeInitialPushDataWithRetry() async {
    // Cold start from a killed app's notification: the FCM background isolate
    // stores the accept intent (setPushMetaData, isAnswer: true) and the
    // plugin registers the call while this engine is still booting, so the
    // first getInitialPushData() can observe nothing. Poll briefly (Android;
    // the iOS handler has no cold-start handoff); each successful read
    // consumes the stored handoff exactly once.
    final attempts = Platform.isAndroid ? 20 : 1;
    for (var attempt = 0; attempt < attempts; attempt++) {
      final data = await PlatformPushService.handler.getInitialPushData();
      if (data != null) {
        if (_coldStartHandoffBeingProcessed ||
            txClientViewModel.callState == CallStateStatus.connectingToCall ||
            txClientViewModel.callState == CallStateStatus.ongoingCall) {
          logger.i(
            '[_MyAppState] Push handoff already being processed, skipping.',
          );
          return;
        }
        _coldStartHandoffBeingProcessed = true;
        final Map<dynamic, dynamic> mutablePayload = Map.from(data);
        final answer = mutablePayload['isAnswer'] = true;
        logger.i('[_MyAppState] Consuming cold-start push handoff.');
        try {
          await PlatformPushService.handler.processIncomingCallAction(
            data,
            isAnswer: answer,
            isDecline: !answer,
          );
        } finally {
          _coldStartHandoffBeingProcessed = false;
        }
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    logger.i('[_MyAppState] No cold-start push handoff appeared.');
  }

  @override
  void initState() {
    super.initState();
    logger.i('[_MyAppState] initState called.');

    // Platform-specific logic for handling initial push data when app starts.
    // For Android, this checks if the app was launched from a terminated state by a notification.
    // For iOS, this is less critical as CallKit events usually drive the flow after launch.
    _consumeInitialPushDataWithRetry().catchError((e) {
      logger.e(
        '[_MyAppState] Error fetching initial push data: $e',
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (context) => txClientViewModel),
        ChangeNotifierProvider.value(value: profileProvider),
      ],
      child: MaterialApp(
        title: 'Telnyx WebRTC',
        theme: AppTheme.lightTheme,
        initialRoute: '/',
        routes: {'/': (context) => const HomeScreen()},
      ),
    );
  }
}
