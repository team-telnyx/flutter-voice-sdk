import Flutter
import Foundation
import CoreFoundation
import AVFoundation
import TelnyxSharedModule

/// Bounded serialization of channel calls; native KMP registry survives engine detach.
public final class TelnyxKmpPlugin: NSObject, FlutterPlugin {
    private var tail: Task<Void, Never>?
    private static var pending = 0
    private var attached = true
    private var results: [UUID: FlutterResult] = [:]
    private static var controls = 0
    private let registry = AppleV2BridgeFactory.shared.registry
    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "com.telnyx/call_report_v2", binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(TelnyxKmpPlugin(), channel: channel)
    }
    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard attached else { result(FlutterError(code: "call_report_v2_detached", message: "Native V2 bridge detached", details: nil)); return }
        let control = call.method == "shutdown" && Self.controls < 64
        guard control || Self.pending < 64 else { result(FlutterError(code: "call_report_v2_overflow", message: "Native V2 bridge ingress is full", details: nil)); return }
        let id = UUID()
        results[id] = result
        if control { Self.controls += 1 } else { Self.pending += 1 }
        let previous = control ? nil : tail
        let task = Task { @MainActor in
            await previous?.value
            defer { if control { Self.controls -= 1 } else { Self.pending -= 1 } }
            guard self.results[id] != nil else { return }
            do {
                let output = try await self.execute(call)
                self.results.removeValue(forKey: id)?(output)
            } catch {
                self.results.removeValue(forKey: id)?(FlutterError(code: "call_report_v2", message: "Native V2 observation rejected", details: nil))
            }
        }
        if !control { tail = task }
    }
    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        attached = false
        let abandoned = results.values
        results.removeAll()
        for result in abandoned { result(FlutterError(code: "call_report_v2_detached", message: "Native V2 bridge detached", details: nil)) }
    }

    private func execute(_ call: FlutterMethodCall) async throws -> Any? {
        guard let args = call.arguments as? [String: Any] else { throw InvalidInput() }
        if call.method == "configure" {
            let configuration = try V2BridgeConfiguration(nativeClientKey: string(args, "nativeClientKey"), sdkInstanceId: string(args, "sdkInstanceId"), sdkVersion: string(args, "sdkVersion"), osVersion: string(args, "osVersion").isEmpty ? ProcessInfo.processInfo.operatingSystemVersionString : string(args, "osVersion"), flavor: "flutter", environment: string(args, "environment"), loginType: string(args, "loginType"), captureOnly: args["captureOnly"] as? Bool ?? false, enabled: args["enabled"] as? Bool ?? true)
            return try await registry.configure(configuration: configuration)
        }
        let session = try string(args, "session")
        if call.method == "shutdown" { try await registry.shutdown(sessionHandle: session); return nil }
        let client = try await registry.client(sessionHandle: session)
        switch call.method {
        case "configureSip": try await client.configureSipAt(login: string(args, "login"), password: string(args, "password"), timestamp: string(args, "timestamp"))
        case "configureAnonymous": try await client.configureAnonymousAt(targetType: string(args, "targetType"), targetId: string(args, "targetId"), timestamp: string(args, "timestamp"))
        case "configureToken": try await client.configureTokenAt(token: string(args, "token"), timestamp: string(args, "timestamp"))
        case "beginCall":
            if args["replace"] as? Bool == true { return try await client.beginCall(callId: string(args, "callId")) }
            return try await client.adoptCall(callId: string(args, "callId"))
        case "signalingContext":
            let type: LoginType
            switch try string(args, "loginType") {
            case "sip_credentials": type = .sipCredentials
            case "gencred": type = .gencred
            case "token": type = .token
            case "anonymous": type = .anonymous
            default: throw InvalidInput()
            }
            try await client.updateSignalingContext(generation: (args["generation"] as? NSNumber).map { KotlinLong(longLong: $0.int64Value) }, voiceSdkId: args["voiceSdkId"] as? String, serverSessionId: args["serverSessionId"] as? String, loginType: type)
        case "submit":
            guard let records = args["facts"] as? [[String: Any]], records.count <= 100 else { throw InvalidInput() }
            try await client.submit(facts: records.map(withPayloadFact))
        case "nextLogin":
            try await client.nextLogin(resumeSessionId: args["resumeSessionId"] as? String, rpcId: try string(args, "rpcId"))
        case "permissions":
            return permissions()
        case "capturedFrames": return try await client.capturedFrames()
        case "suspend": try await client.suspendTelemetry()
        case "resume": try await client.resumeTelemetry()
        default: throw InvalidInput()
        }
        return nil
    }
    private func fact(_ record: [String: Any]) throws -> V2BridgeFact {
        let timestamp = record["timestamp"] as? String
        let factory = V2BridgeFacts.shared
        switch try string(record, "type") {
        case "consoleLog":
            guard let message = record["message"] as? String else { throw InvalidInput() }
            return try factory.consoleLog(level: string(record, "level"), message: message, timestamp: timestamp)
        case "iceConnectionState": return try factory.iceConnectionState(callHandle: string(record, "callHandle"), state: string(record, "state"), timestamp: timestamp)
        case "callTiming": return try factory.callTiming(callHandle: string(record, "callHandle"), field: string(record, "field"), elapsedMs: number(record, "elapsedMs"), complete: boolean(record, "complete"), timestamp: timestamp)
        case "socketStarting": return try factory.socketStarting(url: string(record, "url"), timestamp: timestamp)
        case "socketOpened": return try factory.socketOpened(url: string(record, "url"), timestamp: timestamp)
        case "socketClosed": return try factory.socketClosed(code: (record["code"] as? NSNumber).map { KotlinInt(int: $0.int32Value) }, reason: record["reason"] as? String,
            failed: boolean(record, "failed"), byClient: boolean(record, "byClient"), timestamp: timestamp)
        case "signalingFrame":
            guard let text = record["text"] as? String else { throw InvalidInput() }
            return try factory.signalingFrame(text: text, outbound: boolean(record, "outbound"), timestamp: timestamp)
        case "clientReady": return factory.clientReady(timestamp: timestamp)
        case "gateway": return try factory.gateway(state: string(record, "state"), timestamp: timestamp)
        case "sdkCreated": return try factory.sdkCreated(durationMs: number(record, "durationMs"), timestamp: timestamp)
        case "appState": return try factory.appState(state: string(record, "state"), timestamp: timestamp)
        case "callState": return try factory.callState(callHandle: string(record, "callHandle"), state: string(record, "state"), timestamp: timestamp)
        case "peerCreated": return factory.peerCreated(callHandle: try string(record, "callHandle"), timestamp: timestamp)
        case "callStarted":
            guard let trickle = record["trickleIce"] as? Bool, let relay = record["forceRelay"] as? Bool,
                  let reattach = record["isReattach"] as? Bool, let audio = record["audioEnabled"] as? Bool,
                  let video = record["videoEnabled"] as? Bool, let custom = record["customIceServers"] as? Bool else { throw InvalidInput() }
            let count = try number(record, "iceServersCount")
            guard count >= 0 && count <= 256 && count.rounded() == count else { throw InvalidInput() }
            return try factory.callStarted(callHandle: string(record, "callHandle"), direction: string(record, "direction"), trickleIce: trickle,
                forceRelay: relay, isReattach: reattach, audioEnabled: audio, videoEnabled: video,
                iceServersCount: Int32(count), customIceServers: custom, timestamp: timestamp,
                callerNumber: try textOrNull(record, "caller_number"), callerName: try textOrNull(record, "caller_name"),
                destinationNumber: try textOrNull(record, "destination_number"), preferredCodecs: try stringArrayOrNull(record, "preferred_codecs"),
                customHeaderNames: try stringArrayOrNull(record, "custom_header_names"))
        case "stats":
            guard let values = record["numbers"] as? [String: NSNumber], values.count <= 256 else { throw InvalidInput() }
            guard values.values.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() }) else { throw InvalidInput() }
            return try factory.stats(callHandle: string(record, "callHandle"), numbers: values.mapValues { KotlinDouble(double: $0.doubleValue) }, intervalMs: number(record, "intervalMs"), candidatePairId: record["candidatePairId"] as? String, timestamp: timestamp)
        case "callEnded":
            guard let answered = record["answered"] as? Bool else { throw InvalidInput() }
            return try factory.callEnded(callHandle: string(record, "callHandle"), reason: string(record, "reason"), lastState: string(record, "lastState"), answered: answered, durationMs: number(record, "durationMs"), timestamp: timestamp)
        case "callEndedWithCause":
            guard let answered = record["answered"] as? Bool else { throw InvalidInput() }
            return try factory.callEndedWithCause(callHandle: string(record, "call_handle"), reason: string(record, "reason"), lastState: string(record, "last_state"), answered: answered, durationMs: number(record, "duration_ms"),
                cause: try textOrNull(record, "cause"), causeCode: try intOrNull(record, "cause_code"), sipCode: try intOrNull(record, "sip_code"),
                sipReason: try textOrNull(record, "sip_reason"), initiator: try textOrNull(record, "initiator"), timestamp: timestamp)
        case "callWarning":
            return try factory.callWarning(callHandle: string(record, "call_handle"), code: Int32(try int(record, "code")),
                name: try textOrNull(record, "name"), metric: try textOrNull(record, "metric"), value: try doubleOrNull(record, "value"),
                threshold: try doubleOrNull(record, "threshold"), message: try textOrNull(record, "message"), timestamp: timestamp)
        case "iceCandidate":
            return try factory.iceCandidate(callHandle: string(record, "call_handle"), candidateLine: string(record, "candidate_line"), side: string(record, "side"),
                relayProtocol: try textOrNull(record, "relay_protocol"), url: try textOrNull(record, "url"),
                signaled: boolOrNull(record, "signaled"), sinceGatheringStartedMs: try doubleOrNull(record, "since_gathering_started_ms"),
                sdpMid: try textOrNull(record, "sdp_mid"), sdpMLineIndex: try intOrNull(record, "sdp_m_line_index"),
                iceGatheringState: try textOrNull(record, "ice_gathering_state"), timestamp: timestamp)
        case "mediaSnapshot":
            return try factory.mediaSnapshot(callHandle: string(record, "call_handle"), json: string(record, "payload"), timestamp: timestamp)
        case "error":
            return try factory.error(callHandle: string(record, "call_handle"), name: try textOrNull(record, "name"),
                message: try textOrNull(record, "message") ?? "", code: try textOrNull(record, "code"),
                isFatal: (record["is_fatal"] as? NSNumber)?.boolValue ?? false, details: try textOrNull(record, "details"), timestamp: timestamp)
        case "logEntry":
            return try factory.logEntry(level: string(record, "level"), message: string(record, "message"), timestamp: timestamp)
        case "networkChanged":
            let change = try factory.networkChanged(networkType: string(record, "network_type"), online: boolean(record, "online"),
                initial: (record["initial"] as? NSNumber)?.boolValue ?? false, effectiveType: try textOrNull(record, "effective_type"),
                downlinkMbps: try doubleOrNull(record, "downlink_mbps"), trigger: try textOrNull(record, "trigger"),
                connectionType: try textOrNull(record, "connection_type"), timestamp: timestamp)
            if let handle = try textOrNull(record, "call_handle") { return try factory.forCall(change, callHandle: handle) }
            return change
        case "callIdentifiers":
            return try factory.callIdentifiers(callHandle: try string(record, "call_handle"),
                telnyxLegId: try textOrNull(record, "telnyx_leg_id"), telnyxSessionId: try textOrNull(record, "telnyx_session_id"),
                sipCallId: try textOrNull(record, "sip_call_id"), timestamp: timestamp)
        case "peerStates":
            return try factory.peerStates(callHandle: try string(record, "call_handle"),
                signalingState: try textOrNull(record, "signaling_state"), iceConnectionState: try textOrNull(record, "ice_connection_state"),
                iceGatheringState: try textOrNull(record, "ice_gathering_state"), connectionState: try textOrNull(record, "connection_state"),
                timestamp: timestamp)
        case "pushNotification":
            return try nativePush("push_notification", [
                "stage": string(record, "stage"), "observation_source": string(record, "observationSource"),
                "push": pushContext(from: record), "outcome": optionalString(record, "outcome"), "reason": optionalString(record, "reason"),
                "duration_ms": optionalNumber(record, "durationMs"), "app_state": optionalString(record, "appState"),
                "observation_id": observationId(record), "extra": extraObject(from: record)], record, timestamp)
        case "callNotification":
            return try nativePush("call_notification", [
                "stage": string(record, "stage"), "observation_source": string(record, "observationSource"),
                "push": pushContext(from: record), "surface": optionalString(record, "surface"), "ui_owner": optionalString(record, "uiOwner"),
                "custom_ui": record["customUi"] as? Bool, "action": optionalString(record, "action"), "action_id": optionalString(record, "actionId"),
                "outcome": optionalString(record, "outcome"), "reason": optionalString(record, "reason"),
                "duration_ms": optionalNumber(record, "durationMs"), "instrumentation": instrumentation(from: record),
                "observation_id": observationId(record), "extra": extraObject(from: record)], record, timestamp)
        case "pushAttachment":
            return try nativePush("push_attachment", [
                "stage": string(record, "stage"), "observation_source": string(record, "observationSource"),
                "push": pushContext(from: record), "outcome": optionalString(record, "outcome"), "reason": optionalString(record, "reason"),
                "duration_ms": optionalNumber(record, "durationMs"), "error_code": optionalString(record, "errorCode"),
                "attempt_id": optionalString(record, "attemptId"), "observation_id": observationId(record),
                "extra": extraObject(from: record)], record, timestamp)
        case "callAction":
            return try nativePush("call_action", [
                "action": string(record, "action"), "observation_source": string(record, "observationSource"),
                "push": pushContext(from: record), "interaction_source": optionalString(record, "interactionSource"),
                "observation_id": observationId(record), "extra": extraObject(from: record)], record, timestamp)
        case "pushRegistration":
            return try nativePush("push_registration", [
                "state": string(record, "state"), "observation_source": string(record, "observationSource"),
                "provider": optionalString(record, "provider"), "outcome": optionalString(record, "outcome"),
                "reason": optionalString(record, "reason"), "error_code": optionalString(record, "errorCode"),
                "observation_id": observationId(record), "extra": extraObject(from: record)], nil, timestamp)
        case "pushDiagnostic":
            return try nativePush("push_diagnostic", [
                "kind": string(record, "kind"), "observation_source": string(record, "observationSource"),
                "outcome": optionalString(record, "outcome"), "reason": optionalString(record, "reason"),
                "duration_ms": optionalNumber(record, "durationMs"), "error_code": optionalString(record, "errorCode"),
                "action": optionalString(record, "action"), "push": pushContext(from: record),
                "observation_id": observationId(record), "extra": extraObject(from: record)], nil, timestamp)
        default: throw InvalidInput()
        }
    }
    /**
     * Optional `fields`/`extra` JSON maps on any fact map -> the 0.2.12 `withPayload`
     * enrichment. Facts whose own decoding already consumes `extra` keep it (never
     * applied twice).
     */
    private func withPayloadFact(_ record: [String: Any]) throws -> V2BridgeFact {
        let fact = try fact(record)
        guard !Self.extraConsumingFactTypes.contains(record["type"] as? String ?? "") else { return fact }
        let fields = try jsonMapOrNull(record, "fields")
        let extra = try jsonMapOrNull(record, "extra")
        if fields == nil && extra == nil { return fact }
        return try factory.withPayload(fact, fieldsJson: fields, extraJson: extra)
    }
    private static let extraConsumingFactTypes: Set<String> = [
        "mediaPermission", "socketFailed", "networkChanged",
        "pushNotification", "callNotification", "pushAttachment",
        "callAction", "pushRegistration", "pushDiagnostic",
    ]
    private func jsonMapOrNull(_ record: [String: Any], _ key: String) throws -> String? {
        guard let raw = record[key] as? [String: Any], !raw.isEmpty else { return nil }
        for (name, _) in raw where name.isEmpty || name.count > 128 { throw InvalidInput() }
        guard JSONSerialization.isValidJSONObject(raw),
              let data = try? JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { throw InvalidInput() }
        return json
    }
    /// The platform's microphone/camera permission states, exactly as the
    /// platform reports them (prompt when not yet asked).
    private func permissions() -> [String: String] {
        var out: [String: String] = [:]
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: out["microphone_permission"] = "granted"
        case .denied: out["microphone_permission"] = "denied"
        case .undetermined: out["microphone_permission"] = "prompt"
        default: break
        }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized: out["camera_permission"] = "granted"
        case .denied, .restricted: out["camera_permission"] = "denied"
        case .notDetermined: out["camera_permission"] = "prompt"
        default: break
        }
        return out
    }

    private func pushContext(from record: [String: Any]) throws -> [String: Any]? {
        guard let context = record["push"] as? [String: Any] else { return nil }
        func bounded(_ key: String, _ max: Int) throws -> String? {
            guard let value = context[key] as? String else { return nil }
            guard !value.isEmpty && value.utf8.count <= max else { throw InvalidInput() }
            return value
        }
        let pushId = try bounded("pushId", 512)
        let providerMessageId = try bounded("providerMessageId", 512)
        let provider = try bounded("provider", 128)
        let channel = try bounded("channel", 128)
        let messageKind = try bounded("messageKind", 128)
        if pushId == nil && providerMessageId == nil && provider == nil && channel == nil && messageKind == nil { return nil }
        return compact(["push_id": pushId, "provider_message_id": providerMessageId,
            "provider": provider, "channel": channel, "message_kind": messageKind])
    }
    private func instrumentation(from record: [String: Any]) throws -> [String: Any]? {
        guard let declared = record["instrumentation"] as? [String: Any] else { return nil }
        func coverage(_ key: String) throws -> String? {
            guard let value = declared[key] as? String else { return nil }
            guard !value.isEmpty && value.utf8.count <= 32 else { throw InvalidInput() }
            return value
        }
        let receipt = try coverage("receipt")
        let presentation = try coverage("presentation")
        let actions = try coverage("actions")
        let dismissal = try coverage("dismissal")
        if receipt == nil && presentation == nil && actions == nil && dismissal == nil { return nil }
        return compact(["receipt": receipt, "presentation": presentation, "actions": actions, "dismissal": dismissal])
    }
    /// Encodes a contract-shaped (snake_case) payload and hands it to the shared KMP decoder/validator,
    /// mirroring the Android plugin's nativePush(); nil fields are omitted (explicitNulls = false).
    private func nativePush(_ family: String, _ fields: [String: Any?], _ record: [String: Any]?, _ timestamp: String?) throws -> V2BridgeFact {
        let data = try JSONSerialization.data(withJSONObject: compact(fields), options: [.sortedKeys])
        guard let json = String(data: data, encoding: .utf8) else { throw InvalidInput() }
        if let record = record, let handle = try optionalString(record, "callHandle") {
            return try V2BridgeFacts.shared.nativePushForCall(name: family, json: json, callHandle: handle, timestamp: timestamp)
        }
        return try V2BridgeFacts.shared.nativePush(name: family, json: json, timestamp: timestamp)
    }
    private func compact(_ fields: [String: Any?]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (key, value) in fields { if let value = value { out[key] = value } }
        return out
    }
    private func extraObject(from record: [String: Any]) throws -> [String: Any]? {
        guard let raw = record["extra"] as? [String: Any], !raw.isEmpty else { return nil }
        let data = try JSONSerialization.data(withJSONObject: raw)
        guard data.count <= 16 * 1024, let decoded = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              JSONSerialization.isValidJSONObject(decoded) else { throw InvalidInput() }
        for (key, _) in decoded where key.isEmpty || key.count > 128 { throw InvalidInput() }
        return decoded
    }
    private func optionalString(_ record: [String: Any], _ key: String) throws -> String? {
        guard let value = record[key] as? String else { return nil }
        guard !value.isEmpty && value.utf8.count <= 4096 else { throw InvalidInput() }
        return value
    }
    private func observationId(_ record: [String: Any]) -> String? {
        if let value = record["observationId"] as? String, !value.isEmpty, value.utf8.count <= 128 {
            return value
        }
        return UUID().uuidString.lowercased()
    }
    private func optionalNumber(_ record: [String: Any], _ key: String) throws -> Double? {
        guard let value = record[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        let double = value.doubleValue
        guard double.isFinite else { throw InvalidInput() }
        return double
    }
    private func string(_ args: [String: Any], _ key: String) throws -> String {
        guard let value = args[key] as? String, value.utf8.count <= 4096 else { throw InvalidInput() }
        return value
    }

    /// Empty strings collapse to null, mirroring the bridge's `takeIf { it.isNotEmpty() }`.
    private func textOrNull(_ record: [String: Any], _ key: String) throws -> String? {
        guard let value = record[key] as? String else { return nil }
        guard !value.isEmpty && value.utf8.count <= 4096 else { throw InvalidInput() }
        return value
    }

    private func boolOrNull(_ record: [String: Any], _ key: String) -> KotlinBoolean? {
        guard let value = record[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return KotlinBoolean(bool: value.boolValue)
    }

    private func doubleOrNull(_ record: [String: Any], _ key: String) throws -> KotlinDouble? {
        guard let value = record[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        let double = value.doubleValue
        guard double.isFinite else { throw InvalidInput() }
        return KotlinDouble(double: double)
    }

    private func intOrNull(_ record: [String: Any], _ key: String) throws -> KotlinInt? {
        guard let value = record[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        let double = value.doubleValue
        guard double.isFinite, double.rounded() == double,
              double >= Double(Int32.min), double <= Double(Int32.max) else { throw InvalidInput() }
        return KotlinInt(int: Int32(double))
    }

    private func int(_ record: [String: Any], _ key: String) throws -> Int32 {
        let value = try number(record, key)
        guard value.rounded() == value, value >= Double(Int32.min), value <= Double(Int32.max) else { throw InvalidInput() }
        return Int32(value)
    }

    private func stringArrayOrNull(_ record: [String: Any], _ key: String) throws -> [String]? {
        guard let values = record[key] as? [Any] else { return nil }
        var out: [String] = []
        for value in values {
            guard let text = value as? String, !text.isEmpty, text.utf8.count <= 1024 else { throw InvalidInput() }
            out.append(text)
        }
        return out.isEmpty ? nil : out
    }
    private func boolean(_ args: [String: Any], _ key: String) throws -> Bool {
        guard let value = args[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { throw InvalidInput() }
        return value.boolValue
    }
    private func number(_ args: [String: Any], _ key: String) throws -> Double {
        guard let value = args[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { throw InvalidInput() }
        return value.doubleValue
    }
    private struct InvalidInput: Error {}
}
