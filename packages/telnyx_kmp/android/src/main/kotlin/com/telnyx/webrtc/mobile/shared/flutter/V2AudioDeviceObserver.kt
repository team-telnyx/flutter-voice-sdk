package com.telnyx.webrtc.mobile.shared.flutter

import android.content.Context
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.util.concurrent.Executor

/** One Android session-local audio device fact; never a product name or address. */
internal data class V2AudioDevice(val id: String, val label: String, val input: Boolean)

/** AudioDeviceInfo type -> the JS label vocabulary; kind follows the direction. */
internal fun AudioDeviceInfo.toV2AudioDevice(input: Boolean) = V2AudioDevice(
    id = "android:$id:${if (input) "input" else "output"}",
    label = when (type) {
        AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "earpiece"
        AudioDeviceInfo.TYPE_BUILTIN_SPEAKER, AudioDeviceInfo.TYPE_BUILTIN_SPEAKER_SAFE -> "speaker"
        AudioDeviceInfo.TYPE_BUILTIN_MIC -> "microphone"
        AudioDeviceInfo.TYPE_WIRED_HEADSET -> "wired_headset"
        AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "wired_headphones"
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO, AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
        AudioDeviceInfo.TYPE_BLE_HEADSET, AudioDeviceInfo.TYPE_BLE_SPEAKER,
        AudioDeviceInfo.TYPE_BLE_BROADCAST -> "bluetooth"
        AudioDeviceInfo.TYPE_USB_DEVICE, AudioDeviceInfo.TYPE_USB_ACCESSORY,
        AudioDeviceInfo.TYPE_USB_HEADSET -> "usb"
        AudioDeviceInfo.TYPE_HEARING_AID -> "hearing_aid"
        AudioDeviceInfo.TYPE_HDMI, AudioDeviceInfo.TYPE_HDMI_ARC,
        AudioDeviceInfo.TYPE_HDMI_EARC -> "hdmi"
        AudioDeviceInfo.TYPE_LINE_ANALOG, AudioDeviceInfo.TYPE_LINE_DIGITAL -> "line"
        AudioDeviceInfo.TYPE_TELEPHONY -> "telephony"
        else -> "other"
    },
    input = input
)

/** Inventory diff by id, in inventory order. */
internal fun v2DeviceListDiff(
    previous: List<V2AudioDevice>,
    next: List<V2AudioDevice>
): Pair<List<V2AudioDevice>, List<V2AudioDevice>> {
    val before = previous.associateBy { it.id }
    val after = next.associateBy { it.id }
    return next.filter { it.id !in before } to previous.filter { it.id !in after }
}

/** Observes device facts without changing audio focus, routing or communication mode. */
internal class V2AudioDeviceObserver(context: Context, private val sink: Sink) {
    interface Sink {
        /** A full inventory refresh with its added/removed diff. */
        fun inventoryChanged(
            devices: List<V2AudioDevice>,
            added: List<V2AudioDevice>,
            removed: List<V2AudioDevice>
        )

        /** The selected communication output device, or null when it cleared. */
        fun outputChanged(device: V2AudioDevice?)
    }

    private val audioManager =
        context.applicationContext.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
    private val lock = Any()
    private var generation = 0L
    private var callback: AudioDeviceCallback? = null
    private var communicationObserver: CommunicationObserver? = null
    private var inventory: List<V2AudioDevice>? = null

    fun start() = synchronized(lock) {
        if (callback != null) return@synchronized
        val manager = audioManager ?: return@synchronized
        val epoch = ++generation
        val handler = Handler(Looper.getMainLooper())
        val listener = object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) = refresh(epoch)
            override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) = refresh(epoch)
        }
        callback = listener
        try {
            manager.registerAudioDeviceCallback(listener, handler)
        } catch (_: RuntimeException) {
            callback = null
            try {
                manager.unregisterAudioDeviceCallback(listener)
            } catch (_: RuntimeException) {
                // A binder may attach before failing; delivery is invalidated by the epoch anyway.
            }
            return@synchronized
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val observer = CommunicationObserver(manager, Executor { handler.post(it) }) { device ->
                synchronized(lock) outputChanged@{
                    if (generation != epoch || callback == null) return@outputChanged
                    val next = try {
                        device?.toV2AudioDevice(input = false)
                    } catch (_: RuntimeException) {
                        return@outputChanged
                    }
                    if (next == null) {
                        output = null
                        try {
                            sink.outputChanged(null)
                        } catch (_: RuntimeException) {
                            // Diagnostics must not escape a framework callback.
                        }
                    } else if (output != next) {
                        output = next
                        try {
                            sink.outputChanged(next)
                        } catch (_: RuntimeException) {
                            // Diagnostics must not escape a framework callback.
                        }
                    }
                }
            }
            communicationObserver = observer
            observer.start()
        }
        refresh(epoch)
    }

    fun stop() = synchronized(lock) {
        ++generation
        val listener = callback
        callback = null
        communicationObserver?.stop()
        communicationObserver = null
        if (listener != null) {
            try {
                audioManager?.unregisterAudioDeviceCallback(listener)
            } catch (_: RuntimeException) {
                // Callbacks from an already queued delivery are rejected by generation.
            }
        }
        inventory = null
    }

    private fun refresh(epoch: Long) = synchronized(lock) {
        if (epoch != generation || callback == null) return@synchronized
        val next = try {
            audioManager?.getDevices(AudioManager.GET_DEVICES_ALL)?.flatMap { device ->
                buildList {
                    if (device.isSource) add(device.toV2AudioDevice(input = true))
                    if (device.isSink) add(device.toV2AudioDevice(input = false))
                }
            }?.distinctBy { it.id }?.sortedBy { it.id } ?: return@synchronized
        } catch (_: RuntimeException) {
            return@synchronized
        }
        if (inventory == next) return@synchronized
        val (added, removed) = v2DeviceListDiff(inventory.orEmpty(), next)
        inventory = next
        try {
            sink.inventoryChanged(next, added, removed)
        } catch (_: RuntimeException) {
            // Diagnostics must not escape a framework callback.
        }
    }

    /** Isolated so older Android releases never load API 31 listener types. */
    private class CommunicationObserver(
        private val manager: AudioManager,
        private val executor: Executor,
        private val observed: (AudioDeviceInfo?) -> Unit
    ) {
        private val listener = AudioManager.OnCommunicationDeviceChangedListener { observed(it) }
        private var registered = false

        fun start() {
            try {
                registered = true
                manager.addOnCommunicationDeviceChangedListener(executor, listener)
                observed(manager.communicationDevice)
            } catch (_: RuntimeException) {
                // A binder may attach before failing. No inferred output event is emitted.
                registered = false
            }
        }

        fun stop() {
            if (!registered) return
            registered = false
            try {
                manager.removeOnCommunicationDeviceChangedListener(listener)
            } catch (_: RuntimeException) {
                // The enclosing observer has already invalidated queued callbacks.
            }
        }
    }

    private var output: V2AudioDevice? = null
}
