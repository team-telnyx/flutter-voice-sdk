package com.telnyx.webrtc.mobile.shared.flutter

import android.content.Context
import com.telnyx.webrtc.mobile.shared.observability.api.v2.*
import com.telnyx.webrtc.mobile.shared.observability.contract.v2.*
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.serialization.json.*
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicInteger

/** Thin bounded bridge. Process-native registry owns client lifetimes, not Flutter engines. */
class TelnyxKmpPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private data class Request(val call: MethodCall, val id: Long)
    private val requests = ConcurrentHashMap<Long, MethodChannel.Result>()
    private val nextId = AtomicLong()
    companion object { private val admitted = AtomicInteger(); private val controlAdmissions = AtomicInteger() }
    private var scope: CoroutineScope? = null
    private var ingress: Channel<Request>? = null
    private var channel: MethodChannel? = null
    private val registry get() = AndroidV2BridgeFactory.registry
    private var appContext: Context? = null
    private var deviceObserver: V2AudioDeviceObserver? = null
    private var configuredSession: String? = null
    private val telemetrySuspended = AtomicBoolean(false)
    private val liveCallHandles = ConcurrentHashMap.newKeySet<String>()
    private val deviceLock = Any()
    private var deviceInventory: List<V2AudioDevice>? = null
    private var deviceOutput: V2AudioDevice? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        val owner = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val queue = Channel<Request>(64)
        scope = owner; ingress = queue
        channel = MethodChannel(binding.binaryMessenger, "com.telnyx/call_report_v2").also { it.setMethodCallHandler(this) }
        owner.launch { for (request in queue) process(request) }
    }

    private suspend fun process(request: Request) {
        if (!requests.containsKey(request.id)) { admitted.decrementAndGet(); return }
        try {
            // Only codec-encodable values cross the channel: a Kotlin `Unit` (or any other value the
            // StandardMessageCodec rejects) would make success() throw after the request was removed,
            // leaving the Dart call pending forever and blocking the ordered V2 queue behind it.
            val output = execute(request.call).takeUnless { it is Unit }
            withContext(Dispatchers.Main) {
                val result = requests.remove(request.id) ?: return@withContext
                try { result.success(output) } catch (_: Exception) {
                    result.error("call_report_v2", "Native V2 result not encodable", null)
                }
            }
        } catch (_: Exception) {
            withContext(Dispatchers.Main) { requests.remove(request.id)?.error("call_report_v2", "Native V2 observation rejected", null) }
        } finally { admitted.decrementAndGet() }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val id = nextId.incrementAndGet()
        val owner = scope
        if (owner == null) { result.error("call_report_v2_detached", "Native V2 bridge detached", null); return }
        val control = call.method == "shutdown"
        if ((if (control) controlAdmissions.incrementAndGet() else admitted.incrementAndGet()) > 64) {
            (if (control) controlAdmissions else admitted).decrementAndGet()
            result.error("call_report_v2_overflow", "Native V2 bridge ingress is full", null); return
        }
        requests[id] = result
        if (control) {
            admitted.incrementAndGet()
            owner.launch { try { process(Request(call, id)) } finally { controlAdmissions.decrementAndGet() } }
        } else if (ingress?.trySend(Request(call, id))?.isSuccess != true) {
            admitted.decrementAndGet()
            requests.remove(id)?.error("call_report_v2_overflow", "Native V2 bridge ingress is full", null)
        }
    }

    private suspend fun execute(call: MethodCall): Any? {
        val args = call.arguments as? Map<*, *> ?: error("Expected argument map")
        if (call.method == "configure") {
            val session = registry.configure(V2BridgeConfiguration(
                args.string("nativeClientKey"), args.string("sdkInstanceId"), args.string("sdkVersion"),
                args.string("osVersion").ifEmpty { android.os.Build.VERSION.RELEASE }, "flutter", args.string("environment"), args.string("loginType"),
                args["captureOnly"] as? Boolean ?: false, args["enabled"] as? Boolean ?: true))
            startDeviceObservation(session)
            return session
        }
        val session = args.string("session")
        if (call.method == "shutdown") { stopDeviceObservation(); registry.shutdown(session); return null }
        val client = registry.client(session)
        return when (call.method) {
            "configureSip" -> { telemetrySuspended.set(false); client.configureSipAt(args.string("login"), args.string("password"), args.string("timestamp")); null }
            "configureAnonymous" -> { telemetrySuspended.set(false); client.configureAnonymousAt(args.string("targetType"), args.string("targetId"), args.string("timestamp")); null }
            "configureToken" -> { telemetrySuspended.set(false); client.configureTokenAt(args.string("token"), args.string("timestamp")); null }
            "beginCall" -> if (args["replace"] == true) client.beginCall(args.string("callId")) else client.adoptCall(args.string("callId"))
            "signalingContext" -> {
                val loginType = V2Json.codec.decodeFromJsonElement(LoginType.serializer(), JsonPrimitive(args.string("loginType")))
                client.updateSignalingContext((args["generation"] as? Number)?.toLong(), args["voiceSdkId"] as? String,
                    args["serverSessionId"] as? String, loginType); null
            }
            "submit" -> {
                val facts = args["facts"] as? List<*> ?: error("Missing facts")
                require(facts.size <= 100)
                val mapped = ArrayList<V2BridgeFact>(facts.size)
                val startedHandles = ArrayList<String>()
                var endedHandle: String? = null
                for (raw in facts) {
                    val map = raw as? Map<*, *> ?: error("Expected fact")
                    when (map.string("type")) {
                        "callStarted" -> if (!startedHandles.contains(map.string("callHandle"))) startedHandles.add(map.string("callHandle"))
                        "callEnded" -> if (endedHandle == null) endedHandle = map.string("callHandle")
                        "callEndedWithCause" -> if (endedHandle == null) endedHandle = map.string("call_handle")
                    }
                    mapped.add(withPayloadFact(fact(map), map))
                }
                val additions = ArrayList<V2BridgeFact>()
                for (handle in startedHandles) {
                    if (handle == endedHandle) continue
                    if (mapped.size + additions.size >= 100) break
                    additions.addAll(callStartDeviceFacts(handle))
                }
                if (additions.size > 0 && mapped.size + additions.size <= 100) {
                    mapped.addAll(additions)
                    client.submit(mapped)
                } else {
                    client.submit(mapped)
                    if (additions.size > 0) client.submit(additions)
                }
                if (endedHandle != null) synchronized(deviceLock) { liveCallHandles.remove(endedHandle) }
                null
            }
            "capturedFrames" -> client.capturedFrames()
            "downlink" -> downlinkKbps()
            "permissions" -> permissions()
            "audioInputFormat" -> audioInputFormat()
            "nextLogin" -> { client.nextLogin(args["resumeSessionId"] as? String, args.string("rpcId")); null }
            "suspend" -> { telemetrySuspended.set(true); client.suspendTelemetry(); null }
            "resume" -> { telemetrySuspended.set(false); client.resumeTelemetry(); null }
            else -> error("Unsupported V2 method")
        }
    }

    private fun fact(value: Map<*, *>): V2BridgeFact {
        val timestamp = value["timestamp"] as? String
        return when (value.string("type")) {
            "consoleLog" -> V2BridgeFacts.consoleLog(value.string("level"), value["message"] as? String ?: error("Missing message"), timestamp)
            "iceConnectionState" -> V2BridgeFacts.iceConnectionState(value.string("callHandle"), value.string("state"), timestamp)
            "callTiming" -> V2BridgeFacts.callTiming(value.string("callHandle"), value.string("field"), value.number("elapsedMs"), value["complete"] as? Boolean ?: error("Missing complete"), timestamp)
            "socketStarting" -> V2BridgeFacts.socketStarting(value.string("url"), timestamp)
            "socketOpened" -> V2BridgeFacts.socketOpened(value.string("url"), timestamp)
            "socketClosed" -> V2BridgeFacts.socketClosed((value["code"] as? Number)?.toInt(), value["reason"] as? String,
                value["failed"] as? Boolean ?: error("Missing failed"), value["byClient"] as? Boolean ?: error("Missing byClient"), timestamp)
            "signalingFrame" -> V2BridgeFacts.signalingFrame(value["text"] as? String ?: error("Missing frame"), value["outbound"] as? Boolean ?: error("Missing outbound"), timestamp)
            "clientReady" -> V2BridgeFacts.clientReady(timestamp)
            "gateway" -> V2BridgeFacts.gateway(value.string("state"), timestamp)
            "sdkCreated" -> V2BridgeFacts.sdkCreated(value.number("durationMs"), timestamp)
            "appState" -> V2BridgeFacts.appState(value.string("state"), timestamp)
            "callState" -> V2BridgeFacts.callState(value.string("callHandle"), value.string("state"), timestamp)
            "peerCreated" -> V2BridgeFacts.peerCreated(value.string("callHandle"), timestamp)
            "callStarted" -> V2BridgeFacts.callStarted(value.string("callHandle"), value.string("direction"),
                value["trickleIce"] as? Boolean ?: error("Missing trickleIce"), value["forceRelay"] as? Boolean ?: error("Missing forceRelay"),
                value["isReattach"] as? Boolean ?: error("Missing isReattach"), value["audioEnabled"] as? Boolean ?: error("Missing audioEnabled"),
                value["videoEnabled"] as? Boolean ?: error("Missing videoEnabled"), value.number("iceServersCount").also { require(it % 1 == 0.0) }.toInt(),
                value["customIceServers"] as? Boolean ?: error("Missing customIceServers"), timestamp,
                callerNumber = value.textOrNull("caller_number"), callerName = value.textOrNull("caller_name"),
                destinationNumber = value.textOrNull("destination_number"), preferredCodecs = value.stringListOrNull("preferred_codecs"),
                customHeaderNames = value.stringListOrNull("custom_header_names"))
            "stats" -> {
                val numbers = value["numbers"] as? Map<*, *> ?: error("Missing stats")
                require(numbers.size <= 256)
                V2BridgeFacts.stats(value.string("callHandle"), numbers.entries.associate {
                    require(it.key is String && it.value is Number)
                    (it.key as String) to (it.value as Number).toDouble()
                }, value.number("intervalMs"), value["candidatePairId"] as? String, timestamp)
            }
            "callEnded" -> V2BridgeFacts.callEnded(value.string("callHandle"), value.string("reason"),
                value.string("lastState"), value["answered"] as? Boolean ?: error("Missing answered"), value.number("durationMs"), timestamp)
            "callEndedWithCause" -> V2BridgeFacts.callEndedWithCause(value.string("call_handle"), value.string("reason"),
                value.string("last_state"), value["answered"] as? Boolean ?: error("Missing answered"), value.number("duration_ms"),
                cause = value.textOrNull("cause"), causeCode = value.intOrNull("cause_code"), sipCode = value.intOrNull("sip_code"),
                sipReason = value.textOrNull("sip_reason"), initiator = value.textOrNull("initiator"), timestamp = timestamp)
            "callWarning" -> V2BridgeFacts.callWarning(value.string("call_handle"), value.int("code"),
                name = value.textOrNull("name"), metric = value.textOrNull("metric"), value = value.doubleOrNull("value"),
                threshold = value.doubleOrNull("threshold"), message = value.textOrNull("message"), timestamp = timestamp)
            "iceCandidate" -> V2BridgeFacts.iceCandidate(value.string("call_handle"), value.string("candidate_line"),
                value.string("side"), relayProtocol = value.textOrNull("relay_protocol"), url = value.textOrNull("url"),
                signaled = value["signaled"] as? Boolean, sinceGatheringStartedMs = value.doubleOrNull("since_gathering_started_ms"),
                sdpMid = value.textOrNull("sdp_mid"), sdpMLineIndex = value.intOrNull("sdp_m_line_index"),
                iceGatheringState = value.textOrNull("ice_gathering_state"), timestamp = timestamp)
            "mediaSnapshot" -> V2BridgeFacts.mediaSnapshot(value.string("call_handle"), value.string("payload"), timestamp)
            "error" -> V2BridgeFacts.error(value.string("call_handle"), name = value.textOrNull("name"),
                message = value.textOrNull("message") ?: "", code = value.textOrNull("code"),
                isFatal = value["is_fatal"] as? Boolean ?: false, details = value.stringOrNull("details"), timestamp = timestamp)
            "logEntry" -> V2BridgeFacts.logEntry(value.string("level"), value.string("message"), timestamp)
            "networkChanged" -> networkChangedFact(value, timestamp)
            "callIdentifiers" -> V2BridgeFacts.callIdentifiers(value.string("call_handle"),
                value.stringOrNull("telnyx_leg_id"), value.stringOrNull("telnyx_session_id"),
                value.stringOrNull("sip_call_id"), timestamp)
            "peerStates" -> V2BridgeFacts.peerStates(value.string("call_handle"),
                value.stringOrNull("signaling_state"), value.stringOrNull("ice_connection_state"),
                value.stringOrNull("ice_gathering_state"), value.stringOrNull("connection_state"), timestamp)
            "mediaPermission" -> mediaPermissionFact(value, timestamp)
            "socketFailed" -> socketFailedFact(value, timestamp)
            "hostEvent" -> hostEventFact(value, timestamp)
            "pushNotification" -> nativePush("push_notification", PushNotificationPayload.serializer(), PushNotificationPayload(
                value.string("stage"), value.string("observationSource"), value.pushContext(), value.stringOrNull("outcome"),
                value.stringOrNull("reason"), value.numberOrNull("durationMs"), value.stringOrNull("appState"),
                value.observationId(), value.extra()), value.stringOrNull("callHandle"), timestamp)
            "callNotification" -> nativePush("call_notification", CallNotificationPayload.serializer(), CallNotificationPayload(
                value.string("stage"), value.string("observationSource"), value.pushContext(), value.stringOrNull("surface"),
                value.stringOrNull("uiOwner"), value["customUi"] as? Boolean, value.stringOrNull("action"),
                value.stringOrNull("actionId"), value.stringOrNull("outcome"), value.stringOrNull("reason"),
                value.numberOrNull("durationMs"), value.instrumentation(), value.observationId(), value.extra()),
                value.stringOrNull("callHandle"), timestamp)
            "pushAttachment" -> nativePush("push_attachment", PushAttachmentPayload.serializer(), PushAttachmentPayload(
                value.string("stage"), value.string("observationSource"), value.pushContext(), value.stringOrNull("outcome"),
                value.stringOrNull("reason"), value.numberOrNull("durationMs"), value.stringOrNull("errorCode"),
                value.stringOrNull("attemptId"), value.observationId(), value.extra()), value.stringOrNull("callHandle"), timestamp)
            "callAction" -> nativePush("call_action", CallActionPayload.serializer(), CallActionPayload(
                value.string("action"), value.string("observationSource"), value.pushContext(),
                value.stringOrNull("interactionSource"), value.observationId(), value.extra()),
                value.stringOrNull("callHandle"), timestamp)
            "pushRegistration" -> nativePush("push_registration", PushRegistrationPayload.serializer(), PushRegistrationPayload(
                value.string("state"), value.string("observationSource"), value.stringOrNull("provider"),
                value.stringOrNull("outcome"), value.stringOrNull("reason"), value.stringOrNull("errorCode"),
                value.observationId(), value.extra()), null, timestamp)
            "pushDiagnostic" -> nativePush("push_diagnostic", PushDiagnosticPayload.serializer(), PushDiagnosticPayload(
                value.string("kind"), value.string("observationSource"), value.stringOrNull("outcome"),
                value.stringOrNull("reason"), value.numberOrNull("durationMs"), value.stringOrNull("errorCode"),
                value.stringOrNull("action"), value.pushContext(), value.observationId(), value.extra()), null, timestamp)
            else -> error("Unsupported semantic fact")
        }
    }

    // ---------------------------------------------------------------------------
    // Native audio device observation (JS session `device_list_changed` /
    // `output_device_changed` and per-call `input_device_changed` /
    // `output_device_changed`), mirroring the native SDK's observer.
    // ---------------------------------------------------------------------------

    private fun startDeviceObservation(session: String) {
        val context = appContext ?: return
        stopDeviceObservation()
        configuredSession = session
        val observer = V2AudioDeviceObserver(context, object : V2AudioDeviceObserver.Sink {
            override fun inventoryChanged(
                devices: List<V2AudioDevice>,
                added: List<V2AudioDevice>,
                removed: List<V2AudioDevice>
            ) {
                synchronized(deviceLock) { deviceInventory = devices }
                emitDeviceInventory(devices, added, removed)
            }

            override fun outputChanged(device: V2AudioDevice?) {
                val changed = synchronized(deviceLock) {
                    if (deviceOutput == device) null else device.also { deviceOutput = device }
                }
                if (changed != null) emitDeviceOutput(changed)
            }
        })
        deviceObserver = observer
        observer.start()
    }

    private fun stopDeviceObservation() {
        deviceObserver?.stop()
        deviceObserver = null
        configuredSession = null
        synchronized(deviceLock) {
            deviceInventory = null
            deviceOutput = null
        }
        liveCallHandles.clear()
    }

    /** JS wire device list entry: {id, label, kind}. */
    private fun listedDeviceJson(device: V2AudioDevice): JsonObject = buildJsonObject {
        put("id", JsonPrimitive(device.id))
        put("label", JsonPrimitive(device.label))
        put("kind", JsonPrimitive(if (device.input) "audioinput" else "audiooutput"))
    }

    /** JS wire device change payload: {device, device_count?, initial?}. */
    private fun deviceJson(id: String, label: String, deviceCount: Double?, initial: Boolean?): String =
        buildJsonObject {
            put("device", buildJsonObject {
                put("id", JsonPrimitive(id))
                put("label", JsonPrimitive(label))
            })
            deviceCount?.let { put("device_count", JsonPrimitive(it)) }
            initial?.let { put("initial", JsonPrimitive(it)) }
        }.toString()

    private fun deviceTimestamp(): String = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US).apply {
        timeZone = TimeZone.getTimeZone("UTC")
    }.format(Date())

    private fun emitDeviceInventory(
        devices: List<V2AudioDevice>,
        added: List<V2AudioDevice>,
        removed: List<V2AudioDevice>
    ) {
        if (telemetrySuspended.get()) return
        val session = configuredSession ?: return
        val json = buildJsonObject {
            put("devices", buildJsonArray { devices.take(128).forEach { add(listedDeviceJson(it)) } })
            put("added", buildJsonArray { added.forEach { add(listedDeviceJson(it)) } })
            put("removed", buildJsonArray { removed.forEach { add(listedDeviceJson(it)) } })
        }.toString()
        val sessionWide = listOf(V2BridgeFacts.hostEvent("device_list_changed", json, deviceTimestamp()))
        val perCall = liveCallHandles.map { handle ->
            handle to inputDeviceFact(handle, initial = false)
        }
        submitDeviceFacts(session, sessionWide, perCall)
    }

    private fun emitDeviceOutput(device: V2AudioDevice) {
        if (telemetrySuspended.get()) return
        val session = configuredSession ?: return
        val outputCount = synchronized(deviceLock) { deviceInventory?.count { !it.input }?.toDouble() }
        val sessionWide = listOf(
            V2BridgeFacts.hostEvent("output_device_changed",
                deviceJson(device.id, device.label, deviceCount = null, initial = null), deviceTimestamp())
        )
        val perCall = liveCallHandles.map { handle ->
            handle to V2BridgeFacts.hostEventForCall("output_device_changed",
                deviceJson(device.id, device.label, outputCount, initial = false), handle, deviceTimestamp())
        }
        submitDeviceFacts(session, sessionWide, perCall)
    }

    /** Per-call initial device facts, appended to the batch that submits `callStarted`. */
    private fun callStartDeviceFacts(handle: String): List<V2BridgeFact> = synchronized(deviceLock) {
        if (telemetrySuspended.get() || !liveCallHandles.add(handle)) return@synchronized emptyList()
        val inputCount = deviceInventory?.count { it.input }?.toDouble()
        val outputCount = deviceInventory?.count { !it.input }?.toDouble()
        val facts = ArrayList<V2BridgeFact>(2)
        deviceOutput?.let { device ->
            facts.add(V2BridgeFacts.hostEventForCall("output_device_changed",
                deviceJson(device.id, device.label, outputCount, initial = true), handle, deviceTimestamp()))
        }
        facts.add(V2BridgeFacts.hostEventForCall("input_device_changed",
            deviceJson("call-microphone", "microphone", inputCount, initial = true), handle, deviceTimestamp()))
        facts
    }

    private fun inputDeviceFact(handle: String, initial: Boolean): V2BridgeFact {
        val inputCount = synchronized(deviceLock) { deviceInventory?.count { it.input }?.toDouble() }
        return V2BridgeFacts.hostEventForCall("input_device_changed",
            deviceJson("call-microphone", "microphone", inputCount, initial), handle, deviceTimestamp())
    }

    /**
     * JS input_settings.sample_rate / channel_count for the microphone WebRTC records with (native #903
     * V2AudioInputFormat). flutter_webrtc (no WebRTC.initialize options from the SDK) builds the default
     * JavaAudioDeviceModule: mono input (useStereoInput false) at WebRtcAudioManager.getSampleRate, i.e.
     * 8000 Hz on an old goldfish emulator, else the AudioManager OUTPUT_SAMPLE_RATE property, falling back to
     * 16000 Hz. That method is package-private, so this applies the same rules. Null when the read throws.
     */
    private fun audioInputFormat(): Map<String, Int>? {
        val context = appContext ?: return null
        val emulator = android.os.Build.HARDWARE == "goldfish" && android.os.Build.BRAND.startsWith("generic_")
        val sampleRate = if (emulator) 8000 else runCatching {
            val manager = context.getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
            manager.getProperty(android.media.AudioManager.PROPERTY_OUTPUT_SAMPLE_RATE)
                ?.toIntOrNull()?.takeIf { it > 0 } ?: 16000
        }.getOrNull() ?: return null
        return mapOf("sampleRate" to sampleRate, "channelCount" to 1)
    }

    /**
     * JS sdk_created permissions: exactly what the platform reports —
     * granted or denied; the not-yet-asked state is not distinguishable
     * through checkSelfPermission, so it never invents one.
     */
    private fun permissions(): Map<String, String> {
        val context = appContext ?: error("No app context")
        fun state(permission: String): String =
            if (context.checkSelfPermission(permission) ==
                android.content.pm.PackageManager.PERMISSION_GRANTED
            ) "granted" else "denied"
        return mapOf(
            "microphone_permission" to state(android.Manifest.permission.RECORD_AUDIO),
            "camera_permission" to state(android.Manifest.permission.CAMERA),
        )
    }

    /**
     * The platform's downstream bandwidth estimate, as
     * NetworkCapabilities.linkDownstreamBandwidthKbps / 1000; null when the
     * platform has no value.
     */
    private fun downlinkKbps(): Double? {
        val context = appContext ?: return null
        val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE)
            as? android.net.ConnectivityManager ?: return null
        return manager.allNetworks.firstNotNullOfOrNull { network ->
            val capabilities = manager.getNetworkCapabilities(network)
            val kbps = capabilities?.linkDownstreamBandwidthKbps ?: 0
            if (kbps > 0) kbps / 1000.0 else null
        }
    }

    /** One submit per fact so one stale call handle cannot lose the rest of the observation. */
    private fun submitDeviceFacts(
        session: String,
        sessionWide: List<V2BridgeFact>,
        perCall: List<Pair<String, V2BridgeFact>>
    ) {
        val owner = scope ?: return
        owner.launch {
            val client = try { registry.client(session) } catch (_: Exception) { return@launch }
            for (fact in sessionWide) {
                try { client.submit(listOf(fact)) } catch (_: Exception) {}
            }
            for ((_, fact) in perCall) {
                try { client.submit(listOf(fact)) } catch (_: Exception) {}
            }
        }
    }

    /**
     * JS `network_changed`, built by the shared factory; a copy the host stamped with a
     * handle is re-issued on that call's lease (B1 fan-out); without one it stays
     * session-wide.
     */
    private fun networkChangedFact(value: Map<*, *>, timestamp: String?): V2BridgeFact {
        val fact = V2BridgeFacts.networkChanged(value.string("network_type"),
            value["online"] as? Boolean ?: error("Missing online"),
            initial = value["initial"] as? Boolean ?: false, effectiveType = value.textOrNull("effective_type"),
            downlinkMbps = value.doubleOrNull("downlink_mbps"), trigger = value.textOrNull("trigger"),
            connectionType = value.textOrNull("connection_type"), timestamp = timestamp)
        return when (val handle = value.stringOrNull("call_handle")) {
            null -> fact
            else -> V2BridgeFacts.forCall(fact, handle)
        }
    }

    /** JS `media_permission` for one call's getUserMedia answer (contract host event). */
    private fun mediaPermissionFact(value: Map<*, *>, timestamp: String?): V2BridgeFact {
        val kind = value.string("kind")
        require(kind == "microphone" || kind == "camera") { "Unsupported media_permission kind" }
        val granted = value["granted"] as? Boolean ?: error("Missing granted")
        val failure = (value["error"] as? Map<*, *>)?.takeIf { !granted }?.let {
            buildJsonObject {
                put("name", JsonPrimitive(it.string("name")))
                put("message", JsonPrimitive((it["message"] as? String) ?: ""))
                it.textOrNull("code")?.let { code -> put("code", JsonPrimitive(code)) }
            }
        }
        val extra = value.extra()
        val json = buildJsonObject {
            put("kind", JsonPrimitive(kind))
            put("granted", JsonPrimitive(granted))
            put("after_recovery", JsonPrimitive(value["after_recovery"] as? Boolean ?: false))
            failure?.let { put("error", it) }
            extra?.let { put("extra", it) }
        }.toString()
        return V2BridgeFacts.hostEventForCall("media_permission", json, value.string("call_handle"), timestamp)
    }

    /**
     * JS `socket_failed` for a connect attempt that never opened (contract host event).
     * Like the JS SDK, a socket failure observed while a call is live is stamped with that
     * call's handle; the shared bridge then attributes it to the call lease.
     */
    private fun socketFailedFact(value: Map<*, *>, timestamp: String?): V2BridgeFact {
        val failure = value["error"] as? Map<*, *> ?: error("Missing error")
        val extra = value.extra()
        val json = buildJsonObject {
            put("error", buildJsonObject {
                put("name", JsonPrimitive(failure.string("name")))
                put("message", JsonPrimitive((failure["message"] as? String) ?: ""))
                put("code", JsonPrimitive(failure.string("code")))
            })
            value.doubleOrNull("close_code")?.let { put("close_code", JsonPrimitive(it)) }
            put("attempt", JsonPrimitive(value.number("attempt")))
            put("will_retry", JsonPrimitive(value["will_retry"] as? Boolean ?: error("Missing will_retry")))
            extra?.let { put("extra", it) }
        }.toString()
        return when (val handle = value.stringOrNull("call_handle")) {
            null -> V2BridgeFacts.hostEvent("socket_failed", json, timestamp)
            else -> V2BridgeFacts.hostEventForCall("socket_failed", json, handle, timestamp)
        }
    }

    /**
     * JS events the bridge never synthesizes (no bridge-derived equivalent). The host sends
     * the JS-shaped payload and the 0.2.12 A1/A2 public factories decode it with the strict
     * contract codec (unknown keys, missing required fields or wrong types throw), so the
     * host cannot widen the wire contract. Same allowlist as the React Native bridge (#187).
     * call_timings is the only call-scoped one and must name its call; the session events
     * (session_timings, gateway_check_*) may carry an optional call handle — like the JS SDK,
     * a session event observed while a call is live is stamped with that call.
     */
    private fun hostEventFact(value: Map<*, *>, timestamp: String?): V2BridgeFact {
        val event = value.string("event")
        val payload = value.string("payload")
        require(event != "call_timings" || value.stringOrNull("call_handle") != null) {
            "Host event scope mismatch"
        }
        return when (val handle = value.stringOrNull("call_handle")) {
            null -> V2BridgeFacts.hostEvent(event, payload, timestamp)
            else -> V2BridgeFacts.hostEventForCall(event, payload, handle, timestamp)
        }
    }

    /**
     * Optional `fields`/`extra` JSON maps on any fact map -> the 0.2.12 `withPayload`
     * enrichment. Facts whose own decoding already consumes `extra` keep it (never applied
     * twice).
     */
    private fun withPayloadFact(fact: V2BridgeFact, value: Map<*, *>): V2BridgeFact {
        if (extraConsumingFactTypes.contains(value.stringOrNull("type"))) return fact
        val fields = (value["fields"] as? Map<*, *>)?.takeIf { it.isNotEmpty() }?.toJsonString()
        val extra = (value["extra"] as? Map<*, *>)?.takeIf { it.isNotEmpty() }?.toJsonString()
        if (fields == null && extra == null) return fact
        return V2BridgeFacts.withPayload(fact, fields, extra)
    }

    private fun Map<*, *>.toJsonString(): String = buildJsonObject {
        forEach { (key, element) ->
            require(key is String && key.length in 1..128)
            put(key, toJsonElement(element))
        }
    }.toString()

    private val extraConsumingFactTypes = setOf(
        "mediaPermission", "socketFailed", "networkChanged",
        "pushNotification", "callNotification", "pushAttachment",
        "callAction", "pushRegistration", "pushDiagnostic",
    )

    private val nativePushJson = Json { explicitNulls = false; encodeDefaults = false }
    /** Encodes a contract-typed payload and hands it to the shared KMP decoder/validator. */
    private fun <T> nativePush(family: String, serializer: kotlinx.serialization.KSerializer<T>, payload: T,
                               callHandle: String?, timestamp: String?): V2BridgeFact {
        val json = nativePushJson.encodeToString(serializer, payload)
        return if (callHandle != null) V2BridgeFacts.nativePushForCall(family, json, callHandle, timestamp)
        else V2BridgeFacts.nativePush(family, json, timestamp)
    }

    private fun Map<*, *>.string(name: String): String = (this[name] as? String ?: error("Missing field")).also { require(it.length <= 4096) }
    private fun Map<*, *>.number(name: String): Double = (this[name] as? Number ?: error("Missing number")).toDouble()
    private fun Map<*, *>.int(name: String): Int = number(name).also { require(it % 1 == 0.0 && it >= Int.MIN_VALUE && it <= Int.MAX_VALUE) }.toInt()

    private fun Map<*, *>.stringOrNull(name: String): String? = (this[name] as? String)?.also {
        require(it.length <= 4096)
        require(it.isNotEmpty())
    }

    /** Empty strings collapse to null, mirroring the bridge's `takeIf { it.isNotEmpty() }`. */
    private fun Map<*, *>.textOrNull(name: String): String? = (this[name] as? String)?.takeIf {
        require(it.length <= 4096)
        it.isNotEmpty()
    }

    private fun Map<*, *>.intOrNull(name: String): Int? = (this[name] as? Number)?.toDouble()
        ?.also { require(it.isFinite() && it % 1 == 0.0 && it >= Int.MIN_VALUE && it <= Int.MAX_VALUE) }?.toInt()

    private fun Map<*, *>.doubleOrNull(name: String): Double? = (this[name] as? Number)?.toDouble()?.also {
        require(it.isFinite())
    }

    private fun Map<*, *>.stringListOrNull(name: String): List<String>? = (this[name] as? List<*>)?.map {
        (it as? String)?.takeIf { entry -> entry.isNotEmpty() && entry.length <= 1024 } ?: error("Invalid $name entry")
    }?.takeIf { it.isNotEmpty() }

    private fun Map<*, *>.numberOrNull(name: String): Double? = (this[name] as? Number)?.toDouble()?.also {
        require(it.isFinite())
    }

    private fun Map<*, *>.observationId(): String? =
        (this["observationId"] as? String)?.takeIf { it.isNotEmpty() && it.length <= 128 }
            ?: java.util.UUID.randomUUID().toString().lowercase()

    private fun Map<*, *>.pushContext(): NativePushContext? {
        val context = this["push"] as? Map<*, *> ?: return null
        val pushId = (context["pushId"] as? String)?.takeIf { it.isNotEmpty() && it.length <= 512 }
        val providerMessageId = (context["providerMessageId"] as? String)?.takeIf { it.isNotEmpty() && it.length <= 512 }
        val provider = (context["provider"] as? String)?.takeIf { it.isNotEmpty() && it.length <= 128 }
        val channel = (context["channel"] as? String)?.takeIf { it.isNotEmpty() && it.length <= 128 }
        val messageKind = (context["messageKind"] as? String)?.takeIf { it.isNotEmpty() && it.length <= 128 }
        return if (pushId == null && providerMessageId == null && provider == null && channel == null && messageKind == null) {
            null
        } else NativePushContext(pushId, providerMessageId, provider, channel, messageKind)
    }

    private fun Map<*, *>.instrumentation(): NativeNotificationInstrumentation? {
        val declared = this["instrumentation"] as? Map<*, *> ?: return null
        fun coverage(name: String): String? = (declared[name] as? String)?.takeIf { it.isNotEmpty() && it.length <= 32 }
        val value = NativeNotificationInstrumentation(
            coverage("receipt"), coverage("presentation"), coverage("actions"), coverage("dismissal"))
        return if (value.receipt == null && value.presentation == null && value.actions == null && value.dismissal == null) null else value
    }

    private fun Map<*, *>.extra(): JsonObject? {
        val raw = this["extra"] as? Map<*, *> ?: return null
        if (raw.isEmpty()) return null
        val encoded = Json.encodeToString(JsonObject.serializer(), toJsonObject(raw))
        require(encoded.encodeToByteArray().size <= 16 * 1024)
        return toJsonObject(raw)
    }

    private fun toJsonObject(value: Map<*, *>): JsonObject = buildJsonObject {
        value.forEach { (key, element) ->
            require(key is String && key.length in 1..128)
            put(key, toJsonElement(element))
        }
    }

    private fun toJsonElement(element: Any?): JsonElement = when (element) {
        null -> JsonNull
        is Boolean -> JsonPrimitive(element)
        is Number -> JsonPrimitive(element)
        is String -> JsonPrimitive(element)
        is Map<*, *> -> toJsonObject(element)
        is List<*> -> buildJsonArray { element.forEach { add(toJsonElement(it)) } }
        else -> error("Unsupported extra value")
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null); channel = null
        ingress?.close(); ingress = null
        requests.values.toList().forEach { it.error("call_report_v2_detached", "Native V2 bridge detached", null) }
        requests.clear()
        stopDeviceObservation()
        appContext = null
        (scope?.coroutineContext?.get(Job) as? CompletableJob)?.complete(); scope = null
        // Explicit shutdown only: native owners survive background isolate/engine transitions.
    }
}
