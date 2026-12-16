![Pub Version](https://img.shields.io/pub/v/telnyx_webrtc?color=blue&logo=telnyx)
[![Flutter Test](https://github.com/team-telnyx/telnyx-webrtc-flutter/actions/workflows/unit_tests.yml/badge.svg)](https://github.com/team-telnyx/telnyx-webrtc-flutter/actions/workflows/unit_tests.yml)

# Telnyx Flutter Voice SDK

Enable Telnyx real-time communication services on Flutter applications (Android / iOS / Web) :telephone_receiver: :fire:

## Quick Start with Telnyx Common (Beta)

**Looking for a faster implementation?** Check out [Telnyx Common](https://github.com/team-telnyx/flutter-voice-commons) - available on [pub.dev](https://pub.dev/packages/telnyx_common).

Telnyx Common is a comprehensive Flutter package that abstracts away the complexity of implementing WebRTC voice calling functionality. It sits on top of the lower-level `telnyx_webrtc` package and provides a unified, easy-to-use API for developers who want to integrate voice calling capabilities into their Flutter applications without dealing with the intricate details of WebRTC, push notifications, and platform-specific implementations.

This is the quickest way to implement the SDK with minimal setup and configuration.

> **Note:** Telnyx Common is currently in beta. While it significantly simplifies implementation, you may encounter some limitations or changes as the library evolves.

## Table of Contents

- [Features](#features)
- [Usage](#usage)
  - [SIP Credentials](#sip-credentials)
  - [Platform Specific Configuration](#platform-specific-configuration)
    - [Android](#android)
    - [iOS](#ios)
- [Basic Usage](#basic-usage)
  - [Telnyx Client](#telnyx-client)
  - [Logging Configuration](#logging-configuration)
  - [Logging into Telnyx Client](#logging-into-telnyx-client)
  - [Creating a call invitation](#creating-a-call-invitation)
  - [Accepting a call](#accepting-a-call)
  - [Decline / End Call](#decline--end-call)
  - [Call Report V2 (telemetry)](#call-report-v2-telemetry)
  - [DTMF (Dual Tone Multi Frequency)](#dtmf-dual-tone-multi-frequency)
  - [Mute a call](#mute-a-call)
  - [Toggle loud speaker](#toggle-loud-speaker)
  - [Put a call on hold](#put-a-call-on-hold)
  - [Preferred Audio Codecs](#preferred-audio-codecs)
  - [Trickle ICE](#trickle-ice)
- [Advanced Usage - Push Notifications](#advanced-usage---push-notifications)
  - [Adding push notifications - Android platform](#adding-push-notifications---android-platform)
  - [Best Practices for Push Notifications on Android](#best-practices-for-push-notifications-on-android)
  - [Adding push notifications - iOS platform](#adding-push-notifications---ios-platform)
  - [Handling Late Notifications](#handling-late-notifications)
  - [Best Practices for Push Notifications on iOS](#best-practices-for-push-notifications-on-ios)
- [AI Agent Usage](#ai-agent-usage)
  - [1. Logging in to communicate with the AI Agent](#1-logging-in-to-communicate-with-the-ai-agent)
  - [2. Starting a Conversation with the AI Assistant](#2-starting-a-conversation-with-the-ai-assistant)
  - [3. Receiving Transcript Updates](#3-receiving-transcript-updates)
  - [4. Sending a text message to the AI Agent](#4-sending-a-text-message-to-the-ai-agent)
- [License](#license)

## Features
- [x] Create / Receive calls
- [x] Hold calls
- [x] Mute calls
- [x] Dual Tone Multi Frequency
- [x] Preferred Audio Codecs
- [x] Trickle ICE
- 
## Usage

### SIP Credentials
In order to start making and receiving calls using the TelnyxRTC SDK you will need to get SIP Credentials:

![Screenshot 2022-07-15 at 13 51 45](https://user-images.githubusercontent.com/9112652/179226614-f0477f38-6131-4cef-9c7a-3366f23a89b6.png)

1. Access to https://portal.telnyx.com/
2. Sign up for a Telnyx Account.
3. Create a Credential Connection to configure how you connect your calls.
4. Create an Outbound Voice Profile to configure your outbound call settings and assign it to your Credential Connection.

For more information on how to generate SIP credentials check the [Telnyx WebRTC quickstart guide](https://developers.telnyx.com/docs/v2/webrtc/quickstart).

### Platform Specific Configuration

## Android
If you are implementing the SDK into an Android application it is important to remember to add the following permissions to your AndroidManifest in order to allow Audio and Internet permissions:

```xml
    <uses-permission android:name="android.permission.INTERNET"/>
    <uses-permission android:name="android.permission.RECORD_AUDIO" />
    <uses-permission android:name="android.permission.MODIFY_AUDIO_SETTINGS" />
```

## iOS
on the iOS platform, you need to add the microphone permission to your Info.plist file:

```xml
    <key>NSMicrophoneUsageDescription</key>
    <string>$(PRODUCT_NAME) Microphone Usage!</string>
```

## Basic Usage

### Telnyx Client
TelnyxClient() is the core class of the SDK, and can be used to connect to our backend socket connection, create calls, check state and disconnect, etc.

Once an instance is created, you can call the .connect() method to connect to the socket with either a token or credentials (see below). An error will appear as a socket response if there is no network available:

```dart
    TelnyxClient _telnyxClient = TelnyxClient();
```

### Logging Configuration
The SDK provides a flexible logging system that allows you to control the verbosity of logs and even implement your own custom logging solution. There are two main aspects to configure:

1. **Log Level**
The `LogLevel` enum determines which types of logs are displayed:
```dart
enum LogLevel {
  none,    // Disable all logs (default)
  error,   // Print error logs only
  warning, // Print warning logs only
  debug,   // Print debug logs only
  info,    // Print info logs only
  verto,   // Print verto protocol messages
  all      // Print all logs
}
```

2. **Custom Logger**
You can implement your own logging solution by extending the `CustomLogger` abstract class:
```dart
class MyCustomLogger extends CustomLogger {
  @override
  log(LogLevel level, String message) {
    print('[$level] $message');
    // Implement any extra logging logic you would like here (eg. Send to a server, write to a file, etc.)
  }
}
```

Both the log level and custom logger can be configured in the `Config` class:
```dart
var config = CredentialConfig(
  sipUser: 'username',
  sipPassword: 'password',
  sipCallerIDName: 'Caller Name',
  sipCallerIDNumber: '1234567890', 
   debug: true,  // Enable debug mode which allows you to track call metrics and download them from the portal - this is different to the log level and custom logger
  logLevel: LogLevel.debug,  // Set log level
  customLogger: MyCustomLogger(),  // Optional: provide custom logger
);
```

### Logging into Telnyx Client
To log into the Telnyx WebRTC client, you'll need to authenticate using a Telnyx SIP Connection. Follow our [quickstart guide](https://developers.telnyx.com/docs/v2/webrtc/quickstart) to create **JWTs** (JSON Web Tokens) to authenticate. To log in with a token we use the connectWithToken() method. You can also authenticate directly with the SIP Connection `username` and `password` with the connectWithCredential() method:

 ```dart
    _telnyxClient.connectWithToken(tokenConfig)
                     //OR
    _telnyxClient.connectWithCredential(credentialConfig)             
 ```

**Note:** **tokenConfig** and **credentialConfig** are simple classes that represent login settings for the client to use they extend a base Config class with shared properties. They look like this:

 ```dart
/// Creates an instance of CredentialConfig which can be used to log in
///
/// Uses the [sipUser] and [sipPassword] fields to log in
/// [sipCallerIDName] and [sipCallerIDNumber] will be the Name and Number associated
/// [notificationToken] is the token used to register the device for notifications if required (FCM or APNS)
/// The [autoReconnect] flag decided whether or not to attempt a reconnect (3 attempts) in the case of a login failure with
/// legitimate credentials
class CredentialConfig extends Config {
   CredentialConfig({
      required this.sipUser,
      required this.sipPassword,
      required super.sipCallerIDName,
      required super.sipCallerIDNumber,
      super.notificationToken,
      super.autoReconnect,
      required super.debug,
      super.ringTonePath,
      super.ringbackPath,
   });

   final String sipUser;
   final String sipPassword;
}

/// Creates an instance of TokenConfig which can be used to log in
///
/// Uses the [sipToken] field to log in
/// [sipCallerIDName] and [sipCallerIDNumber] will be the Name and Number associated
/// [notificationToken] is the token used to register the device for notifications if required (FCM or APNS)
/// The [autoReconnect] flag decided whether or not to attempt a reconnect (3 attempts) in the case of a login failure with
/// a legitimate token
class TokenConfig extends Config {
   TokenConfig({
      required this.sipToken,
      required super.sipCallerIDName,
      required super.sipCallerIDNumber,
      super.notificationToken,
      super.autoReconnect,
      required super.debug,
      super.ringTonePath,
      super.ringbackPath,
   });

   final String sipToken;
}
 ```

### Relay-only media

Set `forceRelayCandidate: true` on the login configuration when a deployment
requires every media path to use TURN, or while diagnosing restrictive
NAT/firewall behavior:

```dart
final config = TokenConfig(
  sipToken: token,
  sipCallerIDName: 'Caller',
  sipCallerIDNumber: '15551234567',
  debug: true,
  logLevel: LogLevel.debug,
  forceRelayCandidate: true,
);

_telnyxClient.connectWithToken(config);
```

Relay-only mode sets WebRTC's ICE transport policy to `relay` for outbound,
inbound, and recovered calls. STUN entries may still be present in the ICE
catalog, but they cannot become the selected media path. A reachable TURN
server and valid credentials are therefore mandatory. The production defaults
include TURN over UDP and TCP on port 3478, followed by TURNS on port 443 at
`turn.telnyx.com`.

Use this setting selectively. Relaying all media can increase connection time,
latency, relay bandwidth/cost, and may reduce quality for devices that could
otherwise communicate through a shorter path. ICE server array order is not a
guaranteed sequential fallback order; WebRTC prioritizes gathered candidate
pairs.

To verify the setting, enable SDK debug/call reporting, place a call, and
inspect the selected ICE candidate pair. Its local candidate type must be
`relay`; `host` or `srflx` means relay-only policy was not applied.

### Creating a call invitation
In order to make a call invitation, we first create an instance of the Call class with the .call instance. This creates a Call class which can be used to interact with calls (invite, accept, decline, etc).
To then send an invite, we can use the .newInvite() method which requires you to provide your callerName, callerNumber, the destinationNumber (or SIP credential), and your clientState (any String value).

```dart
    _telnyxClient
        .call
        .newInvite("callerName", "000000000", destination, "State");
```

### Accepting a call
In order to be able to accept a call, we first need to listen for invitations. We do this by getting the Telnyx Socket Response callbacks:

```dart
 // Observe Socket Messages Received
_telnyxClient.onSocketMessageReceived = (TelnyxMessage message) {
  switch (message.socketMethod) {
        case SocketMethod.CLIENT_READY:
        {
           // Fires once client has correctly been setup and logged into, you can now make calls. 
           break;
        }
        case SocketMethod.LOGIN:
        {
            // Handle a successful login - Update UI or Navigate to new screen, etc. 
            break;
        }
        case SocketMethod.INVITE:
        {
            // Handle an invitation Update UI or Navigate to new screen, etc. 
            // Then, through an answer button of some kind we can accept the call with:
            // This will return an instance of the Call class which can be used to interact with the call or monitor it's state.
            _incomingInvite = message.message.inviteParams;
            _call = _telnyxClient.acceptCall(
                _incomingInvite, "callerName", "000000000", "State");
            break;
        }
        case SocketMethod.ANSWER:
        {
           // Handle a received call answer - Update UI or Navigate to new screen, etc.
           // You can access the Telnyx Call Control ID if available (for outbound parked & bridged flows):
           // final callControlId = _telnyxClient.call.telnyxCallControlId;
          break;
        }
        case SocketMethod.BYE:
        {
           // Handle a call rejection or ending - Update UI or Navigate to new screen, etc.
           break;
      }
    }
};
```

We can then use this method to create a listener that listens for an invitation and, in this case, answers it straight away. A real implementation would be more suited to show some UI and allow manual accept / decline operations.

### Decline / End Call

In order to end a call, we can get a stored instance of Call and call the .endCall(callID) method. To decline an incoming call we first create the call with the .createCall() method and then call the .endCall(callID) method:

```dart
    if (_ongoingCall) {
      _telnyxClient.call.endCall(_telnyxClient.call.callId);
    } else {
      _telnyxClient.createCall().endCall(_incomingInvite?.callID);
    }
```

### Call Report V2 (telemetry)

When V2 reporting is enabled, ending a call queues its final records (`call_ended`,
last metrics, call summary), which reach the telemetry proxy shortly after the hang-up.
If your app owns its own call foreground service (Android 15+ blocks background network
about 5 s after your app leaves the foreground, so stopping that service immediately
would leave the final records queued until the next push or foreground event): end the
call first, then await the flush before stopping your foreground service:

```dart
    // End the call without waiting; only the service stop waits for the flush.
    await _telnyxClient.awaitCallReportV2Flush(); // bounded, at most 4 s (drain + 2 s linger)
    stopYourForegroundService();
```

`awaitCallReportV2Flush` returns promptly when reporting is disabled or capture-only, and
is always best effort: a returned `true` means the records left the local queue and
lingered, never that the server acknowledged them (the runtime exposes no acks). Run it
off your call's critical path: never block the hang-up itself, and stop the service even
if the flush times out.

### DTMF (Dual Tone Multi Frequency)

In order to send a DTMF message while on a call you can call the .dtmf(callID, tone), method where tone is a String value of the character you would like pressed:

```dart
    _telnyxClient.call.dtmf(_telnyxClient.call.callId, tone);
```

### Mute a call

To mute a call, you can simply call the .onMuteUnmutePressed() method:

```dart
    _telnyxClient.call.onMuteUnmutePressed();
```

### Toggle loud speaker

To toggle loud speaker, you can simply call .enableSpeakerPhone(bool):

```dart
    _telnyxClient.call.enableSpeakerPhone(true);
```

### Put a call on hold

To put a call on hold, you can simply call the .onHoldUnholdPressed() method:

```dart
    _telnyxClient.call.onHoldUnholdPressed();
```

### Preferred Audio Codecs

The Telnyx WebRTC SDK supports specifying preferred audio codecs for both outgoing and incoming calls. This allows you to prioritize certain codecs based on your application's requirements for audio quality, bandwidth usage, or compatibility.

#### Getting Supported Codecs

You can retrieve the list of supported audio codecs:

```dart
final supportedCodecs = _telnyxClient.getSupportedAudioCodecs();
print('Supported codecs:');
for (final codec in supportedCodecs) {
  print('${codec.mimeType} @ ${codec.clockRate}Hz, ${codec.channels} channel(s)');
}
```

The SDK supports the following codecs:
- **Opus** - High-quality codec with excellent compression (48kHz, stereo)
- **G722** - Wideband codec for better quality than G.711 (8kHz, mono)
- **PCMU (G.711 μ-law)** - Standard codec (8kHz, mono)
- **PCMA (G.711 A-law)** - Standard codec (8kHz, mono)
- **G729** - Low bitrate codec (8kHz, mono)
- **AMR-WB** - Adaptive Multi-Rate Wideband codec (16kHz, mono)
- **telephone-event** - For DTMF support (8kHz, mono)

#### Making Calls with Preferred Codecs

When creating a new call, you can specify your preferred codecs in order of preference:

```dart
// Define preferred codecs in order of preference
final preferredCodecs = [
  // First preference: Opus for high quality
  const AudioCodec(
    mimeType: 'audio/opus',
    clockRate: 48000,
    channels: 2,
    sdpFmtpLine: 'minptime=10;useinbandfec=1',
  ),
  // Second preference: G722 for good quality
  const AudioCodec(
    mimeType: 'audio/G722',
    clockRate: 8000,
    channels: 1,
  ),
  // Third preference: PCMU as fallback
  const AudioCodec(
    mimeType: 'audio/PCMU',
    clockRate: 8000,
    channels: 1,
  ),
];

// Create a call with preferred codecs
final call = _telnyxClient.newInvite(
  'John Doe',           // callerName
  '+1234567890',        // callerNumber
  '+0987654321',        // destinationNumber
  'example-state',      // clientState
  preferredCodecs: preferredCodecs,
);

// Or using the Call class directly
_telnyxClient.call.newInvite(
  'John Doe',
  '+1234567890',
  '+0987654321',
  'example-state',
  preferredCodecs: preferredCodecs,
);
```

#### Accepting Calls with Preferred Codecs

You can also specify preferred codecs when accepting incoming calls:

```dart
// In your socket message handler
void handleIncomingCall(IncomingInviteParams invite) {
  final preferredCodecs = [
    const AudioCodec(
      mimeType: 'audio/G722',
      clockRate: 8000,
      channels: 1,
    ),
    const AudioCodec(
      mimeType: 'audio/PCMU',
      clockRate: 8000,
      channels: 1,
    ),
  ];

  final call = _telnyxClient.acceptCall(
    invite,
    'Jane Doe',           // callerName
    '+1234567890',        // callerNumber
    'example-state',      // clientState
    preferredCodecs: preferredCodecs,
  );

  // Or using the Call class directly
  _telnyxClient.call.acceptCall(
    invite,
    'Jane Doe',
    '+1234567890',
    'example-state',
    preferredCodecs: preferredCodecs,
  );
}
```

#### Custom Codec Configuration

You can create custom codec configurations with specific parameters:

```dart
// Custom Opus configuration with mono audio
final customOpus = const AudioCodec(
  mimeType: 'audio/opus',
  clockRate: 48000,
  channels: 1, // Mono instead of stereo
  sdpFmtpLine: 'minptime=20;useinbandfec=0', // Custom parameters
);

final preferredCodecs = [customOpus];
```

## Trickle ICE

The SDK supports Trickle ICE, which enables faster call setup by sending ICE candidates incrementally as they are discovered, rather than waiting for all candidates before establishing the connection.

### Key Features

- **Faster Call Establishment**: Candidates are sent immediately as discovered, reducing connection time
- **Automatic Management**: No configuration required - the SDK handles Trickle ICE automatically
- **Smart Queuing**: Answering side queues candidates until ANSWER is sent to prevent race conditions
- **Candidate Cleaning**: WebRTC extensions are removed for maximum server compatibility

### How It Works

**Outbound Calls**: Candidates are sent immediately as they are generated

**Inbound Calls**: Candidates are queued until the call is answered, then flushed all at once followed by real-time sending of new candidates

This approach prevents race conditions where candidates might arrive before the answer, ensuring reliable call setup.

#### Important Notes

- **Codec Negotiation**: The final codec used will be negotiated between your preferred codecs and what the remote party supports.
- **Fallback Behavior**: If none of your preferred codecs are supported, the system will automatically fall back to a mutually supported codec.
- **Order Matters**: Codecs are prioritized in the order you specify them in the list.
- **Platform Support**: All codecs listed are supported by the Telnyx platform, but actual availability may depend on the remote party's capabilities.

## Advanced Usage - Push Notifications

###  Adding push notifications - Android platform
The Android platform makes use of Firebase Cloud Messaging in order to deliver push notifications. To receive notifications when receiving calls on your Android mobile device you will have to enable Firebase Cloud Messaging within your application.
For a detailed tutorial, please visit our official [Push Notification Docs](https://developers.telnyx.com/docs/v2/webrtc/push-notifications?type=Android).
The Demo app uses the [FlutterCallkitIncoming](https://pub.dev/packages/flutter_callkit_incoming) plugin to show incoming calls. To show a notification when receiving a call, you can follow the steps below:
1. Listen for Background Push Notifications, Implement the `FirebaseMessaging.onBackgroundMessage` method in your `main` method
```dart

@pragma('vm:entry-point')
Future<void> main() async {
    WidgetsFlutterBinding.ensureInitialized();

    if (defaultTargetPlatform == TargetPlatform.android) {
      // Android Only - Push Notifications
        await Firebase.initializeApp();
        FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);
      
        await FirebaseMessaging.instance
                .setForegroundNotificationPresentationOptions(
         alert: true,
         badge: true,
         sound: true,
      );
    }
      runApp(const MyApp());
}
```

2. Optionally Add the `metadata` to CallKitParams `extra` field
```dart

    static Future showNotification(RemoteMessage message)  {
      CallKitParams callKitParams = CallKitParams(
        android:...,
          ios:...,
          extra: message.data,
      )
      await FlutterCallkitIncoming.showCallkitIncoming(callKitParams);
    }
```


3. Handle the push notification in the `_firebaseMessagingBackgroundHandler` method
```dart

Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
      //show notifcation
      showNotification(message);
      
      //Listen to action from FlutterCallkitIncoming
      FlutterCallkitIncoming.onEvent.listen((CallEvent? event) async {
       switch (event!.event) {
        case Event.actionCallAccept:
         // Set the telnyx metadata for access when the app comes to foreground
         TelnyxClient.setPushMetaData(
                 message.data, isAnswer: true, isDecline: false);
         break;
        case Event.actionCallDecline:
        /*
        * When the user declines the call from the push notification, the app will no longer be visible, and we have to
        * handle the endCall user here.
        * Login to the TelnyxClient and end the call
        * */
          ...
       }});
}


```

4. Use the `TelnyxClient.getPushMetaData()` method to retrieve the metadata when the app comes to the foreground. This data is only available on 1st access and becomes `null` afterward.
```dart
    Future<void> _handlePushNotification() async {
       final  data = await TelnyxClient.getPushMetaData();
       PushMetaData? pushMetaData = PushMetaData.fromJson(data);
      if (pushMetaData != null) {
        _telnyxClient.handlePushNotification(pushMetaData, credentialConfig, tokenConfig);
      }
    }
```

5. To Handle push calls on foreground, Listen for Call Events and invoke the `handlePushNotification` method
```dart
FlutterCallkitIncoming.onEvent.listen((CallEvent? event) {
   switch (event!.event) {
   case Event.actionCallIncoming:
   // retrieve the push metadata from extras
   final data = await TelnyxClient.getPushData();
   ...
  _telnyxClient.handlePushNotification(pushMetaData, credentialConfig, tokenConfig);
    break;
   case Event.actionCallStart:
    ....
   break;
   case Event.actionCallAccept:
     ...
   logger.i('Call Accepted Attach Call');
   break;
   });
```

#### Best Practices for Push Notifications on Android
1. Request for Notification Permissions for android 13+ devices to show push notifications. More information can be found [here](https://developer.android.com/develop/ui/views/notifications/notification-permission)
2. Push Notifications only work in foreground for apps that are run in `debug` mode (You will not receive push notifications when you terminate the app while running in debug mode).
3. On Foreground calls, you can use the `FirebaseMessaging.onMessage.listen` method to listen for incoming calls and show a notification.
```dart
 FirebaseMessaging.onMessage.listen((RemoteMessage message) {
        TelnyxClient.setPushMetaData(message.data);
        NotificationService.showNotification(message);
        mainViewModel.callFromPush = true;
      });
```
4. To handle push notifications on the background,  use the `FirebaseMessaging.onBackgroundMessage` method to listen for incoming calls and show a notification and make sure to set the ` TelnyxClient.setPushMetaData` when user answers the call.
```dart 
 TelnyxClient.setPushMetaData(
                 message.data, isAnswer: true, isDecline: false);
```
5. When you call the `telnyxClient.handlePushNotification` it connects to the `telnyxClient`, make sure not to call the `telnyxClient.connect()` method after this. e.g an Edge case might be if you call `telnyxClient.connect()` on Widget `init` method it
   will always call the `connect` method


6. Early Answer/Decline : Users may answer/decline the call too early before a socket connection is established. To handle this situation,
   assert if the `IncomingInviteParams` is not null and only accept/decline if this is availalble.
```dart
bool waitingForInvite = false;

void accept() {

if (_incomingInvite != null) {
  // accept the call if the incomingInvite arrives on time 
      _currentCall = _telnyxClient.acceptCall(
          _incomingInvite!, _localName, _localNumber, "State");
    } else {
      // set waitingForInvite to true if we have an early accept
      waitingForInvite = true;
    }
}


 _telnyxClient.onSocketMessageReceived = (TelnyxMessage message) {
      switch (message.socketMethod) {
        ...
        case SocketMethod.INVITE:
          {
            if (callFromPush) {
              // For early accept of call
              if (waitingForInvite) {
                //accept the call
                accept();
                waitingForInvite = false;
              }
              callFromPush = false;
            }

          }
        ...
      }
 }
```

### Adding push notifications - iOS platform
The iOS Platform makes use of the Apple Push Notification Service (APNS) and Pushkit in order to deliver and receive push notifications
For a detailed tutorial, please visit our official [Push Notification Docs](https://developers.telnyx.com/docs/v2/webrtc/push-notifications?lang=ios)
1. Register/Invalidate the push device token for iOS
```swift
        func pushRegistry(_ registry: PKPushRegistry, didUpdate credentials: PKPushCredentials, for type: PKPushType) {
            print(credentials.token)
            let deviceToken = credentials.token.map { String(format: "%02x", $0) }.joined()
            //Save deviceToken to your server
            SwiftFlutterCallkitIncomingPlugin.sharedInstance?.setDevicePushTokenVoIP(deviceToken)
        }
        
        func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
            SwiftFlutterCallkitIncomingPlugin.sharedInstance?.setDevicePushTokenVoIP("")
        }
```

2. For foreground calls to work, you need to register with callkit on the restorationHandler delegate function. You can also choose to register with callkit using iOS official documentation on
   [CallKit](https://developer.apple.com/documentation/callkit/).
```swift
  override func application(_ application: UIApplication,
                                  continue userActivity: NSUserActivity,
                                  restorationHandler: @escaping ([UIUserActivityRestoring]?) -> Void) -> Bool {
                                  
            let nameCaller = handleObj.getDecryptHandle()["nameCaller"] as? String ?? ""
            let handle = handleObj.getDecryptHandle()["handle"] as? String ?? ""
            let data = flutter_callkit_incoming.Data(id: UUID().uuidString, nameCaller: nameCaller, handle: handle, type: isVideo ? 1 : 0)
            //set more data...
            data.nameCaller = "dummy"
            SwiftFlutterCallkitIncomingPlugin.sharedInstance?.startCall(data, fromPushKit: true)
         
         }                         
```
3. Listen for incoming calls in AppDelegate.swift class
```swift 
    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
            print("didReceiveIncomingPushWith")
            guard type == .voIP else { return }
            
            if let metadata = payload.dictionaryPayload["metadata"] as? [String: Any] {
                var callID = UUID.init().uuidString
                if let newCallId = (metadata["call_id"] as? String),
                   !newCallId.isEmpty {
                    callID = newCallId
                }
                let callerName = (metadata["caller_name"] as? String) ?? ""
                let callerNumber = (metadata["caller_number"] as? String) ?? ""
                
                let id = payload.dictionaryPayload["call_id"] as? String ??  UUID().uuidString
                
                let data = flutter_callkit_incoming.Data(id: id, nameCaller: callerName, handle: callerNumber, type: isVideo ? 1 : 0)
                data.extra = payload.dictionaryPayload as NSDictionary
                data.normalHandle = 1              
                
                let caller = callerName.isEmpty ? (callerNumber.isEmpty ? "Unknown" : callerNumber) : callerName
                let uuid = UUID(uuidString: callID)
                
                data.uuid = uuid!.uuidString
                data.nameCaller = caller
                
                SwiftFlutterCallkitIncomingPlugin.sharedInstance?.showCallkitIncoming(data, fromPushKit: true)
            }
        }
```

4. Listen for Call Events and invoke the `handlePushNotification` method
```dart
   FlutterCallkitIncoming.onEvent.listen((CallEvent? event) {
   switch (event!.event) {
   case Event.actionCallIncoming:
   // retrieve the push metadata from extras
    PushMetaData? pushMetaData = PushMetaData.fromJson(event.body['extra']['metadata']);
    _telnyxClient.handlePushNotification(pushMetaData, credentialConfig, tokenConfig);
    break;
   case Event.actionCallStart:
    ....
   break;
   case Event.actionCallAccept:
     ...
   logger.i('Call Accepted Attach Call');
   break;
   });
```

### Handling Late Notifications
If notifications arrive very late due to no internet connectivity, It is good to always flag it as a missed call. You can do that using the
code snippet below :

```dart
const CALL_MISSED_TIMEOUT = 60;

 DateTime nowTime = DateTime.now();
 Duration? difference = nowTime?.difference(message.sentTime!);

 if (difference.inSeconds > CALL_MISSED_TIMEOUT) {
    NotificationService.showMissedCallNotification(message);
    return;
}
```


#### Best Practices for Push Notifications on iOS
1. Push Notifications only work in foreground for apps that are run in `debug` mode (You will not receive push notifications when you terminate the app while running in debug mode). Make sure you are in `release` mode. Preferably test using Testfight or Appstore.
   To test if push notifications are working, disconnect the telnyx client (while app is in foreground) and make a call to the device. You should receive a push notification.


## AI Agent Usage
The Flutter Voice SDK supports [Voice AI Agent](https://telnyx.com/products/voice-ai-agents) implementations. 

To get started, follow the steps [described here](https://telnyx.com/resources/ai-assistant-builder) to build your first AI Assistant. 

Once your AI Agent is up and running, you can use the SDK to communicate with your AI Agent with the following steps:

### 1. Logging in to communicate with the AI Agent.

To connect with an AI Assistant, you can use the `anonymousLogin` method. This allows you to establish a connection without traditional authentication credentials.

This method takes a `targetId` which is the ID of your AI assistant, and an optional `targetVersionId`. If a `targetVersionId` is not provided, the SDK will use the latest version available.

You can also provide a `conversationId` to join an existing conversation. This is useful when you want to continue a previous conversation with the AI Assistant.

**Note:** After a successful `anonymousLogin`, any subsequent call, regardless of the destination, will be directed to the specified AI Assistant.

Here's an example of how to use it:

```dart
try {
  await _telnyxClient.anonymousLogin(
    targetId: 'your_assistant_id',
    // targetType: 'ai_assistant', // This is the default value
    // targetVersionId: 'your_assistant_version_id' // Optional
    // conversationId: 'existing_conversation_id' // Optional - join an existing conversation
  );
  // You are now connected and can make a call to the AI Assistant.
} catch (e) {
  // Handle login error
}
```

#### Joining an Existing Conversation

To join an existing conversation, provide the `conversationId` parameter:

```dart
try {
  await _telnyxClient.anonymousLogin(
    targetId: 'your_assistant_id',
    conversationId: 'conv-12345', // Join this existing conversation
  );
  // You are now connected to the existing conversation.
} catch (e) {
  // Handle login error
}
```

Once connected, you can use the standard `newInvite` method to start a conversation with the AI Assistant.

### 2. Starting a Conversation with the AI Assistant

After a successful `anonymousLogin`, you can initiate a call to your AI Assistant using the `newInvite` method. Because the session is now locked to the AI Assistant, the `destinationNumber` parameter in the `newInvite` method will be ignored. Any values provided for `callerName` and `callerNumber` will be passed on, but the call will always be routed to the AI Assistant specified during the login.

Here is an example of how to start the call:

```dart
// After a successful anonymousLogin...

_telnyxClient.newInvite(
  'Your Name',
  'Your Number',
  '', // Destination is ignored, can be an empty string
  'Your custom state', 
  customHeaders: {'X-Account-Number': '123', 'X-User-Name': 'JohnDoe'}, // Optional custom headers to be mapped to dynamic variables
);
```

Note that you can also provide `customHeaders` in the `newInvite` method. These headers need to start with the `X-` prefix and will be mapped to [dynamic variables](https://developers.telnyx.com/docs/inference/ai-assistants/dynamic-variables) in the AI assistant (e.g., `X-Account-Number` becomes `{{account_number}}`). Hyphens in header names are converted to underscores in variable names.

The call will be automatically answered by the AI Assistant. From this point on, the call flow is handled in the same way as any other answered call, allowing you to use standard call control methods like `endCall`, `mute`, etc.

### 3. Receiving Transcript Updates

During an AI Assistant conversation, the SDK provides real-time transcript updates that include both the caller's speech and the AI Assistant's responses. This allows you to display a live conversation transcript in your application.

To receive transcript updates, set up the `onTranscriptUpdate` callback on your `TelnyxClient` instance:

```dart
_telnyxClient.onTranscriptUpdate = (List<TranscriptItem> transcript) {
  // Handle the updated transcript
  for (var item in transcript) {
    print('${item.role}: ${item.content}');
    // item.role will be either 'user' or 'assistant'
    // item.content contains the spoken text
    // item.timestamp contains when the message was received
  }
  
  // Update your UI to display the conversation
  setState(() {
    _conversationTranscript = transcript;
  });
};
```

The `TranscriptItem` contains the following properties:
- `id`: Unique identifier for the transcript item
- `role`: Either 'user' (for the caller) or 'assistant' (for the AI Agent)
- `content`: The transcribed text content
- `timestamp`: When the transcript item was created

You can also manually retrieve the current transcript at any time:

```dart
List<TranscriptItem> currentTranscript = _telnyxClient.transcript;
```

To clear the transcript (for example, when starting a new conversation):

```dart
_telnyxClient.clearTranscript();
```

**Note:** Transcript updates are only available during AI Assistant conversations initiated through `anonymousLogin`. Regular calls between users do not provide transcript functionality.

### 4. Sending a text message to the AI Agent

In addition to voice conversation, you can send text messages directly to the AI Agent during an active call. This allows for mixed-mode communication where users can both speak and type messages to the AI Assistant.

To send a text message to the AI Agent, use the `sendConversationMessage` method on the active call instance:

```dart
// Get the active call instance (after successfully connecting and calling)
Call? activeCall = _telnyxClient.calls.values.firstOrNull;

if (activeCall != null) {
  // Send a text message to the AI Agent
  activeCall.sendConversationMessage("Hello, can you help me with my account?");
}
```

You can also retrieve the call by its ID if you have it:

```dart
// If you have the call ID
String callId = "your-call-id";
Call? call = _telnyxClient.getCallOrNull(callId);

if (call != null) {
  call.sendConversationMessage("I need assistance with billing.");
}
```

**Important Notes:**
- The `sendConversationMessage` method is only available during AI Assistant conversations
- Text messages sent this way will appear in the transcript updates alongside spoken conversation
- The AI Agent will process and respond to text messages just like spoken input
- You must have an active call established before sending text messages

This feature enables rich conversational experiences where users can seamlessly switch between voice and text communication with the AI Assistant.

Questions? Comments? Building something rad? [Join our Slack channel](https://joinslack.telnyx.com/) and share.

## License

[`MIT Licence`](./LICENSE) © [Telnyx](https://github.com/team-telnyx)
