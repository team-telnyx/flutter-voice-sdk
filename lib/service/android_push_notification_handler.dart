import 'dart:async';
import 'dart:convert';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:logger/logger.dart';
import 'package:telnyx_flutter_webrtc/main.dart'; // For logger, txClientViewModel, handlePush, CALL_MISSED_TIMEOUT
import 'package:telnyx_flutter_webrtc/service/notification_service.dart';
import 'package:telnyx_flutter_webrtc/service/push_notification_handler.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/model/connection_status.dart';
import 'package:telnyx_webrtc/model/push_notification.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/tx_server_configuration.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_callkit_incoming/entities/call_event.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:telnyx_flutter_webrtc/utils/android_callkit_surface_reporting.dart';
import 'package:telnyx_flutter_webrtc/utils/config_helper.dart';
import 'package:telnyx_kmp/telnyx_kmp.dart';
import 'package:uuid/uuid.dart';

// Define logger at the top level for access by the background handler function
final _backgroundLogger = Logger();

/// How often the main isolate refreshes its CallKit ownership heartbeat while
/// the process lives, and how long a heartbeat stays valid before the FCM
/// background isolate takes CallKit declines back over.
const Duration _callKitHeartbeatPeriod = Duration(seconds: 30);
const Duration _callKitHeartbeatMaxAge = Duration(seconds: 90);

/// Parses the push `metadata` JSON of a background FCM payload, keeping only
/// the correlation ids the pending receipt needs.
Map<String, dynamic>? _backgroundMetadataFrom(RemoteMessage message) {
  final raw = message.data['metadata'];
  if (raw is! String) return null;
  try {
    final decoded = jsonDecode(raw);
    return decoded is Map<String, dynamic> ? decoded : null;
  } catch (_) {
    return null;
  }
}

void _disposeTemporaryDeclineClientAfterDisconnect(TelnyxClient client) {
  var sawOpenConnection = false;
  var disposed = false;
  late final Timer fallbackTimer;

  Future<void> disposeOnce() async {
    if (disposed) return;

    disposed = true;
    fallbackTimer.cancel();
    // Give the V2 telemetry transport a bounded window to drain before the
    // owner shutdown rejects whatever is still queued; an immediate dispose
    // dropped this isolate's observations before DEV ever received them.
    await client.disposeAfterTelemetryFlush();
  }

  fallbackTimer = Timer(const Duration(seconds: 10), disposeOnce);
  client.onConnectionStateChanged = (ConnectionStatus status) {
    if (status == ConnectionStatus.connected ||
        status == ConnectionStatus.clientReady) {
      sawOpenConnection = true;
      return;
    }

    if (sawOpenConnection && status == ConnectionStatus.disconnected) {
      unawaited(disposeOnce());
    }
  };
}

// This function MUST be annotated with @pragma('vm:entry-point') and be a top level function
@pragma('vm:entry-point')
Future<void> androidBackgroundMessageHandler(RemoteMessage message) async {
  _backgroundLogger.i(
    '[AndroidBackgroundHandler] Received background message: ${message.data}',
  );

  // Ensure Firebase is initialized for this isolate
  try {
    await Firebase.initializeApp();
  } catch (e) {
    _backgroundLogger.e(
      '[AndroidBackgroundHandler] Firebase initialization failed: $e',
    );
    return;
  }

  // Check if the message is a missed call notification
  if (message.data['message'] != null &&
      message.data['message'].toString().toLowerCase() == 'missed call!') {
    _backgroundLogger.i(
      '[AndroidBackgroundHandler] Missed call notification, not showing CallKit.',
    );
    final metadata = _backgroundMetadataFrom(message);
    final callId = metadata?['call_id'] as String?;
    final receivedAt = DateTime.now().toUtc();
    final removalRequestedAt = DateTime.now().toUtc();
    var removalSucceeded = true;
    try {
      await NotificationService.showMissedCallNotification(message);
    } catch (e) {
      removalSucceeded = false;
      _backgroundLogger.e(
        '[AndroidBackgroundHandler] Missed call notification failed: $e',
      );
    }
    final removalResultAt = DateTime.now().toUtc();
    // The removal is correlated to the call's incoming delivery: the missed
    // push carries the same push id as the incoming receipt recorded for the
    // same call, so one delivery is reported with one correlation id.
    final incomingPushId = await TelnyxClient.pendingIncomingPushIdForCall(
      callId,
    );
    await TelnyxClient.recordBackgroundPushReceipt(
      pushId: incomingPushId ?? const Uuid().v4(),
      voiceSdkId: metadata?['voice_sdk_id'] as String?,
      callId: callId,
      messageKind: TelnyxV2PushVocabulary.messageKindMissedCall,
      provider: TelnyxV2PushVocabulary.providerFcm,
      channel: TelnyxV2PushVocabulary.channelFcmData,
      receivedAt: receivedAt,
      removalRequestedAt: removalRequestedAt,
      removalReason: 'call_missed',
      removalResultAt: removalResultAt,
      removalSucceeded: removalSucceeded,
      removalDurationMs: removalResultAt
          .difference(removalRequestedAt)
          .inMilliseconds
          .toDouble(),
    );
    return;
  }

  // Show the notification first. The FCM background isolate is the OS delivery
  // callback for this push, so the receipt (with the notification presentation
  // timing) is recorded here and replayed by the main isolate when it first
  // handles the call.
  final metadata = _backgroundMetadataFrom(message);
  final receivedAt = DateTime.now().toUtc();
  final presentationRequestedAt = DateTime.now().toUtc();
  await NotificationService.showNotification(message);
  final presentationResultAt = DateTime.now().toUtc();
  await TelnyxClient.recordBackgroundPushReceipt(
    pushId: const Uuid().v4(),
    voiceSdkId: metadata?['voice_sdk_id'] as String?,
    callId: metadata?['call_id'] as String?,
    messageKind: TelnyxV2PushVocabulary.messageKindIncomingCall,
    provider: TelnyxV2PushVocabulary.providerFcm,
    channel: TelnyxV2PushVocabulary.channelFcmData,
    receivedAt: receivedAt,
    presentationRequestedAt: presentationRequestedAt,
    presentationResultAt: presentationResultAt,
    presentationSucceeded: true,
    presentationDurationMs: presentationResultAt
        .difference(presentationRequestedAt)
        .inMilliseconds
        .toDouble(),
  );

  // Setup CallKit listener for background actions
  FlutterCallkitIncoming.onEvent.listen((CallEvent? event) async {
    _backgroundLogger.i(
      '[AndroidBackgroundHandler] CallKit event: ${event?.event}',
    );
    switch (event!.event) {
      case Event.actionCallDecline:
        _backgroundLogger.i(
          '[AndroidBackgroundHandler] Call declined via CallKit from background.',
        );
        // The app can end the ringing CallKit UI itself (for example the
        // missed-call flow); the plugin then re-emits actionCallDecline for
        // that id. A fresh programmatic-end mark means no user acted, so the
        // background isolate reports no decline and logs in for nothing.
        // The mark is only read here, not consumed: the main isolate's
        // handler consumes its own mark.
        String? backgroundDeclinedCallId = event.body?['id']?.toString();
        if (backgroundDeclinedCallId == null ||
            backgroundDeclinedCallId.isEmpty) {
          backgroundDeclinedCallId =
              _backgroundMetadataFrom(message)?['call_id'] as String?;
        }
        if (await ConfigHelper.hasProgrammaticCallKitEnd(
          backgroundDeclinedCallId,
        )) {
          _backgroundLogger.i(
            '[AndroidBackgroundHandler] Programmatic CallKit end; not a user action.',
          );
          break;
        }
        // Exactly one listener may handle and report a CallKit decline. The
        // main isolate's handler does it while it is alive (fresh ownership
        // heartbeat); this background isolate takes over only when the app
        // was launched or left running without a main isolate.
        if (await ConfigHelper.callKitMainIsolateAlive(
          maxAge: _callKitHeartbeatMaxAge,
        )) {
          _backgroundLogger.i(
            '[AndroidBackgroundHandler] Main isolate is alive; leaving the decline to the foreground handler.',
          );
          break;
        }
        if (message.data['metadata'] != null) {
          try {
            final Map<String, dynamic> metadataMap = jsonDecode(
              message.data['metadata'],
            );
            final PushMetaData pushMetaData = PushMetaData.fromJson(metadataMap)
              ..isDecline = true;

            final tempDeclineClient = TelnyxClient();
            var cleanupArmed = false;
            try {
              final config = await ConfigHelper.getTelnyxConfigFromPrefs();
              if (config != null) {
                // Only one isolate may handle and report a notification
                // decline. The main-isolate heartbeat defers this isolate
                // while it is fresh, but a stale heartbeat can still leave
                // both listeners alive; a per-call_id claim makes it exactly
                // one.
                final claimed = await ConfigHelper.claimPushDeclineHandling(
                  pushMetaData.callId,
                );
                if (!claimed) {
                  _backgroundLogger.i(
                    '[AndroidBackgroundHandler] Another isolate already claimed decline handling for ${pushMetaData.callId}.',
                  );
                  break;
                }
                // Background isolates share no ProfileProvider; derive the
                // host from the same persisted flag the footer shows so the
                // decline never dials PROD while the persisted env is dev.
                final TxServerConfiguration serverConfiguration =
                    await ConfigHelper.getServerConfigurationFromPrefs();
                tempDeclineClient.setServerConfiguration(serverConfiguration);
                _backgroundLogger.i(
                  '[AndroidBackgroundHandler] Using simplified decline logic with decline_push parameter.',
                );
                await tempDeclineClient.reportCallNotificationAction(
                  action: 'decline',
                  surface: 'android_notification',
                  uiOwner: 'host_app',
                  observationSource: 'host_ui',
                  voiceSdkId: pushMetaData.voiceSdkId,
                  callId: pushMetaData.callId,
                );
                _disposeTemporaryDeclineClientAfterDisconnect(
                  tempDeclineClient,
                );
                cleanupArmed = true;
                unawaited(
                  tempDeclineClient.handlePushNotification(
                    pushMetaData,
                    config is CredentialConfig ? config : null,
                    config is TokenConfig ? config : null,
                  ),
                );
              } else {
                _backgroundLogger.e(
                  '[AndroidBackgroundHandler] Could not retrieve config from SharedPreferences. Cannot decline call.',
                );
              }
            } finally {
              if (!cleanupArmed) {
                tempDeclineClient.dispose();
              }
            }
          } catch (e) {
            _backgroundLogger.e(
              '[AndroidBackgroundHandler] Error processing decline: $e',
            );
          }
        } else {
          _backgroundLogger.i(
            '[AndroidBackgroundHandler] No metadata for decline action.',
          );
        }
        break;
      case Event.actionCallAccept:
        _backgroundLogger.i(
          '[AndroidBackgroundHandler] Call accepted via CallKit from background.',
        );
        // Store the accept intent for when the main app processes the initial data
        TelnyxClient.setPushMetaData(
          message.data,
          isAnswer: true,
          isDecline: false,
        );
        break;
      case Event.actionCallEnded:
        // Surface end observations belong to the main isolate's handler, and
        // only for a call that is still live locally. flutter_callkit_incoming
        // re-emits `actionCallEnded` for a call the app tears down itself
        // (for example after a remote hangup), so the background isolate
        // reports nothing here.
        break;
      default:
        break;
    }
  });
}

/// Android specific implementation of [PushNotificationHandler].
class AndroidPushNotificationHandler
    with WidgetsBindingObserver
    implements PushNotificationHandler {
  final _logger = Logger();

  Timer? _callKitHeartbeatTimer;

  @override
  Future<void> initialize() async {
    _logger.i('[PushNotificationHandler-Android] Initialize');
    _startCallKitOwnerHeartbeat();
    await _createNotificationChannel();
    _setupFCMListeners();
    _reportPushTokenRegistration();
    await _configureFCMForegroundHandling();
    _setupCallKitListener();
    _logger.i('[PushNotificationHandler-Android] Initialize complete.');
  }

  /// Keeps the CallKit ownership heartbeat fresh while this isolate lives.
  /// The FCM background isolate defers CallKit declines to this isolate while
  /// the heartbeat is fresh; once it goes stale (app terminated) the
  /// background isolate handles and reports declines itself.
  void _startCallKitOwnerHeartbeat() {
    _callKitHeartbeatTimer?.cancel();
    unawaited(ConfigHelper.touchCallKitOwnerHeartbeat());
    WidgetsBinding.instance.addObserver(this);
    _callKitHeartbeatTimer = Timer.periodic(
      _callKitHeartbeatPeriod,
      (_) => unawaited(ConfigHelper.touchCallKitOwnerHeartbeat()),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    unawaited(ConfigHelper.touchCallKitOwnerHeartbeat());
    if (state == AppLifecycleState.resumed) {
      _replayPendingPushReceipts();
    }
  }

  /// The main isolate saw an event it can report on: every pending background
  /// receipt no call consumed (a missed call the main isolate never handled)
  /// is replayed through the reporting owner exactly once.
  void _replayPendingPushReceipts() {
    unawaited(txClientViewModel.telnyxClient.replayPendingPushReceipts());
  }

  /// Reports push credential state as the app observes it: FCM token
  /// available/unavailable or failed with the provider error. Tokens are
  /// never included in the observation.
  Future<void> _reportPushTokenRegistration() async {
    // Apply the persisted DEV/PROD choice first: the client is constructed
    // for the default host, and an observation reported before the switch
    // would leave on the provisional (production) telemetry environment.
    await txClientViewModel.ensureEnvironmentApplied();
    final client = txClientViewModel.telnyxClient;
    try {
      final token = await FirebaseMessaging.instance.getToken();
      client.reportPushRegistration(
        state: token == null ? 'token_unavailable' : 'token_available',
        provider: 'fcm',
        reason: token == null ? 'integration_observed_no_usable_token' : null,
      );
    } catch (e) {
      client.reportPushRegistration(
        state: 'failed',
        provider: 'fcm',
        reason: 'registration_error',
        errorCode: e.toString(),
      );
    }
    // FlutterFire's firebase_messaging exposes no onDeletedMessages stream, so the
    // demo cannot observe `fcm_messages_deleted`. Hosts with a native
    // FirebaseMessagingService can still forward it via reportPushDiagnostic.
  }

  Future<void> _createNotificationChannel() async {
    _logger.i(
      '[PushNotificationHandler-Android] Creating notification channel...',
    );
    const AndroidNotificationChannel channel = AndroidNotificationChannel(
      'telnyx_call_channel', // id
      'Incoming Calls', // name
      description: 'Notifications for incoming Telnyx calls.',
      importance: Importance.max,
      playSound: true,
      audioAttributesUsage: AudioAttributesUsage.notificationRingtone,
    );

    final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
        FlutterLocalNotificationsPlugin();

    try {
      await flutterLocalNotificationsPlugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.createNotificationChannel(channel);
      _logger.i(
        '[PushNotificationHandler-Android] High importance notification channel created/updated.',
      );
    } catch (e) {
      _logger.e(
        '[PushNotificationHandler-Android] Failed to create notification channel: $e',
      );
    }
  }

  void _setupFCMListeners() {
    _logger.i(
      '[PushNotificationHandler-Android] Setting up FCM listeners (onMessage, onMessageOpenedApp)...',
    );
    // Setup foreground message listener
    FirebaseMessaging.onMessage.listen((RemoteMessage message) {
      _logger.i(
        '[PushNotificationHandler-Android] onMessage: Received foreground message: ${message.data}',
      );
      _replayPendingPushReceipts();
      _reportPushReceived(message);
      if (message.data['message'] != null &&
          message.data['message'].toString().toLowerCase() == 'missed call!') {
        _logger.i(
          '[PushNotificationHandler-Android] onMessage: Missed call notification',
        );
        _reportMissedCallRemoval(message);
        NotificationService.showMissedCallNotification(message);
        return;
      }
      // Show foreground notification using the service (which uses CallKitIncoming)
      _presentCallNotification(message);
      // Store metadata in case the app goes to background before user interaction
      TelnyxClient.setPushMetaData(message.data);
    });

    // Setup message opened app listener
    FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
      _logger.i(
        '[PushNotificationHandler-Android] onMessageOpenedApp: Message data: ${message.data}',
      );
      _replayPendingPushReceipts();
    });
  }

  /// Reports the FCM delivery callback observation for one push payload,
  /// carrying the same correlation keys the SDK will observe when the call is
  /// processed. A payload without a call or signaling identity is still
  /// reported, without a push context; nothing is invented.
  void _reportPushReceived(RemoteMessage message) {
    final metadata = _metadataFrom(message);
    unawaited(
      txClientViewModel.telnyxClient.reportPushNotificationReceived(
        source: PushObservationSource.fcmCallback,
        voiceSdkId: metadata?['voice_sdk_id'],
        callId: metadata?['call_id'],
        messageKind: message.data['message'] == null
            ? 'incoming_call'
            : 'missed_call',
        appState: _currentAppState(),
      ),
    );
  }

  /// Reports the incoming-call notification presentation: a request to the
  /// notification API and its result. The result is the API outcome only.
  Future<void> _presentCallNotification(RemoteMessage message) async {
    final client = txClientViewModel.telnyxClient;
    final metadata = _metadataFrom(message);
    final callId = metadata?['call_id'];
    final presentationStartedAt = DateTime.now().toUtc();
    if (callId != null) {
      await client.reportCallNotificationPresentationRequested(
        surface: 'android_notification',
        uiOwner: 'host_app',
        voiceSdkId: metadata?['voice_sdk_id'],
        callId: callId,
      );
    }
    await NotificationService.showNotification(message);
    if (callId != null) {
      await client.reportCallNotificationPresentationResult(
        surface: 'android_notification',
        uiOwner: 'host_app',
        succeeded: true,
        durationMs: DateTime.now()
            .toUtc()
            .difference(presentationStartedAt)
            .inMilliseconds
            .toDouble(),
        voiceSdkId: metadata?['voice_sdk_id'],
        callId: callId,
      );
    }
  }

  Map<String, dynamic>? _metadataFrom(RemoteMessage message) {
    final raw = message.data['metadata'];
    if (raw is! String) return null;
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  /// Reports the removal request the missed-call flow makes against the
  /// incoming-call notification before showing the missed-call entry. The
  /// request is observed; confirmed UI removal is not claimed.
  void _reportMissedCallRemoval(RemoteMessage message) {
    final metadata = _metadataFrom(message);
    unawaited(
      txClientViewModel.telnyxClient.reportCallNotificationRemovalRequested(
        surface: 'android_notification',
        uiOwner: 'host_app',
        reason: 'call_missed',
        voiceSdkId: metadata?['voice_sdk_id'],
        callId: metadata?['call_id'],
      ),
    );
  }

  String? _currentAppState() {
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == AppLifecycleState.resumed) return 'foreground';
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      return 'background';
    }
    return null;
  }

  Future<void> _configureFCMForegroundHandling() async {
    _logger.i(
      '[PushNotificationHandler-Android] Configuring FCM foreground presentation and requesting permissions...',
    );
    final FirebaseMessaging messaging = FirebaseMessaging.instance;

    // 1. Set presentation options for foreground
    await messaging.setForegroundNotificationPresentationOptions(
      alert: true,
      badge: true,
      sound: true,
    );
    _logger.i(
      '[PushNotificationHandler-Android] Foreground presentation options set.',
    );

    // 2. Request user permission (Required for Android 13+)
    final NotificationSettings settings = await messaging.requestPermission(
      alert: true,
      announcement: true,
      badge: true,
      carPlay: true,
      criticalAlert: true,
      provisional: true,
      sound: true,
    );
    _logger.i(
      '[PushNotificationHandler-Android] Notification permission requested. Status: ${settings.authorizationStatus}',
    );
  }

  void _setupCallKitListener() {
    _logger.i(
      '[PushNotificationHandler-Android] Setting up CallKit event listener...',
    );
    // Add CallKit listener for Android foreground/active state interactions
    // This catches events from notifications created by NotificationService
    FlutterCallkitIncoming.onEvent.listen((CallEvent? event) async {
      _logger.i(
        '[PushNotificationHandler-Android] onEvent: ${event?.event} :: ${event?.body}',
      );
      _replayPendingPushReceipts();
      unawaited(ConfigHelper.touchCallKitOwnerHeartbeat());
      // A programmatic CallKit end (for example the missed-call removal) is
      // re-emitted by the plugin as actionCallDecline. Consuming the fresh
      // mark here, before any surface action is reported, keeps the app's own
      // teardown from being treated as a user decline: no surface report, no
      // decline login, no endCall.
      if (event?.event == Event.actionCallDecline) {
        final metadata = _metadataFromBody(event?.body);
        String? callId = event?.body?['id']?.toString();
        if (callId == null || callId.isEmpty) {
          callId = metadata?['call_id'] as String?;
        }
        if (await ConfigHelper.consumeProgrammaticCallKitEnd(callId)) {
          _logger.i(
            '[PushNotificationHandler-Android] actionCallDecline for $callId is a programmatic CallKit end; not a user action.',
          );
          return;
        }
      }
      _reportSurfaceAction(event);
      switch (event!.event) {
        case Event.actionCallAccept:
          _logger.i(
            '[PushNotificationHandler-Android] actionCallAccept: Received. Metadata: ${event.body?['extra']?['metadata']}',
          );
          if (txClientViewModel.incomingInvitation != null) {
            _logger.i(
              '[PushNotificationHandler-Android] actionCallAccept: ViewModel has existing incomingInvitation. Accepting directly.',
            );
            await txClientViewModel.accept();
          } else {
            final metadata = event.body['extra']?['metadata'];
            if (metadata == null) {
              _logger.i(
                '[PushNotificationHandler-Android] actionCallAccept: Metadata missing. Accepting without push context.',
              );
              await txClientViewModel.accept();
            } else {
              _logger.i(
                '[PushNotificationHandler-Android] actionCallAccept: Metadata present. Calling processIncomingCallAction. Metadata: $metadata',
              );
              var decodedMetadata = metadata;
              if (metadata is String) {
                try {
                  decodedMetadata = jsonDecode(metadata);
                } catch (e) {
                  _logger.e(
                    '[PushNotificationHandler-Android] actionCallAccept: Error decoding metadata JSON: $e. Attempting direct accept.',
                  );
                  await txClientViewModel.accept(); // Fallback
                  return;
                }
              }
              // Call the handler's method to process the action, which will augment and call handlePush
              await processIncomingCallAction(
                decodedMetadata as Map<dynamic, dynamic>,
                isAnswer: true,
              );
            }
          }
          break;

        case Event.actionCallDecline:
          _logger.i(
            '[PushNotificationHandler-Android] actionCallDecline: Received. Metadata: ${event.body?['extra']?['metadata']}',
          );
          final declinedCallId = event.body?['id']?.toString();
          if (txClientViewModel.shouldIgnoreAndroidCallKitEvent(
            'decline',
            declinedCallId,
          )) {
            break;
          }
          final metadata = event.body['extra']?['metadata'];
          if (txClientViewModel.incomingInvitation != null ||
              txClientViewModel.currentCall != null) {
            if (declinedCallId != null &&
                declinedCallId.isNotEmpty &&
                txClientViewModel.incomingInvitation?.callID ==
                    declinedCallId) {
              _logger.i(
                '[PushNotificationHandler-Android] actionCallDecline: Rejecting matching incoming call $declinedCallId.',
              );
              txClientViewModel.rejectIncomingCall();
              break;
            }

            if (declinedCallId != null &&
                declinedCallId.isNotEmpty &&
                txClientViewModel.currentCall?.callId != declinedCallId) {
              _logger.i(
                '[PushNotificationHandler-Android] actionCallDecline: Ignoring stale decline event for $declinedCallId.',
              );
              break;
            }

            _logger.i(
              '[PushNotificationHandler-Android] actionCallDecline: Main client has existing call/invite. Using txClientViewModel.endCall().',
            );
            txClientViewModel.endCall();
          } else if (metadata == null) {
            _logger.i(
              '[PushNotificationHandler-Android] actionCallDecline: No metadata and no active call/invite in ViewModel.',
            );
            // If an ID is reliably available in event.body['id'], use it to end the specific CallKit call.
            if (event.body?['id'] != null &&
                event.body['id'].toString().isNotEmpty) {
              // The decline is user-visible the moment the plugin clears its
              // own ringing notification; ending the CallKit call (which
              // stops the plugin's call foreground service) is deferred until
              // the V2 records queued for this surface action are flushed.
              txClientViewModel.scheduleAndroidCallKitEnd(
                event.body['id'].toString(),
              );
            } else {
              _logger.w(
                '[PushNotificationHandler-Android] actionCallDecline: Could not end CallKit call without ID.',
              );
            }
          } else {
            _logger.i(
              '[PushNotificationHandler-Android] actionCallDecline: Metadata present. Using simplified decline logic with decline_push parameter. Metadata: $metadata',
            );
            var decodedMetadata = metadata;
            if (metadata is String) {
              try {
                decodedMetadata = jsonDecode(metadata);
              } catch (e) {
                _logger.e(
                  '[PushNotificationHandler-Android] actionCallDecline: Error decoding metadata JSON: $e. Unable to process decline.',
                );
                return;
              }
            }
            // Only one isolate may handle and report a notification decline.
            // The main-isolate heartbeat keeps the FCM background isolate out
            // while it is fresh, but a stale heartbeat can still leave both
            // listeners alive; a per-call_id claim makes it exactly one.
            final metadataMap = Map<String, dynamic>.from(
              decodedMetadata as Map,
            );
            final claimed = await ConfigHelper.claimPushDeclineHandling(
              metadataMap['call_id'] as String?,
            );
            if (!claimed) {
              _logger.i(
                '[PushNotificationHandler-Android] actionCallDecline: Another isolate already claimed decline handling for ${metadataMap['call_id']}.',
              );
              break;
            }
            // Use the simplified processIncomingCallAction approach with isDecline=true
            // This will trigger the new decline_push logic in TelnyxClient
            await processIncomingCallAction(metadataMap, isDecline: true);
          }
          break;

        // Handle other events like ended, timeout if needed from foreground CallKit interactions
        case Event.actionCallEnded:
          _logger.i(
            '[PushNotificationHandler-Android] actionCallEnded: Call ended event from CallKit.',
          );
          final endedCallId = event.body?['id']?.toString();
          if (txClientViewModel.shouldIgnoreAndroidCallKitEvent(
            'ended',
            endedCallId,
          )) {
            break;
          }
          if (endedCallId != null &&
              endedCallId.isNotEmpty &&
              !txClientViewModel.shouldReportAndroidCallKitEnd(endedCallId)) {
            // The plugin re-emits `actionCallEnded` for a call the app tears
            // down itself (for example after a remote hangup); that is not a
            // user end on a live call, so nothing is reported.
            break;
          }
          txClientViewModel.endCall();
          break;
        case Event.actionCallTimeout:
          _logger.i(
            '[PushNotificationHandler-Android] actionCallTimeout: Call timeout event from CallKit.',
          );
          final timedOutCallId = event.body?['id']?.toString();
          if (txClientViewModel.shouldIgnoreAndroidCallKitEvent(
            'timeout',
            timedOutCallId,
          )) {
            break;
          }
          if (timedOutCallId != null &&
              timedOutCallId.isNotEmpty &&
              txClientViewModel.currentCall?.callId != timedOutCallId) {
            break;
          }
          txClientViewModel.endCall();
          break;

        case Event.actionCallStart:
          _logger.i(
            '[PushNotificationHandler-Android] actionCallStart: Outgoing call started event from CallKit.',
          );
          // This event is triggered when an outgoing call is initiated
          // No specific action needed here as the call is already being handled by the view model
          break;

        default:
          _logger.i(
            '[PushNotificationHandler-Android] Unhandled CallKit event in foreground: ${event.event}',
          );
          break;
      }
    });
  }

  /// Reports an explicitly observed interaction on the notification surface.
  /// The event relay is a host-boundary observation, not the OS callback, so
  /// it is reported with `host_ui` and the surface the plugin owns.
  ///
  /// flutter_callkit_incoming re-emits `actionCallDecline` for a call
  /// notification it still owns when an in-app answered call is torn down; a
  /// surface decline is only real while the call is still ringing or
  /// unanswered for that call id.
  void _reportSurfaceAction(CallEvent? event) {
    final metadata = _metadataFromBody(event?.body);
    final callId = event?.body?['id']?.toString() ?? metadata?['call_id'];
    if (event?.event == Event.actionCallTimeout) {
      // flutter_callkit_incoming fires actionCallTimeout when its ring timer
      // expires — no human acted. Report the notification removal request
      // with the timeout reason instead of a surface action.
      unawaited(
        txClientViewModel.telnyxClient.reportCallNotificationRemovalRequested(
          surface: 'android_notification',
          uiOwner: 'host_app',
          reason: 'timeout',
          voiceSdkId: metadata?['voice_sdk_id'],
          callId: callId,
        ),
      );
      return;
    }
    String? action;
    switch (event?.event) {
      case Event.actionCallAccept:
        action = 'answer';
        break;
      case Event.actionCallDecline:
        action = 'decline';
        break;
      case Event.actionCallEnded:
        action = 'end';
        break;
      default:
        action = null;
    }
    if (action == null) {
      return;
    }
    if (action == 'decline' &&
        !AndroidCallKitSurfaceReporting.shouldReportDecline(
          declinedCallId: event?.body?['id']?.toString(),
          ringingCallId: txClientViewModel.incomingInvitation?.callID,
          answeredCallId: txClientViewModel.currentCall?.callId,
          ignoreCallKitEvent: txClientViewModel.shouldIgnoreAndroidCallKitEvent(
            'decline',
            event?.body?['id']?.toString(),
          ),
        )) {
      _logger.i(
        '[PushNotificationHandler-Android] actionCallDecline for a call that is not ringing; not reporting a surface decline.',
      );
      return;
    }
    if (action == 'end' &&
        !txClientViewModel.shouldReportAndroidCallKitEnd(
          event?.body?['id']?.toString(),
        )) {
      // flutter_callkit_incoming re-emits `actionCallEnded` for a call the
      // app tears down itself (for example after a remote hangup); that is
      // not a user end on a live call, so nothing is reported.
      _logger.i(
        '[PushNotificationHandler-Android] actionCallEnded for a call that is not live locally; not reporting a surface end.',
      );
      return;
    }
    unawaited(
      txClientViewModel.telnyxClient.reportCallNotificationAction(
        action: action,
        surface: 'android_notification',
        uiOwner: 'host_app',
        voiceSdkId: metadata?['voice_sdk_id'],
        callId: callId,
      ),
    );
  }

  Map<String, dynamic>? _metadataFromBody(dynamic body) {
    if (body is! Map) {
      return null;
    }
    final raw = (body['extra'] as Map?)?['metadata'];
    if (raw is String) {
      try {
        final decoded = jsonDecode(raw);
        return decoded is Map<String, dynamic> ? decoded : null;
      } catch (_) {
        return null;
      }
    }
    return raw is Map<String, dynamic> ? raw : null;
  }

  @override
  Future<void> processIncomingCallAction(
    Map<dynamic, dynamic> payload, {
    bool isAnswer = false,
    bool isDecline = false,
  }) async {
    _logger.i(
      '[PushNotificationHandler-Android] processIncomingCallAction. Payload: $payload, Answer: $isAnswer, Decline: $isDecline',
    );
    final Map<dynamic, dynamic> mutablePayload = Map.from(payload);
    if (isAnswer) mutablePayload['isAnswer'] = true;
    if (isDecline) mutablePayload['isDecline'] = true;

    await handlePush(mutablePayload);
  }

  @override
  Future<void> displayIncomingCallUi(Map<dynamic, dynamic> payload) async {
    _logger.i(
      '[PushNotificationHandler-Android] displayIncomingCallUi: Calling NotificationService.showNotification. Payload: $payload',
    );
    // For Android, NotificationService.showNotification creates the system notification which acts as the incoming call UI.
    try {
      final remoteMessage = RemoteMessage(
        data: Map<String, String>.from(
          payload.map(
            (key, value) => MapEntry(key.toString(), value.toString()),
          ),
        ),
      );
      await NotificationService.showNotification(remoteMessage);
    } catch (e) {
      _logger.e(
        '[PushNotificationHandler-Android] displayIncomingCallUi: Error creating RemoteMessage or showing notification: $e',
      );
    }
  }

  @override
  Future<String?> getPushToken() async {
    _logger.i('[PushNotificationHandler-Android] getPushToken');
    return FirebaseMessaging.instance.getToken();
  }

  @override
  Future<Map<String, dynamic>?> getInitialPushData() async {
    _logger.i('[PushNotificationHandler-Android] getInitialPushData');
    final RemoteMessage? initialMessage = await FirebaseMessaging.instance
        .getInitialMessage();
    if (initialMessage != null) {
      // Ignore a notification tapped long after delivery: the call invite it
      // pointed at can no longer be joined.
      final sentTime = initialMessage.sentTime;
      final ageMs = sentTime == null
          ? null
          : DateTime.now().difference(sentTime).inMilliseconds;
      if (ageMs != null &&
          ageMs > TelnyxClient.pushMetadataStaleAfter.inMilliseconds) {
        _logger.i(
          '[PushNotificationHandler-Android] getInitialPushData: Initial message older than '
          '${TelnyxClient.pushMetadataStaleAfter.inSeconds}s (${ageMs}ms); ignoring.',
        );
        TelnyxClient.clearPushMetaData();
        return null;
      }
      _logger.i(
        '[PushNotificationHandler-Android] getInitialPushData: Found initial message: ${initialMessage.data}',
      );
      return initialMessage.data;
    }
    // Fallback to getPushData from TelnyxClient for consistency with old flow, though getInitialMessage is preferred for FCM.
    final pushData = await TelnyxClient.getPushData();
    if (pushData != null) {
      _logger.i(
        '[PushNotificationHandler-Android] getInitialPushData: Found push data from SharedPreferences: $pushData',
      );
      return pushData;
    }
    // Fallback to active CallKit calls (handles terminated state when
    // FCM getInitialMessage returns null and SharedPreferences write
    // from background isolate didn't complete)
    try {
      final activeCalls = await FlutterCallkitIncoming.activeCalls();
      if (activeCalls.isNotEmpty) {
        final activeCall = activeCalls.first;
        final extra = activeCall['extra'];
        if (extra != null) {
          final metadata = extra['metadata'];
          if (metadata != null) {
            Map<String, dynamic> decodedMetadata;
            if (metadata is String) {
              decodedMetadata = Map<String, dynamic>.from(jsonDecode(metadata));
            } else {
              decodedMetadata = Map<String, dynamic>.from(metadata as Map);
            }
            _logger.i(
              '[PushNotificationHandler-Android] getInitialPushData: Found active CallKit call with metadata: $decodedMetadata',
            );
            return decodedMetadata;
          }
        }
      }
    } catch (e) {
      _logger.e(
        '[PushNotificationHandler-Android] getInitialPushData: Error checking active CallKit calls: $e',
      );
    }
    return null;
  }

  @override
  Future<void> showMissedCallNotification(Map<dynamic, dynamic> payload) async {
    _logger.i(
      '[PushNotificationHandler-Android] showMissedCallNotification. Payload: $payload',
    );
    await NotificationService.showMissedCallNotification(
      RemoteMessage(
        data: Map<String, String>.from(
          payload.map(
            (key, value) => MapEntry(key.toString(), value.toString()),
          ),
        ),
      ),
    );
  }

  @override
  void clearPushData() {
    _logger.i('[PushNotificationHandler-Android] clearPushData');
    TelnyxClient.clearPushMetaData();
  }

  @override
  bool isFirebaseInitialized() {
    final bool initialized = Firebase.apps.isNotEmpty;
    _logger.i(
      '[PushNotificationHandler-Android] isFirebaseInitialized: Returning $initialized',
    );
    return initialized;
  }
}
