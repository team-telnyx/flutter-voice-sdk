import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_kmp/telnyx_kmp.dart';
import 'package:telnyx_webrtc/config/telnyx_config.dart';
import 'package:telnyx_webrtc/model/call_state.dart';
import 'package:telnyx_webrtc/model/socket_method.dart';
import 'package:telnyx_webrtc/model/verto/receive/received_message_body.dart';
import 'package:telnyx_webrtc/services/reconnect_token_store.dart';
import 'package:telnyx_webrtc/telnyx_client.dart';
import 'package:telnyx_webrtc/tx_socket.dart';
import 'package:telnyx_webrtc/utils/call_report_v2.dart';
import 'package:telnyx_webrtc/utils/logging/log_level.dart';

/// OVN-FLP-2: the peer-connection states travel as one `peer_states`
/// observation per change (JS `_peerArea` tuple), the signaling identifiers
/// leave once known, and the inbound call reports `new` at creation and
/// `answering` when its accept begins.

class _FeedingSocket extends TxSocket {
  _FeedingSocket() : super('wss://example.test');
  final sent = <Map<String, dynamic>>[];
  @override
  void connect() => onOpen();
  @override
  void send(dynamic value) {
    callReportV2Owner?.signalingFrame(value, outbound: true);
    sent.add(jsonDecode(value as String) as Map<String, dynamic>);
  }

  @override
  void close() {}

  void receive(Map<String, dynamic> message) {
    final text = jsonEncode(message);
    callReportV2Owner?.signalingFrame(text, outbound: false);
    onMessage(text);
  }
}

/// OVN-FLP-2: the peer-connection states travel as one `peer_states`
/// observation per change (JS `_peerArea` tuple), the signaling identifiers
/// leave once known, and the inbound call reports `new` at creation and
/// `answering` when its accept begins.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.telnyx/call_report_v2');
  final nativeCalls = <MethodCall>[];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ReconnectTokenStore.setSecureBackendForTesting(
      InMemorySecureReconnectStorage(),
    );
    nativeCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      return switch (call.method) {
        'configure' => 'native-owner',
        'beginCall' => 'native-call-lease',
        'capturedFrames' => <String>[],
        _ => null,
      };
    });
  });

  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  List<Map> facts() => nativeCalls
      .where((c) => c.method == 'submit')
      .expand((c) => (c.arguments as Map)['facts'] as List)
      .whereType<Map>()
      .toList();

  List<Map> peerStateFacts() =>
      facts().where((f) => f['type'] == 'peerStates').toList();

  List<Map> identifierFacts() =>
      facts().where((f) => f['type'] == 'callIdentifiers').toList();

  group('peer states on the report lease', () {
    test('each observation carries the tuple observed so far', () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(
            captureOnly: true, sdkInstanceId: 'instance-peer-states'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      final call = owner.beginCall('call-peer-states',
          outbound: true, iceServersCount: 1, customIceServers: false);
      final epoch = call.peerCreated();
      // The first observation: only what was really reported travels.
      call.peerStates(epoch, iceConnectionState: 'checking');
      call.peerStates(epoch, signalingState: 'stable');
      await pumpEventQueue();
      expect(peerStateFacts(), hasLength(2));
      expect(peerStateFacts().first['call_handle'], 'native-call-lease');
      expect(peerStateFacts().first['ice_connection_state'], 'checking');
      expect(peerStateFacts().first.containsKey('signaling_state'), isFalse);
      // A repeat of the same state is not a new observation.
      call.peerStates(epoch, iceConnectionState: 'checking');
      call.peerStates(epoch,
          iceConnectionState: 'connected', connectionState: 'connecting');
      await pumpEventQueue();
      final third = peerStateFacts().last;
      expect(third['ice_connection_state'], 'connected');
      expect(third['signaling_state'], 'stable');
      expect(third['connection_state'], 'connecting');
      expect(third.containsKey('ice_gathering_state'), isFalse);
      expect(peerStateFacts(), hasLength(3));
    });

    test('a replaced peer epoch starts its tuple again', () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(
            captureOnly: true, sdkInstanceId: 'instance-peer-epoch'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      final call = owner.beginCall('call-peer-epoch',
          outbound: true, iceServersCount: 1, customIceServers: false);
      final first = call.peerCreated();
      call.peerStates(first, connectionState: 'connected');
      final second = call.peerCreated();
      // The new peer epoch starts its own tuple: the repeat is a new fact.
      call.peerStates(second, connectionState: 'connected');
      await pumpEventQueue();
      expect(peerStateFacts(), hasLength(2));
      expect(peerStateFacts().last['connection_state'], 'connected');
    });

    test('stale peer epochs and rejected leases never report', () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(
            captureOnly: true, sdkInstanceId: 'instance-peer-stale'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      final call = owner.beginCall('call-peer-stale',
          outbound: true, iceServersCount: 1, customIceServers: false);
      call.peerStates(99, iceConnectionState: 'checking');
      call.beginEnd();
      call.peerStates(call.peerCreated(), connectionState: 'connected');
      await pumpEventQueue();
      expect(peerStateFacts(), isEmpty);
    });
  });

  group('call identifiers on the report lease', () {
    test('reported once known, then only when a new value arrives', () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(
            captureOnly: true, sdkInstanceId: 'instance-identifiers'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      final call = owner.beginCall('call-identifiers',
          outbound: true, iceServersCount: 1, customIceServers: false);
      call.callIdentifiers(sipCallId: 'sip-1');
      await pumpEventQueue();
      expect(identifierFacts(), hasLength(1));
      expect(identifierFacts().single['sip_call_id'], 'sip-1');
      // Repeating the same value is not new information.
      call.callIdentifiers(sipCallId: 'sip-1');
      await pumpEventQueue();
      expect(identifierFacts(), hasLength(1));
      // A new identifier arrives with everything known so far.
      call.callIdentifiers(telnyxSessionId: 'session-1');
      await pumpEventQueue();
      final last = identifierFacts().last;
      expect(last['sip_call_id'], 'sip-1');
      expect(last['telnyx_session_id'], 'session-1');
      expect(last.containsKey('telnyx_leg_id'), isFalse);
      expect(identifierFacts(), hasLength(2));
    });
  });

  group('inbound call states', () {
    test('new at creation, answering when the accept starts', () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(
            captureOnly: true, sdkInstanceId: 'instance-inbound'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      final call = owner.beginCall('call-inbound',
          outbound: false, iceServersCount: 1, customIceServers: false);
      call.created();
      await pumpEventQueue();
      final states = facts()
          .where((f) => f['type'] == 'callState')
          .map((f) => f['state'])
          .toList();
      expect(states, ['new']);
      call.state(CallState.ringing);
      call.answering();
      await pumpEventQueue();
      final after = facts()
          .where((f) => f['type'] == 'callState')
          .map((f) => f['state'])
          .toList();
      expect(after, ['new', 'ringing', 'answering']);
      // A repeat cannot rewind the state machine.
      call.answering();
      await pumpEventQueue();
      expect(
        facts().where((f) => f['type'] == 'callState').length,
        3,
      );
    });

    test('outbound and recovering legs never report answering', () async {
      final owner = CallReportV2Owner(
        'test',
        const CallReportV2Options(
            captureOnly: true, sdkInstanceId: 'instance-inbound-guard'),
      )..hostEventFacts = true;
      addTearDown(owner.shutdown);
      final outbound = owner.beginCall('call-outbound-guard',
          outbound: true, iceServersCount: 1, customIceServers: false);
      outbound.wireState(V2CallState.ringing);
      await pumpEventQueue();
      expect(
        facts().where(
            (f) => f['type'] == 'callState' && f['state'] == 'answering'),
        isEmpty,
      );
      // A reattached (recovering) leg starts again at recovering.
      final replacement = owner.beginCall('call-outbound-guard',
          outbound: true, iceServersCount: 1, customIceServers: false);
      replacement.state(CallState.connecting);
      await pumpEventQueue();
      final states = facts()
          .where((f) => f['type'] == 'callState')
          .map((f) => f['state'])
          .toList();
      expect(states.contains('answering'), isFalse);
      expect(states.contains('recovering'), isTrue);
    });
  });

  group('client flow', () {
    test(
        'inbound invite opens with call_started and new, accepts with '
        'answering and identifiers', () async {
      final socket = _FeedingSocket();
      final client = TelnyxClient(
        connectivityChanges: () => const Stream.empty(),
        callReportV2: const CallReportV2Options(captureOnly: true),
      )
        ..callReportV2Owner.hostEventFacts = true
        ..txSocket = socket;
      socket.callReportV2Owner = client.callReportV2Owner;
      addTearDown(client.dispose);
      client.connectWithCredential(
        CredentialConfig(
          sipUser: 'user',
          sipPassword: 'pass',
          sipCallerIDName: 'caller',
          sipCallerIDNumber: '100',
          notificationToken: 'token',
          debug: false,
          logLevel: LogLevel.none,
        ),
      );
      await pumpEventQueue();
      final login = socket.sent.firstWhere((m) => m['method'] == 'login');
      socket.receive({
        'jsonrpc': '2.0',
        'id': login['id'],
        'result': {'message': 'logged in', 'sessid': 'server-session'},
      });
      await pumpEventQueue();
      socket.receive({
        'jsonrpc': '2.0',
        'id': 'invite-1',
        'method': SocketMethod.invite,
        'params': <String, dynamic>{
          'callID': 'call-in-flow',
          'caller_id_name': 'Caller',
          'caller_id_number': '101',
          'callee_id_number': '100',
          'sdp': 'offer-sdp',
          'telnyx_session_id': 'telnyx-session-1',
          'telnyx_leg_id': 'telnyx-leg-1',
        },
      });
      await pumpEventQueue();
      await client.callReportV2Owner.capturedFrames();

      Map callFact(String type) => facts().firstWhere((f) => f['type'] == type);
      expect(callFact('callStarted')['direction'], 'inbound');
      expect(callFact('callStarted')['caller_number'], '101');
      final callStarted = callFact('callStarted');
      final states = facts()
          .where((f) =>
              f['type'] == 'callState' &&
              f['callHandle'] == callStarted['callHandle'])
          .map((f) => f['state'])
          .toList();
      expect(states.first, 'new');
      expect(states.where((s) => s == 'ringing'), isNotEmpty);

      // The accept begins: answering and the signaling identifiers.
      final invite = IncomingInviteParams.fromJson(const {
        'callID': 'call-in-flow',
        'caller_id_name': 'Caller',
        'caller_id_number': '101',
        'callee_id_number': '100',
        'telnyx_session_id': 'telnyx-session-1',
        'telnyx_leg_id': 'telnyx-leg-1',
      });
      client.acceptCall(
        invite,
        'Local',
        '100',
        'cs',
        useTrickleIce: false,
      );
      await pumpEventQueue();
      await client.callReportV2Owner.capturedFrames();

      final identifiers = identifierFacts();
      expect(identifiers, isNotEmpty);
      expect(identifiers.last['telnyx_session_id'], 'telnyx-session-1');
      expect(identifiers.last['telnyx_leg_id'], 'telnyx-leg-1');
      // The Verto call UUID is not a SIP Call-ID: no identifier fact may
      // invent one before the remote BYE carries the real field.
      for (final fact in identifiers) {
        expect(fact.containsKey('sip_call_id'), isFalse,
            reason: fact.toString());
      }
      final afterStates = facts()
          .where((f) => f['type'] == 'callState')
          .map((f) => f['state'])
          .toList();
      expect(afterStates.indexOf('answering'),
          greaterThan(afterStates.indexOf('new')));
      expect(afterStates.contains('answering'), isTrue);
    });
  });

  group('remote BYE identifiers', () {
    test('the BYE sip_call_id is reported before call_ended', () async {
      final socket = _FeedingSocket();
      final client = TelnyxClient(
        connectivityChanges: () => const Stream.empty(),
        callReportV2: const CallReportV2Options(captureOnly: true),
      )
        ..callReportV2Owner.hostEventFacts = true
        ..txSocket = socket;
      socket.callReportV2Owner = client.callReportV2Owner;
      addTearDown(client.dispose);
      client.connectWithCredential(
        CredentialConfig(
          sipUser: 'user',
          sipPassword: 'pass',
          sipCallerIDName: 'caller',
          sipCallerIDNumber: '100',
          notificationToken: 'token',
          debug: false,
          logLevel: LogLevel.none,
        ),
      );
      await pumpEventQueue();
      final login = socket.sent.firstWhere((m) => m['method'] == 'login');
      socket.receive({
        'jsonrpc': '2.0',
        'id': login['id'],
        'result': {'message': 'logged in', 'sessid': 'server-session'},
      });
      await pumpEventQueue();
      socket.receive({
        'jsonrpc': '2.0',
        'id': 'invite-1',
        'method': SocketMethod.invite,
        'params': <String, dynamic>{
          'callID': 'call-bye-sip',
          'caller_id_name': 'Caller',
          'caller_id_number': '101',
          'callee_id_number': '100',
          'sdp': 'offer-sdp',
          'telnyx_session_id': 'telnyx-session-1',
          'telnyx_leg_id': 'telnyx-leg-1',
        },
      });
      await pumpEventQueue();
      socket.receive({
        'jsonrpc': '2.0',
        'id': 9,
        'method': SocketMethod.bye,
        'params': <String, dynamic>{
          'callID': 'call-bye-sip',
          'sip_call_id': 'sip-from-bye',
          'cause': 'NORMAL_CLEARING',
          'causeCode': 16,
          'sipCode': 200,
        },
      });
      await pumpEventQueue();
      await client.callReportV2Owner.capturedFrames();

      final identifiers = identifierFacts();
      expect(identifiers, isNotEmpty);
      expect(identifiers.last['sip_call_id'], 'sip-from-bye');
      expect(identifiers, hasLength(1));
      // The Verto call UUID never travels as the SIP Call-ID.
      for (final fact in identifiers) {
        expect(
          fact['sip_call_id'],
          anyOf(isNull, 'sip-from-bye'),
          reason: fact.toString(),
        );
      }
      final ordered = facts().toList();
      final sipIndex = ordered.indexWhere(
        (f) =>
            f['type'] == 'callIdentifiers' &&
            f['sip_call_id'] == 'sip-from-bye',
      );
      final endedIndex =
          ordered.lastIndexWhere((f) => f['type'] == 'callEndedWithCause');
      expect(sipIndex, greaterThanOrEqualTo(0));
      expect(endedIndex, greaterThanOrEqualTo(0));
      expect(sipIndex, lessThan(endedIndex), reason: ordered.toString());
    });
  });
}
