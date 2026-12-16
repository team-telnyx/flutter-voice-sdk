import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';
import 'package:telnyx_flutter_webrtc/provider/profile_provider.dart';
import 'package:telnyx_flutter_webrtc/utils/dimensions.dart';
import 'package:telnyx_flutter_webrtc/view/telnyx_client_view_model.dart';
import 'package:telnyx_flutter_webrtc/view/widgets/call_controls/call_controls.dart';
import 'package:telnyx_flutter_webrtc/view/widgets/codec_selector_dialog.dart';
import 'package:telnyx_flutter_webrtc/view/widgets/audio_constraints_dialog.dart';
import 'package:telnyx_flutter_webrtc/view/widgets/common/bottom_action_widget.dart';
import 'package:telnyx_flutter_webrtc/view/widgets/diagnostics/diagnostics_bottom_sheet.dart';
import 'package:telnyx_flutter_webrtc/view/widgets/header/control_header.dart';
import 'package:telnyx_flutter_webrtc/view/widgets/login/login_controls.dart';
import 'package:telnyx_flutter_webrtc/view/widgets/test_status_overlay.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  // Change by hand for VSUP-226 validation. The native hook is DEBUG-only.
  static const bool enableAudioRaceDebug = false;
  static const MethodChannel _audioRaceChannel =
      MethodChannel('org.telnyx.webrtc/audio-race-debug');
  final TextEditingController _targetIdController = TextEditingController();
  final TextEditingController _conversationIdController =
      TextEditingController();
  bool _hasInitializedEnvironment = false;

  @override
  void initState() {
    super.initState();
    askForNotificationPermission();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_hasInitializedEnvironment) {
      _hasInitializedEnvironment = true;
      // Schedule the environment initialization after the build phase, and
      // only once the persisted environment flag is loaded: applying the
      // pre-load default (production) here would put the client on the wrong
      // host until the next connect.
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        final profileProvider = context.read<ProfileProvider>();
        final viewModel = context.read<TelnyxClientViewModel>();
        if (!profileProvider.isLoaded) {
          await profileProvider.ready;
        }
        if (!mounted) return;
        viewModel.setDevEnvironment(profileProvider.isDevEnvironment);
      });
    }
  }

  @override
  void dispose() {
    _targetIdController.dispose();
    _conversationIdController.dispose();
    super.dispose();
  }

  Future<void> askForNotificationPermission() async {
    if (!kIsWeb) {
      await FlutterCallkitIncoming.requestNotificationPermission(
        'notification',
      );
      final status = await Permission.notification.status;
      if (status.isDenied) {
        await Permission.notification.request();
      }
    }
  }

  void _showAssistantLoginDialog() {
    showDialog(
      context: context,
      builder: (BuildContext context) {
        return AlertDialog(
          title: const Text('Assistant Login'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('Enter the Assistant Target ID:'),
              const SizedBox(height: 16),
              TextField(
                controller: _targetIdController,
                decoration: const InputDecoration(
                  labelText: 'Target ID',
                  hintText: 'e.g., assistant-123',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _conversationIdController,
                decoration: const InputDecoration(
                  labelText: 'Conversation ID (Optional)',
                  hintText: 'e.g., conv-456',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.of(context).pop();
              },
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () {
                final targetId = _targetIdController.text.trim();
                final conversationId =
                    _conversationIdController.text.trim().isNotEmpty
                        ? _conversationIdController.text.trim()
                        : null;
                if (targetId.isNotEmpty) {
                  Navigator.of(context).pop();
                  Provider.of<TelnyxClientViewModel>(context, listen: false)
                      .anonymousLogin(
                    targetId: targetId,
                    conversationId: conversationId,
                  );
                  _targetIdController.clear();
                  _conversationIdController.clear();
                } else {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Please enter a valid Target ID'),
                    ),
                  );
                }
              },
              child: const Text('Connect'),
            ),
          ],
        );
      },
    );
  }

  void handleOptionClick(String value) {
    switch (value) {
      case 'Audio Codecs':
        _showCodecSelectorDialog();
        break;
      case 'Audio Constraints':
        _showAudioConstraintsDialog();
        break;
      case 'Export Logs':
        Provider.of<TelnyxClientViewModel>(context, listen: false).exportLogs();
        break;
      case 'Diagnostics':
        DiagnosticsBottomSheet.show(context);
        break;
      case 'Disable Push Notifications':
        Provider.of<TelnyxClientViewModel>(
          context,
          listen: false,
        ).disablePushNotifications();
        break;
      case 'Enable Debugging':
      case 'Disable Debugging':
        Provider.of<ProfileProvider>(context, listen: false).toggleDebugMode();
        break;
      case 'Enable Trickle ICE':
      case 'Disable Trickle ICE':
        Provider.of<TelnyxClientViewModel>(context, listen: false)
            .toggleTrickleIce();
        break;
      case 'Assistant Login':
        _showAssistantLoginDialog();
        break;
      case 'Restart ICE':
        _restartIce();
        break;
      case 'Start Call Muted On':
      case 'Start Call Muted Off':
        _toggleMuteOnStart();
        break;
      case 'Inject Audio Setup Race':
        _injectAudioSetupRace();
        break;
    }
  }

  void _restartIce() {
    final viewModel =
        Provider.of<TelnyxClientViewModel>(context, listen: false);
    final accepted = viewModel.restartIce();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          accepted
              ? 'ICE restart started'
              : 'ICE restart not started: '
                  '${viewModel.iceRestartUnavailableReason ?? 'unavailable'}',
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _injectAudioSetupRace() async {
    await _audioRaceChannel.invokeMethod<void>(
      'simulateAudioSetupRace',
      const {'delayMilliseconds': 250},
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Audio race scheduled; check Xcode logs')),
    );
  }

  void _toggleMuteOnStart() {
    final viewModel =
        Provider.of<TelnyxClientViewModel>(context, listen: false);
    final newState = !viewModel.mutedMicOnStart;
    viewModel.setMutedMicOnStart(newState);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          newState ? 'Start Call Muted: On' : 'Start Call Muted: Off',
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  void _showCodecSelectorDialog() {
    showDialog(
      context: context,
      builder: (BuildContext context) {
        return const CodecSelectorDialog();
      },
    );
  }

  void _showAudioConstraintsDialog() {
    showDialog(
      context: context,
      builder: (BuildContext context) {
        return const AudioConstraintsDialog();
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final clientState = context.select<TelnyxClientViewModel, CallStateStatus>(
          (txClient) => txClient.callState,
    );

    final profileProvider = context.watch<ProfileProvider>();
    final selectedProfile = profileProvider.selectedProfile;

    final clientViewModel = context.watch<TelnyxClientViewModel>();
    final useTrickleIce = clientViewModel.useTrickleIce;

    final errorMessage = context.select<TelnyxClientViewModel, String?>(
          (viewModel) => viewModel.errorDialogMessage,
    );

    if (errorMessage != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        showDialog(
          context: context,
          builder: (_) =>
              AlertDialog(
                title: const Text('Error'),
                content: Text(errorMessage),
                actions: [
                  TextButton(
                    onPressed: () {
                      context.read<TelnyxClientViewModel>().clearErrorDialog();
                      Navigator.of(context).pop();
                    },
                    child: const Text('OK'),
                  ),
                ],
              ),
        );
      });
    }

    return Scaffold(
      appBar: AppBar(
        actions: <Widget>[
          // Show different menu options based on client state
          if (clientState == CallStateStatus.idle)
            Consumer<TelnyxClientViewModel>(
              builder: (context, viewModel, child) {
                final muteOnStartText = viewModel.mutedMicOnStart
                    ? 'Start Call Muted On'
                    : 'Start Call Muted Off';
                final trickleIceToggleText = useTrickleIce
                    ? 'Disable Trickle ICE'
                    : 'Enable Trickle ICE';
                return PopupMenuButton<String>(
                  onSelected: handleOptionClick,
                  itemBuilder: (BuildContext context) {
                    return [
                      muteOnStartText,
                      trickleIceToggleText,
                      'Audio Codecs',
                      'Audio Constraints',
                      'Export Logs',
                      'Diagnostics',
                      'Disable Push Notifications',
                    ].map((String choice) {
                      return PopupMenuItem<String>(
                        value: choice,
                        child: Text(choice),
                      );
                    }).toList();
                  },
                );
              },
            )
          else if (clientState == CallStateStatus.disconnected &&
              selectedProfile != null)
            PopupMenuButton<String>(
              onSelected: handleOptionClick,
              itemBuilder: (BuildContext context) {
                final debugToggleText = selectedProfile.isDebug
                    ? 'Disable Debugging'
                    : 'Enable Debugging';
                return [
                  'Export Logs',
                  'Diagnostics',
                  debugToggleText,
                  'Assistant Login',
                ].map((String choice) {
                  return PopupMenuItem<String>(
                    value: choice,
                    child: Text(choice),
                  );
                }).toList();
              },
            )
          else if (clientState == CallStateStatus.ongoingCall ||
              clientState == CallStateStatus.ringing ||
              clientState == CallStateStatus.ongoingInvitation ||
              clientState == CallStateStatus.connectingToCall)
            PopupMenuButton<String>(
              onSelected: handleOptionClick,
              itemBuilder: (BuildContext context) {
                return [
                  if (clientState == CallStateStatus.ongoingCall) 'Restart ICE',
                  'Export Logs',
                  'Diagnostics',
                  if (enableAudioRaceDebug) 'Inject Audio Setup Race',
                ].map((String choice) {
                  return PopupMenuItem<String>(
                    value: choice,
                    child: Text(choice),
                  );
                }).toList();
              },
            ),
        ],
      ),
      body: Stack(
        children: [
          SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: spacingXXL,
                vertical: spacingXS,
              ),
              child: Column(
                children: [
                  const ControlHeaders(),
                  const SizedBox(height: spacingS),
                  if (clientState == CallStateStatus.disconnected)
                    const LoginControls()
                  else
                    const CallControls(),
                ],
              ),
            ),
          ),
          // Test status overlay for integration tests (only visible in test mode)
          TestStatusOverlay(
            callState: clientState,
            connectionStatus: clientViewModel.connectionStatus,
          ),
        ],
      ),
      bottomNavigationBar: clientState == CallStateStatus.idle
          ? Padding(
              padding: const EdgeInsets.all(spacingXXL),
              child: BottomConnectionActionWidget(
                buttonTitle: 'Disconnect',
                onPressed: () => {
                  context.read<TelnyxClientViewModel>().disconnect(),
                },
              ),
            )
          : clientState == CallStateStatus.disconnected
              ? // Connect Bottom Action widget positioned at the bottom
              Consumer<TelnyxClientViewModel>(
                  builder: (context, viewModel, child) {
                    final profileProvider = context.watch<ProfileProvider>();
                    final selectedProfile = profileProvider.selectedProfile;
                    return Padding(
                      padding: const EdgeInsets.all(spacingXXL),
                      child: Semantics(
                        identifier: 'connect_button',
                        container: true,
                        child: BottomConnectionActionWidget(
                          key: const ValueKey('connect_button'),
                          buttonTitle: 'Connect',
                          isLoading: viewModel.loggingIn,
                          onPressed: selectedProfile != null
                              ? () async {
                                  // The view model awaits the persisted
                                  // environment flag and applies the matching
                                  // host before connecting.
                                  final config =
                                      await selectedProfile.toTelnyxConfig();
                                  if (config is TokenConfig) {
                                    await viewModel.loginWithToken(config);
                                  } else if (config is CredentialConfig) {
                                    await viewModel.login(config);
                                  }
                                }
                              : null,
                        ),
                      ),
                    );
                  },
                )
              : null,
    );
  }
}
