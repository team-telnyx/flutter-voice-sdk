import 'dart:io';
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_callkit_incoming/entities/call_kit_params.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:fluttertoast/fluttertoast.dart';
import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_flutter_webrtc/file_logger.dart';
import 'package:telnyx_flutter_webrtc/model/call_history_entry.dart';
import 'package:telnyx_flutter_webrtc/provider/profile_provider.dart';
import 'package:telnyx_flutter_webrtc/service/call_history_service.dart';
import 'package:telnyx_flutter_webrtc/utils/background_detector.dart';
import 'package:telnyx_flutter_webrtc/utils/secure_credential_store.dart';
import 'package:telnyx_flutter_webrtc/utils/theme.dart';
import 'package:telnyx_webrtc/call.dart';
import 'package:telnyx_webrtc/call_manager.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/call_termination_reason.dart';
import 'package:telnyx_webrtc/model/socket_method.dart';
import 'package:telnyx_webrtc/model/telnyx_message.dart';
import 'package:telnyx_webrtc/model/telnyx_socket_error.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_error_event.dart';
import 'package:telnyx_webrtc/model/errors/telnyx_warning_event.dart';
import 'package:telnyx_webrtc/utils/latency_tracker.dart';
import 'package:telnyx_webrtc/model/verto/receive/received_message_body.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/model/connection_status.dart';
import 'package:telnyx_webrtc/model/push_notification.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/model/call_quality_metrics.dart';
import 'package:telnyx_webrtc/model/transcript_item.dart';
import 'package:telnyx_webrtc/model/audio_codec.dart';
import 'package:telnyx_webrtc/model/audio_constraints.dart';
import 'package:telnyx_webrtc/model/socket_connection_metrics.dart';
import 'package:telnyx_webrtc/model/tx_server_configuration.dart';
import 'package:telnyx_flutter_webrtc/utils/config_helper.dart';
import 'package:telnyx_flutter_webrtc/utils/media_recovery_helper.dart';
import 'package:telnyx_flutter_webrtc/utils/call_acceptance_guard.dart';
import 'package:telnyx_flutter_webrtc/utils/android_callkit_flush_stop.dart';
import 'package:telnyx_flutter_webrtc/service/notification_service.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

enum CallStateStatus {
  disconnected,
  idle,
  ringing,
  ongoingInvitation,
  connectingToCall,
  ongoingCall,
}

class TelnyxClientViewModel with ChangeNotifier {
  final logger = Logger();
  final TelnyxClient _telnyxClient = TelnyxClient();
  final SecureCredentialStore _secureCredentials = SecureCredentialStore();

  /// The SDK client owned by this view model. Exposed so push-notification
  /// surfaces (FCM, flutter_callkit_incoming, PushKit handlers) can report
  /// their native-push observations through the optional Call Report V2
  /// reporting hooks without the SDK inventing anything it cannot see.
  TelnyxClient get telnyxClient => _telnyxClient;

  bool _registered = false;
  bool _connected = false;
  ConnectionStatus _connectionStatus = ConnectionStatus.disconnected;
  bool _loggingIn = false;
  bool callFromPush = false;
  bool _speakerPhone = false;
  bool _mute = false;
  bool _hold = false;
  bool _isAssistantMode = false;
  bool _useTrickleIce = false;
  bool _mutedMicOnStart = false;
  bool _isSwappingCalls =
      false; // true during hold+accept or end+accept to prevent state flapping
  List<AudioCodec> _supportedCodecs = [];
  List<AudioCodec> _preferredCodecs = [];
  AudioConstraints _audioConstraints = AudioConstraints.enabled();

  CredentialConfig? _credentialConfig;
  TokenConfig? _tokenConfig;
  IncomingInviteParams? _incomingInvite;
  final CallAcceptanceGuard _callAcceptanceGuard = CallAcceptanceGuard();
  DateTime? _ignoreAndroidCallKitEventsUntil;
  CallQualityMetrics? _callQualityMetrics;
  List<TranscriptItem> _transcript = [];
  SocketConnectionMetrics? _connectionMetrics;

  String _localName = '';
  String _localNumber = '';

  // Call history tracking
  String? _currentCallDestination;
  CallDirection? _currentCallDirection;

  // Call termination reason tracking
  CallTerminationReason? _lastTerminationReason;

  String? _errorDialogMessage;

  String? get errorDialogMessage => _errorDialogMessage;

  void _setErrorDialog(String message) {
    _errorDialogMessage = message;
    notifyListeners();
  }

  void clearErrorDialog() {
    _errorDialogMessage = null;
    notifyListeners();
  }

  bool get registered {
    return _registered;
  }

  bool get connected {
    return _connected;
  }

  ConnectionStatus get connectionStatus {
    return _connectionStatus;
  }

  bool get loggingIn {
    return _loggingIn;
  }

  bool get speakerPhoneState {
    return _speakerPhone;
  }

  CallQualityMetrics? get callQualityMetrics {
    return _callQualityMetrics;
  }

  SocketConnectionMetrics? get connectionMetrics {
    return _connectionMetrics;
  }

  bool get muteState {
    return _mute;
  }

  bool get holdState {
    return _hold;
  }

  bool get isAssistantMode {
    return _isAssistantMode;
  }

  bool get useTrickleIce => _useTrickleIce;

  void toggleTrickleIce() {
    _useTrickleIce = !_useTrickleIce;
    notifyListeners();
  }

  bool get mutedMicOnStart => _mutedMicOnStart;

  List<AudioCodec> get supportedCodecs => _supportedCodecs;

  List<AudioCodec> get preferredCodecs => _preferredCodecs;

  AudioConstraints get audioConstraints => _audioConstraints;

  String get sessionId {
    return _telnyxClient.sessid;
  }

  /// Returns whether autoReconnect is enabled for the client
  bool get isAutoReconnectEnabled {
    return _telnyxClient.isAutoReconnectEnabled();
  }

  /// Returns the current connection retry count
  int get connectionRetryCount {
    return _telnyxClient.getConnectionRetryCount();
  }

  CallStateStatus _callState = CallStateStatus.disconnected;

  CallStateStatus get callState => _callState;

  set callState(CallStateStatus newState) {
    _callState = newState;
    notifyListeners();
  }

  Call? _currentCall;

  Call? get currentCall {
    // Prefer the CallManager-tracked current call for multi-call correctness.
    // Fall back to the raw calls map for single-call scenarios.
    return _telnyxClient.callManager.currentCall ??
        _telnyxClient.calls.values.firstOrNull;
  }

  /// The CallManager instance from the TelnyxClient.
  /// Use this to query multi-call state (hasActiveCall, heldCalls, etc.).
  CallManager get callManager => _telnyxClient.callManager;

  /// Whether there is an active call that would conflict with accepting a new one.
  bool get hasActiveCall => _telnyxClient.callManager.hasActiveCall;

  /// The list of calls currently on hold.
  List<Call> get heldCalls => _telnyxClient.callManager.heldCalls;

  /// The SDK's latency tracker, used by the diagnostics view to read
  /// registration and call setup timings. Exposes both a broadcast stream
  /// (`latencyMetricsStream`) and point-in-time getters.
  LatencyTracker get latencyTracker => _telnyxClient.latencyTracker;

  /// The config the client is currently connected with, whichever of the two
  /// credential/token flavours was used. Null before the first connect.
  /// The diagnostics view reads the debug fields off this.
  Config? get activeConfig => _credentialConfig ?? _tokenConfig;

  IncomingInviteParams? get incomingInvitation {
    return _incomingInvite;
  }

  bool shouldIgnoreAndroidCallKitEvent(String eventName, String? callId) {
    final ignoreUntil = _ignoreAndroidCallKitEventsUntil;
    final shouldIgnore =
        ignoreUntil != null && DateTime.now().isBefore(ignoreUntil);
    if (!shouldIgnore) {
      _ignoreAndroidCallKitEventsUntil = null;
    }
    return shouldIgnore;
  }

  /// Whether an Android CallKit `ended` event for [eventCallId] is a user end
  /// gesture: the call it names is still live locally and was not already
  /// ended by the app or the SDK. flutter_callkit_incoming re-emits
  /// `actionCallEnded` for a call the app tears down itself (for example
  /// after a remote hangup or an in-app end); those events carry no user
  /// intent and must not be reported as an end action.
  bool shouldReportAndroidCallKitEnd(String? eventCallId) {
    if (eventCallId == null || eventCallId.isEmpty) {
      return false;
    }
    final call = currentCall;
    if (call == null || call.callId != eventCallId) {
      return false;
    }
    switch (call.callState) {
      case CallState.done:
      case CallState.error:
      case CallState.dropped:
        return false;
      default:
        return true;
    }
  }

  /// The deferred CallKit teardown for ended calls (t057): the
  /// flutter_callkit_incoming foreground service stops only after the
  /// Call Report V2 records of the ended call are flushed, so a backgrounded
  /// app keeps its network long enough to deliver them. Never called on iOS
  /// or web (iOS ends CallKit calls immediately, unchanged).
  AndroidCallkitFlushStop? _androidCallkitFlushStop;

  AndroidCallkitFlushStop get androidCallkitFlushStop =>
      _androidCallkitFlushStop ??= AndroidCallkitFlushStop(
        flush: _telnyxClient.awaitCallReportV2Flush,
        endCallkit: (ids, {required clearAll}) async {
          // The plugin re-emits `actionCallEnded`/`actionCallDecline` for
          // entries the app tears down itself; suppress the surface report
          // for this window, as the immediate teardowns do today.
          _ignoreAndroidCallKitEventsUntil = DateTime.now().add(
            const Duration(seconds: 2),
          );
          if (clearAll) {
            await FlutterCallkitIncoming.endAllCalls();
            return;
          }
          for (final id in ids) {
            await FlutterCallkitIncoming.endCall(id);
          }
        },
        callkitLive: () => true,
        callActive: () =>
            _telnyxClient.calls.isNotEmpty || _incomingInvite != null,
      );

  /// Ends the CallKit call [callId] (which stops the plugin's call foreground
  /// service) after the Call Report V2 flush of the ended call completes
  /// (bounded). With [clearAll] every CallKit entry is ended once no call is
  /// live. Android-only: a no-op elsewhere.
  void scheduleAndroidCallKitEnd(String? callId, {bool clearAll = false}) {
    if (kIsWeb || !Platform.isAndroid) return;
    androidCallkitFlushStop.schedule(callId: callId, clearAll: clearAll);
  }

  /// State flow for inbound audio levels list
  final List<double> _inboundAudioLevels = [];

  List<double> get inboundAudioLevels => List.unmodifiable(_inboundAudioLevels);

  /// State flow for outbound audio levels list
  final List<double> _outboundAudioLevels = [];

  List<double> get outboundAudioLevels =>
      List.unmodifiable(_outboundAudioLevels);

  /// Maximum number of audio levels to keep in memory
  static const int maxAudioLevels = 100;

  /// Gets the current conversation transcript
  List<TranscriptItem> get transcript => List.unmodifiable(_transcript);

  CallTerminationReason? get lastTerminationReason => _lastTerminationReason;

  void resetCallInfo() {
    logger.i('TxClientViewModel :: Reset Call Info');
    BackgroundDetector.ignore = false;
    _incomingInvite = null;
    _callAcceptanceGuard.reset();
    _currentCall = null;
    _speakerPhone = false;
    _mute = false;
    _hold = false;
    callState = CallStateStatus.idle;
    _callQualityMetrics = null;
    setPushCallStatus(false);

    // Clear audio level lists
    _inboundAudioLevels.clear();
    _outboundAudioLevels.clear();

    // Clear transcript
    _transcript.clear();
    _telnyxClient.clearTranscript();

    // Reset call history tracking
    _currentCallDestination = null;
    _currentCallDirection = null;

    // Reset termination reason after a delay to allow UI to show it
    Timer(const Duration(seconds: 5), () {
      _lastTerminationReason = null;
      notifyListeners();
    });

    notifyListeners();
  }

  String? _getCurrentProfileId() {
    if (_credentialConfig != null) {
      return 'sip_${_credentialConfig!.sipUser.hashCode}';
    } else if (_tokenConfig != null) {
      return 'token_${_tokenConfig!.sipToken.hashCode}';
    }
    return null;
  }

  Future<void> _addCallToHistory({
    required String destination,
    required CallDirection direction,
    bool wasAnswered = false,
  }) async {
    final profileId = _getCurrentProfileId();
    if (profileId == null) return;

    final entry = CallHistoryEntry(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      destination: destination,
      direction: direction,
      timestamp: DateTime.now(),
      wasAnswered: wasAnswered,
    );

    await CallHistoryService.addCallHistoryEntry(
      profileId: profileId,
      entry: entry,
    );
  }

  void setPushCallStatus(bool isFromPush) {
    callFromPush = isFromPush;

    if (isFromPush) {
      logger.i('Entering push call context.');
    } else {
      logger.i('Exiting push call context / Resetting state.');
      callState = CallStateStatus.idle;
    }
    notifyListeners();
  }

  void observeCurrentCall() {
    logger.i(
      'TelnyxClientViewModel.observeCurrentCall: Setting up call observation for callId: ${currentCall?.callId}',
    );

    // Set up call quality callback to receive metrics every 100ms
    currentCall?.onCallQualityChange = (metrics) {
      _callQualityMetrics = metrics;

      // Update audio level lists directly from metrics (now coming every 100ms)
      _inboundAudioLevels.add(metrics.inboundAudioLevel);
      while (_inboundAudioLevels.length > maxAudioLevels) {
        _inboundAudioLevels.removeAt(0);
      }

      _outboundAudioLevels.add(metrics.outboundAudioLevel);
      while (_outboundAudioLevels.length > maxAudioLevels) {
        _outboundAudioLevels.removeAt(0);
      }

      notifyListeners();
    };

    currentCall?.callHandler.onCallStateChanged = (CallState state) {
      logger.i(
        'TelnyxClientViewModel.observeCurrentCall: Call State changed to :: $state for callId: ${currentCall?.callId}',
      );
      switch (state) {
        case CallState.newCall:
          logger.i('New Call');
          break;
        case CallState.connecting:
          logger.i('Connecting');
          if (!_isSwappingCalls) {
            _callState = CallStateStatus.connectingToCall;
          }
          notifyListeners();
          break;
        case CallState.ringing:
          if (_callState == CallStateStatus.connectingToCall) {
            // Ringing state as a result of an invitation after a push notification reaction - ignore invitation as we should be connecting and auto answering
            return;
          }
          if (!_isSwappingCalls) {
            _callState = CallStateStatus.ongoingInvitation;
          }
          notifyListeners();
          break;
        case CallState.active:
          logger.i(
            'TelnyxClientViewModel.observeCurrentCall: Current call is Active. Call ID: ${currentCall?.callId}',
          );
          _isSwappingCalls = false; // Swap complete, clear the flag
          if (!kIsWeb && Platform.isIOS) {
            final String? callKitKnownUuid =
                _incomingInvite?.callID ?? currentCall?.callId;
            if (callKitKnownUuid != null && callKitKnownUuid.isNotEmpty) {
              logger.i(
                'TelnyxClientViewModel.observeCurrentCall: Calling FlutterCallkitIncoming.setCallConnected for UUID: $callKitKnownUuid',
              );
              FlutterCallkitIncoming.setCallConnected(callKitKnownUuid);
            } else {
              logger.w(
                'TelnyxClientViewModel.observeCurrentCall: Could not determine CallKit UUID to setCallConnected.',
              );
            }
          }

          _callState = CallStateStatus.ongoingCall;
          notifyListeners();
          break;
        case CallState.held:
          logger.i('Held');
          break;
        case CallState.done:
          logger.i('Call done : ${state.terminationReason}');
          _isSwappingCalls = false;

          // Store the termination reason for display
          _lastTerminationReason = state.terminationReason;

          // Save call to history
          if (_currentCallDestination != null &&
              _currentCallDirection != null) {
            final wasAnswered = _callState == CallStateStatus.ongoingCall;
            _addCallToHistory(
              destination: _currentCallDestination!,
              direction: _currentCallDirection!,
              wasAnswered: wasAnswered,
            );
          }

          if (!kIsWeb) {
            if (currentCall?.callId != null || _incomingInvite != null) {
              final callKitId =
                  currentCall?.callId ?? _incomingInvite?.callID ?? '';
              if (Platform.isAndroid) {
                scheduleAndroidCallKitEnd(callKitId);
              } else {
                FlutterCallkitIncoming.endCall(callKitId);
              }
            }
          }
          break;
        case CallState.error:
          logger.i('error');
          _setErrorDialog(
            'An error occurred during the call: ${state.networkReason?.message}',
          );
          break;
        case CallState.reconnecting:
          logger.i('reconnecting - ${state.networkReason?.message}');
          break;
        case CallState.dropped:
          logger.i('dropped - ${state.networkReason?.message}');
          break;
        case CallState.renegotiation:
          logger.i('Renegotiation');
          break;
      }
    };
  }

  Future<void> _saveCredentialsForAutoLogin(Config config) async {
    await _clearConfigForAutoLogin();
    final prefs = await SharedPreferences.getInstance();
    if (config is TokenConfig) {
      await _secureCredentials.write(
        SecureCredentialStore.tokenKey,
        config.sipToken,
      );
    } else if (config is CredentialConfig) {
      await prefs.setString('sipUser', config.sipUser);
      await _secureCredentials.write(
        SecureCredentialStore.sipPasswordKey,
        config.sipPassword,
      );
    }
    await prefs.setString('sipName', config.sipCallerIDName);
    await prefs.setString('sipNumber', config.sipCallerIDNumber);
    if (config.notificationToken != null) {
      await _secureCredentials.write(
        SecureCredentialStore.notificationTokenKey,
        config.notificationToken!,
      );
    }
    await prefs.setBool('forceRelayCandidate', config.forceRelayCandidate);
  }

  Future<void> _clearConfigForAutoLogin() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('sipUser');
    await prefs.remove('sipName');
    await prefs.remove('sipNumber');
    await prefs.remove('forceRelayCandidate');
    await prefs.remove('useTrickleIce');
    await _secureCredentials.clear();
    for (final key in SecureCredentialStore.legacyPlainTextKeys) {
      await prefs.remove(key);
    }
  }

  void observeResponses() {
    // Observe Socket Messages Received
    _telnyxClient
      ..onConnectionStateChanged = (ConnectionStatus status) {
        logger.i('TxClientViewModel :: Connection state changed: $status');
        if (_connectionStatus != status) {
          _connectionStatus = status;
          // Update the legacy _connected field for backward compatibility
          _connected =
              status == ConnectionStatus.connected ||
              status == ConnectionStatus.clientReady;
          notifyListeners();
        }
      }
      ..onConnectionMetricsUpdate = (SocketConnectionMetrics metrics) {
        logger.d(
          'TxClientViewModel :: Connection metrics updated: ${metrics.quality}',
        );
        _connectionMetrics = metrics;
        notifyListeners();
      }
      ..onSocketMessageReceived = (TelnyxMessage message) async {
        logger.i(
          'TxClientViewModel :: observeResponses :: Socket :: ${message.message}',
        );
        switch (message.socketMethod) {
          case SocketMethod.clientReady:
            {
              if (_credentialConfig != null) {
                await _saveCredentialsForAutoLogin(_credentialConfig!);
              } else if (_tokenConfig != null) {
                await _saveCredentialsForAutoLogin(_tokenConfig!);
              }

              _registered = true;
              // Connection state is now managed by onConnectionStateChanged callback
              logger.i(
                'TxClientViewModel :: observeResponses : Registered :: $_registered',
              );
              if (callState != CallStateStatus.connectingToCall &&
                  callState != CallStateStatus.ongoingCall) {
                callState = CallStateStatus.idle;
              }
              // Load supported codecs after successful registration
              await loadSupportedCodecs();
              break;
            }
          case SocketMethod.invite:
            {
              logger.i(
                'ObserveResponses :: Received INVITE. callFromPush: $callFromPush, waitingForInvite: $waitingForInvite, hasActiveCall: ${_telnyxClient.callManager.hasActiveCall}',
              );
              _incomingInvite = message.message.inviteParams;

              // Track incoming call for history
              if (_incomingInvite != null) {
                _currentCallDestination =
                    _incomingInvite!.callerIdNumber ?? 'Unknown';
                _currentCallDirection = CallDirection.incoming;
              }

              if (waitingForInvite) {
                logger.i(
                  'ObserveResponses :: Invite received while waiting, calling _performAccept.',
                );
                final invite = _incomingInvite!;
                if (_callAcceptanceGuard.tryClaim(invite.callID)) {
                  try {
                    await _performAccept(invite);
                  } catch (_) {
                    _callAcceptanceGuard.release(invite.callID);
                    rethrow;
                  }
                } else {
                  logger.i(
                    'ObserveResponses :: Duplicate push accept ignored for call ${invite.callID}.',
                  );
                }
              } else if (!callFromPush) {
                logger.i(
                  'ObserveResponses :: Invite - Not from push, showing notification.',
                );
                callState = CallStateStatus.ongoingInvitation;
                observeCurrentCall();
                await NotificationService.showIncomingCallUi(
                  callId: _incomingInvite!.callID!,
                  callerName: _incomingInvite!.callerIdName ?? 'Unknown Caller',
                  callerNumber:
                      _incomingInvite!.callerIdNumber ?? 'Unknown Number',
                );
                notifyListeners();
              } else {
                // Invite received, was from push, but we weren't explicitly waiting.
                // Monitor state, but don't auto-accept here unless the SDK failed.
                logger.i(
                  'ObserveResponses :: Invite received, was from push but NOT waiting. Monitoring state.',
                );
                callState = CallStateStatus.ongoingInvitation;
                observeCurrentCall();
                notifyListeners();
              }

              logger.i(
                'customheaders :: ${message.message.dialogParams?.customHeaders}',
              );
              break;
            }
          case SocketMethod.answer:
            {
              callState = CallStateStatus.ongoingCall;
              notifyListeners();
              break;
            }
          case SocketMethod.ringing:
            {
              callState = CallStateStatus.ringing;
              notifyListeners();
              break;
            }
          case SocketMethod.bye:
            {
              logger.i(
                'TxClientViewModel :: observeResponses :: Received BYE message: ${message.message}',
              );

              // Identify which call ended via byeParams.callID
              final byeCallId = message.message.byeParams?.callID;
              final bool isCurrentCall =
                  byeCallId != null && byeCallId == currentCall?.callId;

              logger.i(
                'TxClientViewModel :: BYE for callId: $byeCallId, isCurrentCall: $isCurrentCall, remaining calls: ${_telnyxClient.calls.length}',
              );

              // Extract termination reason from BYE message if available
              CallTerminationReason? terminationReason;
              if (message.message.byeParams != null) {
                final byeParams = message.message.byeParams!;
                if (byeParams.cause != null || byeParams.sipCode != null) {
                  terminationReason = CallTerminationReason(
                    cause: byeParams.cause,
                    causeCode: byeParams.causeCode,
                    sipCode: byeParams.sipCode,
                    sipReason: byeParams.sipReason,
                  );

                  // Store the termination reason for display
                  _lastTerminationReason = terminationReason;

                  logger.i(
                    'TxClientViewModel :: observeResponses :: Extracted termination reason from BYE: $terminationReason',
                  );
                }
              }

              // Save call to history
              if (_currentCallDestination != null &&
                  _currentCallDirection != null) {
                final wasAnswered = _callState == CallStateStatus.ongoingCall;
                await _addCallToHistory(
                  destination: _currentCallDestination!,
                  direction: _currentCallDirection!,
                  wasAnswered: wasAnswered,
                );
              }

              // End the specific CallKit call for the BYE'd call
              if (!kIsWeb && byeCallId != null) {
                try {
                  if (Platform.isAndroid) {
                    if (byeCallId != currentCall?.callId) {
                      _ignoreAndroidCallKitEventsUntil = DateTime.now().add(
                        const Duration(seconds: 1),
                      );
                    }
                    scheduleAndroidCallKitEnd(byeCallId);
                  } else {
                    await FlutterCallkitIncoming.endCall(byeCallId);
                  }
                } catch (e) {
                  logger.w('Failed to end CallKit call $byeCallId: $e');
                }
              }

              // NOTE: The SDK fires onSocketMessageReceived BEFORE it removes
              // the call from the calls map and calls callManager.onByeReceived.
              // So we must exclude the BYE'd call when checking for remaining calls.
              final remainingCalls = _telnyxClient.calls.values
                  .where((c) => c.callId != byeCallId)
                  .toList();

              if (remainingCalls.isNotEmpty) {
                // There are still other active calls — don't go idle.
                // Try to find the current call from CallManager, but skip the
                // BYE'd call (CallManager hasn't processed the BYE yet either).
                var remainingCurrent = _telnyxClient.callManager.currentCall;
                if (remainingCurrent == null ||
                    remainingCurrent.callId == byeCallId) {
                  // CallManager still points to the BYE'd call — look for a
                  // held call or any other remaining call.
                  remainingCurrent =
                      _telnyxClient.callManager.getLastHeldCall() ??
                      remainingCalls.first;
                }
                logger.i(
                  'TxClientViewModel :: BYE for $byeCallId, switching to remaining call ${remainingCurrent.callId}',
                );
                _currentCall = remainingCurrent;
                _hold = false;

                // Unhold the remaining call if it's currently held.
                // (The SDK's callManager.onByeReceived will also do this,
                // but it runs after our handler, so we do it proactively.)
                if (remainingCurrent.callState == CallState.held) {
                  logger.i(
                    'TxClientViewModel :: Unholding remaining call ${remainingCurrent.callId}',
                  );
                  remainingCurrent.onHoldUnholdPressed();
                }

                callState = CallStateStatus.ongoingCall;
                observeCurrentCall();

                // Update call tracking for the now-current call
                _currentCallDestination =
                    remainingCurrent.sessionDestinationNumber.isNotEmpty
                    ? remainingCurrent.sessionDestinationNumber
                    : remainingCurrent.sessionCallerNumber;
                _currentCallDirection = CallDirection.incoming; // best guess
              } else {
                // No other calls remain — go idle
                logger.i(
                  'TxClientViewModel :: BYE for $byeCallId, no remaining calls. Going idle.',
                );
                callState = CallStateStatus.idle;
                await _clearLingeringAndroidCallKit();

                // Handle iOS push-specific cleanup
                if (!kIsWeb && Platform.isIOS) {
                  if (callFromPush) {
                    await FlutterCallkitIncoming.endCall(
                      _incomingInvite?.callID ?? '',
                    );
                    if (WidgetsBinding.instance.lifecycleState !=
                        AppLifecycleState.resumed) {
                      _telnyxClient.disconnect();
                    }
                  }
                }

                resetCallInfo();
              }
              break;
            }
          case SocketMethod.aiConversation:
            {
              logger.i(
                'TelnyxClientViewModel.observeResponses :: Received AI Conversation message: ${message.message}',
              );
              // Handle AI conversation messages if needed
              break;
            }
        }
        notifyListeners();

        if (!kIsWeb) {
          final messageLogger = await FileLogger.getInstance();
          await messageLogger.writeLog(message.toString());
        }
      }
      // Observe Socket Error Messages
      //
      // ⚠️ DEPRECATED: This callback is kept for backward compatibility only.
      // New code should use [onTelnyxError] below or the planned `client.errors`
      // stream. The legacy TelnyxSocketError only covers 5 error codes (-32000
      // through -32004); the new structured API covers 24 error codes across
      // SDP, media, call-control, transport, auth, ICE, network, and session
      // categories. This callback will be removed in v3.0.0.
      // ignore: deprecated_member_use
      ..onSocketErrorReceived = (TelnyxSocketError error) {
        _setErrorDialog(
          formatSignalingErrorMessage(error.errorCode, error.errorMessage),
        );

        switch (error.errorCode) {
          //ToDo Error handling here depends on the requirement of the SDK implementor and the use case
          case -32000:
            {
              //Todo handle token error (try again, sign user out and move to login screen, etc)
              logger.i(
                '${error.errorMessage} :: The token is invalid or expired',
              );
              _loggingIn = false;
              _registered = false;
              break;
            }
          case -32001:
            {
              //Todo handle credential error (try again, sign user out and move to login screen, etc)
              _loggingIn = false;
              _registered = false;
              logger.i('${error.errorMessage} :: The Credential is invalid');
              break;
            }
          case -32002:
            {
              //Todo handle codec error (end call and show error message, call back, etc)
              logger.i(
                '${error.errorMessage} :: There was an issue with the SDP Handshake, likely due to invalid ICE Candidates',
              );
              break;
            }
          case -32003:
            {
              //Todo handle gateway timeout error (try again, check network connection, etc)
              logger.i(
                '${error.errorMessage} :: It is taking too long to register with the gateway',
              );
              _connected = false;
              _registered = false;
              break;
            }
          case -32004:
            {
              //ToDo hande gateway failure error (try again, check network connection, etc)
              logger.i(
                '${error.errorMessage} :: Registration with the gateway has failed',
              );
              _connected = false;
              _registered = false;
              break;
            }
        }
        notifyListeners();
      }
      // ── Structured Error API (VSDK-415) ──────────────────────────────
      //
      // These callbacks fire alongside the legacy onSocketErrorReceived
      // above — never instead of it. They provide rich TelnyxError objects
      // with code, name, message, description, causes, solutions, and fatal
      // flag. A media recovery event is recoverable (offers resume()/
      // reject()).
      //
      // When the stream API is available (planned next minor), you can also
      // use:
      //
      //   client.errors.listen((event) { ... });
      //   client.warnings.listen((event) { ... });
      //
      // The stream API wraps the same emission pipeline and composes
      // naturally with StreamBuilder, Riverpod, or Bloc.
      ..onTelnyxError = (Object event) {
        if (event is TelnyxMediaRecoveryErrorEvent) {
          logger.i(
            'Structured recoverable media error [${event.error.code}] '
            '${event.error.name} for call ${event.callId}',
          );
          // Recover the inbound call: request the mic permission and resume()
          // when granted, otherwise reject() (VSDK-417). Fail-safe internally.
          unawaited(resolveMediaRecovery(event));
        } else if (event is TelnyxErrorEvent) {
          final error = event.error;
          logger.i(
            'Structured error [${error.code}] ${error.name}: '
            '${error.message}',
          );
          // Show a user-facing dialog for fatal errors.
          if (error.fatal) {
            _setErrorDialog(
              '${error.message}\n\n'
              'Code: ${error.code}\n'
              '${error.description}',
            );
          }
        }
      }
      // ── Structured Warning API (VSDK-415/416) ───────────────────────
      //
      // Warnings are non-fatal degraded conditions (high jitter, low MOS,
      // ICE connectivity lost, etc.). Use them for quality indicators and
      // toast notifications. When the stream API is available, use:
      //
      //   client.warnings.listen((event) { ... });
      ..onTelnyxWarning = (TelnyxWarningEvent event) {
        final warning = event.warning;
        logger.i(
          'Structured warning [${warning.code}] ${warning.name}'
          '${event.reason != null ? ' — ${event.reason}' : ''}',
        );
        // Show a toast for quality warnings so the user is aware.
        Fluttertoast.showToast(
          msg: '⚠️ ${warning.message}',
          toastLength: Toast.LENGTH_SHORT,
          gravity: ToastGravity.BOTTOM,
          timeInSecForIosWeb: 2,
          backgroundColor: Colors.orange,
          textColor: Colors.white,
        );
      }
      // Observe Transcript Updates
      ..onTranscriptUpdate = (List<TranscriptItem> transcriptItems) {
        _transcript = transcriptItems;
        notifyListeners();
      };
  }

  String formatSignalingErrorMessage(int causeCode, String message) {
    switch (causeCode) {
      case -32000:
        return 'Token registration error: $message';
      case -32001:
        return 'Credential registration error: $message';
      case -32002:
        return 'Codec error: $message';
      case -32003:
        return 'Gateway registration timeout: $message';
      case -32004:
        return 'Gateway registration failed: $message';
      default:
        if (message.contains('Call not found')) {
          return 'Call not found: The specified call cannot be found';
        }
        return message;
    }
  }

  /// Clears every flutter_callkit_incoming entry once no call remains.
  ///
  /// On Android the CallKit entry is keyed by the push `call_id`, which can
  /// differ from the SDK call id a BYE names, so ending by the BYE'd id can
  /// leave the accepted push call in `activeCalls()`. The launch-time
  /// fallback in `getInitialPushData` would then re-handle that finished call
  /// on every later launch (an `isAnswer` push that times out). The
  /// `actionCallEnded` events this triggers are ignored: no call is live.
  Future<void> _clearLingeringAndroidCallKit() async {
    if (kIsWeb || !Platform.isAndroid) return;
    TelnyxClient.clearPushMetaData();
    scheduleAndroidCallKitEnd(null, clearAll: true);
  }

  void _endCallFromPush(bool fromBye) {
    if (!kIsWeb && Platform.isIOS) {
      // end Call for Callkit on iOS
      FlutterCallkitIncoming.endCall(
        currentCall?.callId ?? _incomingInvite!.callID!,
      );
      if (!fromBye) {
        _telnyxClient.calls.values.firstOrNull?.endCall();
      }
      // Attempt to end the call if still present and disconnect from the socket to logout - this enables us to receive further push notifications after
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        _telnyxClient.disconnect();
      }
    }
    resetCallInfo();
  }

  Future<void> handlePushNotification(
    PushMetaData pushMetaData,
    CredentialConfig? credentialConfig,
    TokenConfig? tokenConfig,
  ) async {
    logger.i(
      'TelnyxClientViewModel.handlePushNotification: Called with PushMetaData: ${pushMetaData.toJson()}',
    );
    // The persisted environment flag must be loaded (and its host applied)
    // before the SDK opens the socket; otherwise a fresh-launch push answer
    // would dial PROD while the footer shows "Development".
    await ensureEnvironmentApplied();
    await _telnyxClient.handlePushNotification(
      pushMetaData,
      credentialConfig,
      tokenConfig,
    );
  }

  void disconnect() {
    TelnyxClient.clearPushMetaData();
    _telnyxClient.disconnect();
    callState = CallStateStatus.disconnected;
    _loggingIn = false;
    _registered = false;
    _connected = false; // Will be updated by onConnectionStateChanged callback
    _isAssistantMode = false;
    notifyListeners();
  }

  /// The [ProfileProvider] this view model derives the environment flag from.
  /// Attached by main.dart so every connect path reads the same persisted
  /// value the UI footer shows.
  ProfileProvider? _profileProvider;

  /// Attaches the shared [ProfileProvider] instance. Call once during app
  /// startup, before any connect path can run.
  void attachProfileProvider(ProfileProvider provider) {
    _profileProvider = provider;
  }

  /// Awaits persisted profile state and applies the matching server
  /// configuration so the socket host matches the environment the footer
  /// shows. Connect paths must call this before opening a socket.
  Future<void> ensureEnvironmentApplied() async {
    final provider = _profileProvider;
    if (provider != null && !provider.isLoaded) {
      await provider.ready;
    }
    setDevEnvironment(provider?.isDevEnvironment ?? false);
  }

  /// Sets the server environment for TURN/STUN servers.
  ///
  /// When [isDev] is true, the SDK will use development TURN/STUN servers.
  /// When [isDev] is false, the SDK will use production TURN/STUN servers.
  ///
  /// This should be called before connecting to the socket.
  void setDevEnvironment(bool isDev) {
    if (isDev) {
      _telnyxClient.setServerConfiguration(TxServerConfiguration.development());
      logger.i('TelnyxClientViewModel :: Switched to Development environment');
    } else {
      _telnyxClient.setServerConfiguration(TxServerConfiguration.production());
      logger.i('TelnyxClientViewModel :: Switched to Production environment');
    }
    notifyListeners();
  }

  Future<void> login(CredentialConfig credentialConfig) async {
    _loggingIn = true;
    notifyListeners();

    _localName = credentialConfig.sipCallerIDName;
    _localNumber = credentialConfig.sipCallerIDNumber;
    _credentialConfig = credentialConfig;
    await ensureEnvironmentApplied();
    _telnyxClient.connectWithCredential(credentialConfig);
    observeResponses();
  }

  Future<void> loginWithToken(TokenConfig tokenConfig) async {
    _loggingIn = true;
    notifyListeners();

    _localName = tokenConfig.sipCallerIDName;
    _localNumber = tokenConfig.sipCallerIDNumber;
    _tokenConfig = tokenConfig;
    await ensureEnvironmentApplied();
    _telnyxClient.connectWithToken(tokenConfig);
    observeResponses();
  }

  Future<void> anonymousLogin({
    required String targetId,
    String targetType = 'ai_assistant',
    String? targetVersionId,
    String? conversationId,
    Map<String, dynamic>? userVariables,
    bool reconnection = false,
  }) async {
    _loggingIn = true;
    _isAssistantMode = true;
    notifyListeners();

    _localName = 'Anonymous User';
    _localNumber = 'anonymous';
    await ensureEnvironmentApplied();
    _telnyxClient.anonymousLogin(
      targetId: targetId,
      targetType: targetType,
      targetVersionId: targetVersionId,
      conversationId: conversationId,
      userVariables: userVariables,
      reconnection: reconnection,
      logLevel: LogLevel.all,
    );
    observeResponses();
  }

  void call(String destination) {
    // Set BackgroundDetector to ignore lifecycle events during outbound calls
    BackgroundDetector.ignore = true;

    // Set call state to connectingToCall immediately to prevent multiple calls
    callState = CallStateStatus.connectingToCall;

    _currentCall = _telnyxClient.newInvite(
      _localName,
      _localNumber,
      destination,
      '',
      customHeaders: {'X-Header-1': 'Value1', 'X-Header-2': 'Value2'},
      preferredCodecs: _preferredCodecs.isNotEmpty ? _preferredCodecs : null,
      audioConstraints: _audioConstraints,
      debug: true,
      useTrickleIce: _useTrickleIce,
      mutedMicOnStart: _mutedMicOnStart,
    );

    logger.i(
      'TelnyxClientViewModel.call: Call initiated to $destination. Call ID: ${_currentCall?.callId}. Muted on start: $_mutedMicOnStart',
    );

    if (_preferredCodecs.isNotEmpty) {
      logger.i(
        'TelnyxClientViewModel.call: Using preferred codecs: ${_preferredCodecs.map((c) => c.mimeType).join(', ')}',
      );
    }

    // Track outgoing call for history
    _currentCallDestination = destination;
    _currentCallDirection = CallDirection.outgoing;

    // Call NotificationService to handle the CallKit UI for outgoing call
    if (_currentCall?.callId != null) {
      NotificationService.startOutgoingCallNotification(
        callId: _currentCall!.callId!,
        callerName: _localName, // Or however the caller should be represented
        handle: destination,
        // extra: {} // Optionally pass any extra data if needed
      );
    }

    observeCurrentCall();

    // Update mute state to match mutedMicOnStart setting AFTER observeCurrentCall
    if (_mutedMicOnStart) {
      _mute = true;
      notifyListeners();
    }
  }

  void sendConversationMessage(
    String message, {
    List<String>? base64Images,
    @Deprecated(
      'Use base64Images parameter instead for better support of multiple images',
    )
    String? base64Image,
  }) {
    try {
      final images =
          base64Images ??
          (base64Image != null && base64Image.isNotEmpty
              ? <String>[base64Image]
              : null);
      currentCall?.sendConversationMessage(message, base64Images: images);
    } catch (e) {
      logger.e('Error sending conversation message: $e');
    }
  }

  bool waitingForInvite = false;

  /// Returns the stored CredentialConfig or TokenConfig, preferring Credential.
  /// Uses [ConfigHelper] for retrieval.
  Future<Object?> getConfig() async {
    logger.i('[TelnyxClientViewModel] getConfig: Using ConfigHelper...');
    return ConfigHelper.getTelnyxConfigFromPrefs();
  }

  Future<void> accept({
    bool acceptFromPush = false,
    Map<dynamic, dynamic>? pushData,
  }) async {
    logger.i(
      'TelnyxClientViewModel.accept: Called. acceptFromPush: $acceptFromPush, _incomingInvite exists: ${_incomingInvite != null}, callState: $callState. pushData: $pushData',
    );

    final invite = _incomingInvite;

    // Claim this invite synchronously, before activeCalls() or any other await.
    // CallKit may deliver duplicate CXAnswerCallAction events within the same
    // event-loop window; a state-only guard set after an await is racy.
    if (invite != null && !_callAcceptanceGuard.tryClaim(invite.callID)) {
      logger.i('Accept :: Duplicate accept ignored for call ${invite.callID}.');
      return;
    }

    if (!kIsWeb) {
      await FlutterCallkitIncoming.activeCalls().then((value) {
        logger.i(
          'TelnyxClientViewModel.accept: ${value.length} Active CallKit calls before accept $value',
        );
      });
    }

    // Host-side answer gesture observed at the SDK boundary; the SDK reports
    // its own push-driven answer separately through `call_action`.
    await telnyxClient.reportCallAction(action: 'answer', callId: invite?.callID);

    // Prevent processing if already connecting or ongoing
    // Note: connectingToCall check is important to prevent re-entry
    if (callState == CallStateStatus.connectingToCall ||
        callState == CallStateStatus.ongoingCall) {
      logger.i(
        'Accept :: Already connecting or in a call, ignoring request :: $callState',
      );
      _callAcceptanceGuard.release(invite?.callID);
      return;
    }

    // --- Main Acceptance Logic ---
    if (invite != null) {
      // Invite is ready NOW. Perform the acceptance actions.
      try {
        await _performAccept(invite);
      } catch (_) {
        _callAcceptanceGuard.release(invite.callID);
        rethrow;
      }
    } else if (acceptFromPush) {
      // Accept intent came from push, but invite hasn't arrived. Set up waiting state.
      logger.i(
        'Accept :: Invite not present yet (from push), setting waiting state.',
      );
      waitingForInvite = true;
      callState = CallStateStatus.connectingToCall;
      notifyListeners();
    } else {
      // Accept was called unexpectedly without an invite and not from a push trigger.
      logger.w(
        'Accept :: Called without an incoming invite and not from push context. State: $callState',
      );
    }
  }

  // Private helper to contain the actual acceptance steps
  Future<void> _performAccept(IncomingInviteParams invite) async {
    logger.i(
      'TelnyxClientViewModel._performAccept: Performing accept actions for call ${invite.callID}, caller: ${invite.callerIdName}/${invite.callerIdNumber}. Muted on start: $_mutedMicOnStart',
    );

    // Activate iOS audio session before accepting the call.
    // When using manual audio management (useManualAudio = true), the audio session in AppDelegate.swift
    // must be explicitly activated for microphone audio to function correctly.
    // This notifies CallKit that the call is connected, triggering the audio session
    // activation callback in the AppDelegate.
    if (!kIsWeb && Platform.isIOS && invite.callID != null) {
      try {
        await FlutterCallkitIncoming.setCallConnected(invite.callID!);
        logger.i(
          'TelnyxClientViewModel._performAccept: iOS audio session activated',
        );
      } catch (e) {
        logger.w(
          'TelnyxClientViewModel._performAccept: Failed to activate iOS audio session: $e',
        );
      }
    }

    // Set state definitively before async gaps
    callState = CallStateStatus.connectingToCall;
    waitingForInvite = false; // Ensure this is reset
    notifyListeners();

    try {
      if (_preferredCodecs.isNotEmpty) {
        logger.i(
          'TelnyxClientViewModel.acceptCall: Using preferred codecs: ${_preferredCodecs.map((c) => c.mimeType).join(', ')}',
        );
      }

      _currentCall = _telnyxClient.acceptCall(
        invite,
        _localName,
        _localNumber,
        'State',
        customHeaders: {},
        audioConstraints: _audioConstraints,
        debug: true,
        useTrickleIce: _useTrickleIce,
        mutedMicOnStart: _mutedMicOnStart,
      );
      _incomingInvite = null;

      observeCurrentCall();

      // Update mute state to match mutedMicOnStart setting AFTER observeCurrentCall
      if (_mutedMicOnStart) {
        _mute = true;
        notifyListeners();
      }

      if (!kIsWeb) {
        if (Platform.isIOS) {
          logger.i(
            'TelnyxClientViewModel._performAccept: Call acceptance initiated with SDK. Waiting for CallState.active to confirm connection with CallKit.',
          );
        } else if (Platform.isAndroid) {
          final CallKitParams callKitParams = CallKitParams(
            id: invite.callID,
            nameCaller: invite.callerIdName,
            handle: invite.callerIdNumber,
            appName: 'Telnyx Flutter Voice',
            type: 0,
          );
          try {
            await FlutterCallkitIncoming.hideCallkitIncoming(callKitParams);
            logger.i(
              'Accept :: Android hideCallkitIncoming for ${invite.callID}',
            );
          } catch (e) {
            logger.e('Accept :: Error hiding CallKit UI: $e');
          }
        }
      }
    } catch (e) {
      logger.e('Error during _performAccept: $e');
      callState = CallStateStatus.idle;
      waitingForInvite = false;
      notifyListeners();
      rethrow;
    }
  }

  /// Accepts an incoming call by putting the current active call on hold.
  ///
  /// Use this when the user wants to hold the current call and answer the
  /// incoming call. If there is no active call, this falls back to a normal
  /// accept.
  Future<void> holdCurrentAndAcceptIncoming() async {
    if (_incomingInvite == null) {
      logger.w('holdCurrentAndAcceptIncoming: No incoming invite');
      return;
    }

    // Capture the invite into a local before we clear `_incomingInvite` below.
    // The Android hide-CallKit block reads fields off the invite after the
    // null-out, which would otherwise throw a Null check operator error and
    // trip the outer try/catch (flipping the UI to idle and leaving the
    // incoming-call notification visible).
    final incomingInvite = _incomingInvite!;

    logger.i(
      'TelnyxClientViewModel.holdCurrentAndAcceptIncoming: Holding current call and accepting incoming ${incomingInvite.callID}',
    );

    // Don't set connectingToCall — we still have an active call context.
    // The new call will transition through ringing → active via observeCurrentCall().
    waitingForInvite = false;
    _isSwappingCalls = true;

    try {
      _currentCall = _telnyxClient.holdCurrentAndAcceptIncoming(
        incomingInvite.callID!,
        incomingInvite,
        _localName,
        _localNumber,
        'State',
        customHeaders: {},
        audioConstraints: _audioConstraints,
        debug: true,
        useTrickleIce: _useTrickleIce,
        mutedMicOnStart: _mutedMicOnStart,
      );
      _incomingInvite = null;

      // The new call may briefly be in ringing/connecting state, but we should
      // show the ongoing call UI (hold button, etc.) rather than a spinner.
      // The observeCurrentCall callback will transition to ongoingCall once active.
      callState = CallStateStatus.ongoingCall;
      _hold = false; // We're now on the new call, not held
      observeCurrentCall();
      notifyListeners();

      if (_mutedMicOnStart) {
        _mute = true;
        notifyListeners();
      }

      // Hide incoming call notification on Android
      if (!kIsWeb && Platform.isAndroid) {
        final CallKitParams callKitParams = CallKitParams(
          id: incomingInvite.callID,
          nameCaller: incomingInvite.callerIdName,
          handle: incomingInvite.callerIdNumber,
          appName: 'Telnyx Flutter Voice',
          type: 0,
        );
        try {
          await FlutterCallkitIncoming.hideCallkitIncoming(callKitParams);
        } catch (e) {
          logger.e(
            'holdCurrentAndAcceptIncoming :: Error hiding CallKit UI: $e',
          );
        }
      }
    } catch (e) {
      logger.e('Error during holdCurrentAndAcceptIncoming: $e');
      _isSwappingCalls = false;
      callState = CallStateStatus.idle;
      notifyListeners();
    }
  }

  /// Accepts an incoming call by ending the current active call.
  ///
  /// Use this when the user wants to hang up the current call and answer the
  /// incoming call. If there is no active call, this falls back to a normal
  /// accept.
  Future<void> endCurrentAndAcceptIncoming() async {
    if (_incomingInvite == null) {
      logger.w('endCurrentAndAcceptIncoming: No incoming invite');
      return;
    }

    // Capture the invite into a local before we clear `_incomingInvite` below.
    // The Android hide-CallKit block reads fields off the invite after the
    // null-out, which would otherwise throw a Null check operator error and
    // trip the outer try/catch (flipping the UI to idle and leaving the
    // incoming-call notification visible).
    final incomingInvite = _incomingInvite!;

    logger.i(
      'TelnyxClientViewModel.endCurrentAndAcceptIncoming: Ending current call and accepting incoming ${incomingInvite.callID}',
    );

    // Don't set connectingToCall — we're swapping calls, not waiting for initial connection.
    waitingForInvite = false;
    _isSwappingCalls = true;

    try {
      _currentCall = _telnyxClient.endCurrentAndAcceptIncoming(
        incomingInvite.callID!,
        incomingInvite,
        _localName,
        _localNumber,
        'State',
        customHeaders: {},
        audioConstraints: _audioConstraints,
        debug: true,
        useTrickleIce: _useTrickleIce,
        mutedMicOnStart: _mutedMicOnStart,
      );
      _incomingInvite = null;

      // The new call should transition through ringing → active via observeCurrentCall().
      // Show ongoing call UI immediately (not spinner).
      callState = CallStateStatus.ongoingCall;
      _hold = false;
      observeCurrentCall();
      notifyListeners();

      if (_mutedMicOnStart) {
        _mute = true;
        notifyListeners();
      }

      // Hide incoming call notification on Android
      if (!kIsWeb && Platform.isAndroid) {
        final CallKitParams callKitParams = CallKitParams(
          id: incomingInvite.callID,
          nameCaller: incomingInvite.callerIdName,
          handle: incomingInvite.callerIdNumber,
          appName: 'Telnyx Flutter Voice',
          type: 0,
        );
        try {
          await FlutterCallkitIncoming.hideCallkitIncoming(callKitParams);
        } catch (e) {
          logger.e(
            'endCurrentAndAcceptIncoming :: Error hiding CallKit UI: $e',
          );
        }
      }
    } catch (e) {
      logger.e('Error during endCurrentAndAcceptIncoming: $e');
      _isSwappingCalls = false;
      callState = CallStateStatus.idle;
      notifyListeners();
    }
  }

  /// Rejects the incoming call without affecting the current active call.
  void rejectIncomingCall() {
    if (_incomingInvite == null) {
      logger.w('rejectIncomingCall: No incoming invite');
      return;
    }

    logger.i(
      'TelnyxClientViewModel.rejectIncomingCall: Rejecting incoming call ${_incomingInvite!.callID}',
    );

    // The call is being declined: consume the stored push handoff for this
    // call so a later launch cannot re-handle the already-declined delivery.
    unawaited(
      TelnyxClient.clearPushMetaDataForCall(_incomingInvite!.callID),
    );
    unawaited(
      telnyxClient.reportCallAction(
        action: 'decline',
        callId: _incomingInvite!.callID,
      ),
    );
    _telnyxClient.rejectCall(_incomingInvite!.callID!);
    _incomingInvite = null;
    callState = CallStateStatus.ongoingCall; // Still in the original call
    notifyListeners();
  }

  void endCall({bool endfromCallScreen = false}) {
    logger.i(' Platform ::: endfromCallScreen :: $endfromCallScreen');
    if (currentCall == null) {
      logger.i('Current Call is null');
    } else {
      logger.i('Current Call is not null');
    }

    // A remote hangup is not a user action: flutter_callkit_incoming
    // re-emits `actionCallEnded` for a call the app tears down itself, and
    // the SDK may already be tearing the call down here. Report the end user
    // action only while the call being ended is still live locally.
    final callToEnd = currentCall;
    if (callToEnd != null &&
        shouldReportAndroidCallKitEnd(callToEnd.callId)) {
      unawaited(
        telnyxClient.reportCallAction(
          action: 'end',
          callId: callToEnd.callId,
        ),
      );
    }

    if (!kIsWeb && Platform.isIOS) {
      /* when end call from CallScreen we need to tell Callkit to end the call as well
       */
      if (endfromCallScreen && callFromPush) {
        // end Call for Callkit on iOS
        _endCallFromPush(false);
        logger.i('end Call: Call from Push $callFromPush');
      } else {
        logger.i('end Call: Call from CallScreen $callFromPush');
        // end Call normally on iOS
        currentCall?.endCall();
      }
    } else if (kIsWeb || Platform.isAndroid) {
      currentCall?.endCall();
    }

    // After ending the current call, check if CallManager auto-restored a held call.
    // If so, stay in ongoingCall state instead of going idle.
    final restoredCall = _telnyxClient.callManager.currentCall;
    if (restoredCall != null &&
        restoredCall.callState != CallState.done &&
        restoredCall.callState != CallState.error) {
      logger.i(
        'endCall: CallManager restored held call ${restoredCall.callId}. Staying in ongoingCall.',
      );
      _currentCall = restoredCall;
      _hold = false;
      _callState = CallStateStatus.ongoingCall;
      _currentCallDestination = restoredCall.sessionDestinationNumber.isNotEmpty
          ? restoredCall.sessionDestinationNumber
          : restoredCall.sessionCallerNumber;
      _currentCallDirection = CallDirection.incoming; // best guess
      observeCurrentCall();
    } else if (_telnyxClient.calls.isEmpty) {
      _callState = CallStateStatus.idle;
      unawaited(_clearLingeringAndroidCallKit());
    } else {
      // Edge case: calls map not empty but no currentCall
      _callState = CallStateStatus.idle;
      unawaited(_clearLingeringAndroidCallKit());
    }
    notifyListeners();
  }

  void dtmf(String tone) {
    currentCall?.dtmf(tone);
  }

  void muteUnmute() {
    _mute = !_mute;
    _currentCall?.onMuteUnmutePressed();
    notifyListeners();
  }

  void holdUnhold() {
    _hold = !_hold;
    currentCall?.onHoldUnholdPressed();
    notifyListeners();
  }

  void toggleSpeakerPhone() {
    if (kIsWeb) {
      Fluttertoast.showToast(
        msg: 'Toggling loud speaker is disabled on the web client',
        toastLength: Toast.LENGTH_SHORT,
        gravity: ToastGravity.BOTTOM,
        timeInSecForIosWeb: 1,
        backgroundColor: telnyx_green,
        textColor: Colors.white,
      );
      return;
    }
    _speakerPhone = !_speakerPhone;
    currentCall?.enableSpeakerPhone(_speakerPhone);
    notifyListeners();
  }

  void exportLogs() async {
    final messageLogger = await FileLogger.getInstance();
    final logContents = await messageLogger.exportLogs();
    logger.i('Log Contents :: $logContents');
    //ToDo: Implement log export
  }

  void disablePushNotifications() {
    _telnyxClient.disablePushNotifications();
  }

  /// Loads the supported audio codecs from the WebRTC capabilities
  Future<void> loadSupportedCodecs() async {
    try {
      _supportedCodecs = await _telnyxClient.getSupportedAudioCodecs();
      logger.i(
        'TelnyxClientViewModel.loadSupportedCodecs: Loaded ${_supportedCodecs.length} supported codecs',
      );
      for (final codec in _supportedCodecs) {
        logger.d(
          'Possible Supported codec: ${codec.mimeType} - ${codec.clockRate}Hz - ${codec.channels} channels',
        );
      }
      notifyListeners();
    } catch (e) {
      logger.e(
        'TelnyxClientViewModel.loadSupportedCodecs: Error loading codecs: $e',
      );
    }
  }

  /// Sets the preferred audio codecs for outgoing calls
  void setPreferredCodecs(List<AudioCodec> codecs) {
    _preferredCodecs = List.from(codecs);
    logger.i(
      'TelnyxClientViewModel.setPreferredCodecs: Set ${_preferredCodecs.length} preferred codecs: ${_preferredCodecs.map((c) => c.mimeType).join(', ')}',
    );
    notifyListeners();
  }

  /// Sets the audio constraints for WebRTC calls
  void setAudioConstraints(AudioConstraints constraints) {
    _audioConstraints = constraints;
    logger.i(
      'TelnyxClientViewModel.setAudioConstraints: Set audio constraints - echoCancellation: ${constraints.echoCancellation}, noiseSuppression: ${constraints.noiseSuppression}, autoGainControl: ${constraints.autoGainControl}',
    );
    notifyListeners();
  }

  /// Sets whether the microphone should be muted when starting or answering a call
  void setMutedMicOnStart(bool muted) {
    _mutedMicOnStart = muted;
    logger.i(
      'TelnyxClientViewModel.setMutedMicOnStart: Set mutedMicOnStart to $muted',
    );
    notifyListeners();
  }

  /// Adds a codec to the preferred codecs list
  void addPreferredCodec(AudioCodec codec) {
    if (!_preferredCodecs.any(
      (c) => c.mimeType == codec.mimeType && c.clockRate == codec.clockRate,
    )) {
      _preferredCodecs.add(codec);
      logger.i(
        'TelnyxClientViewModel.addPreferredCodec: Added ${codec.mimeType} to preferred codecs',
      );
      notifyListeners();
    }
  }

  /// Removes a codec from the preferred codecs list
  void removePreferredCodec(AudioCodec codec) {
    _preferredCodecs.removeWhere(
      (c) => c.mimeType == codec.mimeType && c.clockRate == codec.clockRate,
    );
    logger.i(
      'TelnyxClientViewModel.removePreferredCodec: Removed ${codec.mimeType} from preferred codecs',
    );
    notifyListeners();
  }

  /// Clears all preferred codecs
  void clearPreferredCodecs() {
    _preferredCodecs.clear();
    logger.i(
      'TelnyxClientViewModel.clearPreferredCodecs: Cleared all preferred codecs',
    );
    notifyListeners();
  }

  /// Forces ICE renegotiation for the current call
  /// Restarts ICE on the current call through the SDK's coordinated
  /// recovery. Returns whether the SDK accepted the request.
  String? _iceRestartUnavailableReason;
  String? get iceRestartUnavailableReason => _iceRestartUnavailableReason;

  bool restartIce() {
    final call = currentCall;
    if (call == null) {
      _iceRestartUnavailableReason = 'No active call';
      logger.w('TelnyxClientViewModel.restartIce: No active call');
      return false;
    }
    if (call.isRecoveryActive) {
      _iceRestartUnavailableReason = 'ICE recovery is already in progress';
      logger.i(
        'TelnyxClientViewModel.restartIce: recovery already in progress '
        'for call ${call.callId}',
      );
      return false;
    }
    final accepted = call.iceRestart();
    _iceRestartUnavailableReason = accepted
        ? null
        : 'Call is not active, signaling is unavailable, or the peer '
              'connection is missing';
    logger.i(
      'TelnyxClientViewModel.restartIce: accepted=$accepted for call ${call.callId}',
    );
    return accepted;
  }

  @override
  void dispose() {
    _telnyxClient.dispose();
    super.dispose();
  }
}
