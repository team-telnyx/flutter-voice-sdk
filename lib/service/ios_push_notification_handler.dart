import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_callkit_incoming/entities/call_event.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:logger/logger.dart';
import 'package:telnyx_flutter_webrtc/main.dart'; // For logger, txClientViewModel, handlePush
import 'package:telnyx_flutter_webrtc/service/push_notification_handler.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/model/connection_status.dart';
import 'package:telnyx_webrtc/model/push_notification.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:telnyx_flutter_webrtc/utils/config_helper.dart';

void _disposeTemporaryDeclineClientAfterDisconnect(TelnyxClient client) {
  var sawOpenConnection = false;
  var disposed = false;
  late final Timer fallbackTimer;

  Future<void> disposeOnce() async {
    if (disposed) return;

    disposed = true;
    fallbackTimer.cancel();
    // Give the V2 telemetry transport a bounded window to drain before the
    // owner shutdown rejects whatever is still queued.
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

/// iOS specific implementation of [PushNotificationHandler].
class IOSPushNotificationHandler implements PushNotificationHandler {
  final _logger = Logger();

  @override
  Future<void> initialize() async {
    _logger.i('[PushNotificationHandler-iOS] Initialize');
    // Set up the listener for events coming from CallKit interactions.
    _setupCallKitListener();
    _reportPushTokenRegistration();
    _logger.i('[PushNotificationHandler-iOS] Initialize complete.');
  }

  /// Reports push credential state as the app observes it: the VoIP push
  /// token (APNs) when one is available, or the provider failure the
  /// integration observed. Tokens are never included in the observation.
  Future<void> _reportPushTokenRegistration() async {
    // Apply the persisted DEV/PROD choice first so the observation leaves on
    // the telemetry environment the app actually selected.
    await txClientViewModel.ensureEnvironmentApplied();
    try {
      final token = await FlutterCallkitIncoming.getDevicePushTokenVoIP();
      _logger.i(
        '[PushNotificationHandler-iOS] VoIP push token available: ${token != null}',
      );
      txClientViewModel.telnyxClient.reportPushRegistration(
        state: token == null ? 'token_unavailable' : 'token_available',
        provider: 'apns',
        reason: token == null ? 'integration_observed_no_usable_token' : null,
      );
    } catch (e) {
      _logger.w(
        '[PushNotificationHandler-iOS] Push token registration failed: $e',
      );
      txClientViewModel.telnyxClient.reportPushRegistration(
        state: 'failed',
        provider: 'apns',
        reason: 'registration_error',
        errorCode: e.toString(),
      );
    }
  }

  /// Reports an explicitly observed interaction on the CallKit surface. The
  /// event relay is a host-boundary observation, not the CXProviderDelegate
  /// callback itself, so it is reported with `host_ui`.
  void _reportSurfaceAction(CallEvent? event) {
    final metadata = _metadataFromBody(event?.body);
    if (event?.event == Event.actionCallTimeout) {
      // flutter_callkit_incoming fires actionCallTimeout when its ring timer
      // expires — no human acted. Report the notification removal request
      // with the timeout reason instead of a surface action.
      unawaited(
        txClientViewModel.telnyxClient.reportCallNotificationRemovalRequested(
          surface: 'ios_callkit',
          uiOwner: 'system_callkit',
          reason: 'timeout',
          voiceSdkId: metadata?['voice_sdk_id'],
          callId: metadata?['call_id'],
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
    unawaited(
      txClientViewModel.telnyxClient.reportCallNotificationAction(
        action: action,
        surface: 'ios_callkit',
        uiOwner: 'system_callkit',
        voiceSdkId: metadata?['voice_sdk_id'],
        callId: metadata?['call_id'],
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

  void _setupCallKitListener() {
    _logger.i(
      '[PushNotificationHandler-iOS] Setting up CallKit event listener...',
    );
    FlutterCallkitIncoming.onEvent.listen((CallEvent? event) async {
      _logger.i(
        '[PushNotificationHandler-iOS] onEvent: ${event?.event} :: ${event?.body}',
      );
      unawaited(
        txClientViewModel.telnyxClient.replayPendingPushReceipts(),
      );
      _reportSurfaceAction(event);
      switch (event!.event) {
        case Event.actionCallIncoming:
          // This event means CallKit UI is shown. Metadata is from AppDelegate.
          if (event.body['extra']?['metadata'] == null) {
            _logger.i(
              '[PushNotificationHandler-iOS] actionCallIncoming: Push Data is null!',
            );
            return;
          }
          _logger.i(
            "[PushNotificationHandler-iOS] actionCallIncoming: Received from CallKit. Metadata: ${event.body['extra']['metadata']}",
          );
          final metadata = _metadataFromBody(event.body);
          await txClientViewModel.telnyxClient
              .reportCallNotificationPresentationRequested(
                surface: 'ios_callkit',
                uiOwner: 'system_callkit',
                observationSource: 'notification_api',
                voiceSdkId: metadata?['voice_sdk_id'],
                callId: metadata?['call_id'],
              );
          break;

        case Event.actionCallAccept:
          _logger.i(
            '[PushNotificationHandler-iOS] actionCallAccept: Received. Metadata: ${event.body?['extra']?['metadata']}',
          );
          if (txClientViewModel.incomingInvitation != null) {
            _logger.i(
              '[PushNotificationHandler-iOS] actionCallAccept: ViewModel has existing incomingInvitation. Accepting directly.',
            );
            await txClientViewModel.accept();
          } else {
            final metadata = event.body['extra']?['metadata'];
            if (metadata == null) {
              _logger.i(
                '[PushNotificationHandler-iOS] actionCallAccept: Metadata missing. Accepting without push context.',
              );
              await txClientViewModel.accept();
            } else {
              _logger.i(
                '[PushNotificationHandler-iOS] actionCallAccept: Metadata present. Calling processIncomingCallAction. Metadata: $metadata',
              );
              var decodedMetadata = metadata;
              if (metadata is String) {
                try {
                  decodedMetadata = jsonDecode(metadata);
                } catch (e) {
                  _logger.e(
                    '[PushNotificationHandler-iOS] actionCallAccept: Error decoding metadata JSON: $e. Attempting direct accept.',
                  );
                  await txClientViewModel.accept(); // Fallback
                  return;
                }
              }
              await processIncomingCallAction(
                decodedMetadata as Map<dynamic, dynamic>,
                isAnswer: true,
              );
            }
          }
          break;

        case Event.actionCallDecline:
          _logger.i(
            '[PushNotificationHandler-iOS] actionCallDecline: Received. Metadata: ${event.body?['extra']?['metadata']}',
          );
          final metadata = event.body['extra']?['metadata'];
          if (txClientViewModel.incomingInvitation != null ||
              txClientViewModel.currentCall != null) {
            _logger.i(
              '[PushNotificationHandler-iOS] actionCallDecline: Main client has existing call/invite. Using txClientViewModel.endCall().',
            );
            txClientViewModel.endCall();
          } else if (metadata == null) {
            _logger.i(
              '[PushNotificationHandler-iOS] actionCallDecline: No metadata and no active call/invite in ViewModel.',
            );
            // If an ID is reliably available in event.body['id'], use it to end the specific CallKit call.
            if (event.body?['id'] != null &&
                event.body['id'].toString().isNotEmpty) {
              await FlutterCallkitIncoming.endCall(event.body['id']);
            } else {
              _logger.w(
                '[PushNotificationHandler-iOS] actionCallDecline: Could not end CallKit call without ID.',
              );
            }
          } else {
            _logger.i(
              '[PushNotificationHandler-iOS] actionCallDecline: Metadata present. Using simplified decline logic with decline_push parameter. Metadata: $metadata',
            );
            var decodedMetadata = metadata;
            if (metadata is String) {
              try {
                decodedMetadata = jsonDecode(metadata);
              } catch (e) {
                _logger.e(
                  '[PushNotificationHandler-iOS] actionCallDecline: Error decoding metadata JSON: $e. Unable to process decline.',
                );
                return;
              }
            }
            // Using temporary client logic as established
            final Map<dynamic, dynamic> eventData = Map<dynamic, dynamic>.from(
              decodedMetadata as Map,
            );
            final PushMetaData pushMetaData = PushMetaData.fromJson(eventData)
              ..isDecline = true;
            final tempDeclineClient = TelnyxClient();
            var cleanupArmed = false;
            try {
              final config = await ConfigHelper.getTelnyxConfigFromPrefs();
              _logger.i(
                '[PushNotificationHandler-iOS] actionCallDecline: Temp client attempting to handlePushNotification. Config :: $config',
              );
              if (config != null) {
                // Apply the persisted environment so the temp decline client
                // uses the same host the footer shows.
                tempDeclineClient.setServerConfiguration(
                  await ConfigHelper.getServerConfigurationFromPrefs(),
                );
                await tempDeclineClient.reportCallNotificationAction(
                  action: 'decline',
                  surface: 'ios_callkit',
                  uiOwner: 'system_callkit',
                  observationSource: 'host_ui',
                  voiceSdkId: pushMetaData.voiceSdkId,
                  callId: pushMetaData.callId,
                );
                _disposeTemporaryDeclineClientAfterDisconnect(
                  tempDeclineClient,
                );
                cleanupArmed = true;
                tempDeclineClient.handlePushNotification(
                  pushMetaData,
                  config is CredentialConfig ? config : null,
                  config is TokenConfig ? config : null,
                );
              } else {
                _logger.e(
                  '[PushNotificationHandler-iOS] actionCallDecline: Could not get config for temp client.',
                );
              }
            } finally {
              if (!cleanupArmed) {
                tempDeclineClient.dispose();
              }
            }
          }
          break;

        case Event.actionCallEnded:
          _logger.i(
            '[PushNotificationHandler-iOS] actionCallEnded: Call ended event from CallKit.',
          );
          txClientViewModel.endCall();
          break;

        case Event.actionCallTimeout:
          _logger.i(
            '[PushNotificationHandler-iOS] actionCallTimeout: Call timeout event from CallKit.',
          );
          txClientViewModel.endCall();
          break;
        default:
          _logger.i(
            '[PushNotificationHandler-iOS] Unhandled CallKit event: ${event.event}',
          );
          break;
      }
    });
  }

  @override
  Future<void> processIncomingCallAction(
    Map<dynamic, dynamic> payload, {
    bool isAnswer = false,
    bool isDecline = false,
  }) async {
    _logger.i(
      '[PushNotificationHandler-iOS] processIncomingCallAction. Payload: $payload, Answer: $isAnswer, Decline: $isDecline',
    );
    final Map<dynamic, dynamic> mutablePayload = Map.from(payload);
    if (isAnswer) mutablePayload['isAnswer'] = true;
    if (isDecline) mutablePayload['isDecline'] = true;
    // This will call the global handlePush which then calls txClientViewModel.handlePushNotification
    await handlePush(mutablePayload);
  }

  @override
  Future<void> displayIncomingCallUi(Map<dynamic, dynamic> payload) async {
    _logger.i(
      '[PushNotificationHandler-iOS] displayIncomingCallUi: Primarily handled by native AppDelegate.swift. Payload: $payload',
    );
  }

  @override
  Future<String?> getPushToken() async {
    _logger.i('[PushNotificationHandler-iOS] getPushToken');
    if (Platform.isIOS) {
      return await FlutterCallkitIncoming.getDevicePushTokenVoIP();
    }
    return null;
  }

  @override
  Future<Map<String, dynamic>?> getInitialPushData() async {
    _logger.i(
      '[PushNotificationHandler-iOS] getInitialPushData: Not typically used in the same way as Android. CallKit events drive the flow.',
    );
    // iOS flow is primarily driven by CallKit events after app launch.
    // No direct equivalent to FCM's getInitialMessage for VoIP pushes in this context.
    return null;
  }

  @override
  Future<void> showMissedCallNotification(Map<dynamic, dynamic> payload) async {
    _logger.i(
      '[PushNotificationHandler-iOS] showMissedCallNotification: Not implemented for iOS in this handler. Relies on CallKits native missed call handling. Payload: $payload',
    );
    // iOS CallKit handles its own missed call notifications/badges typically.
  }

  @override
  void clearPushData() {
    _logger.i('[PushNotificationHandler-iOS] clearPushData');
    TelnyxClient.clearPushMetaData(); // Uses the static TelnyxClient method
  }

  @override
  bool isFirebaseInitialized() {
    // iOS part of this app does not directly use Firebase for VoIP push notifications (it uses CallKit/PushKit).
    // Firebase might be used for other purposes, but from this handler's perspective for push,
    // it doesn't manage Firebase initialization itself in the same way Android FCM flow does.
    // If Firebase is initialized globally (e.g. for Analytics), checking Firebase.apps.isNotEmpty could be valid.
    final bool initialized =
        Firebase.apps.isNotEmpty; // Check if any app is initialized
    _logger.i(
      '[PushNotificationHandler-iOS] isFirebaseInitialized: Returning $initialized',
    );
    return initialized;
  }
}
