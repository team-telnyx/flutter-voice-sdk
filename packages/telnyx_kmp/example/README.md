# Real-engine V2 SDK bridge probe

Run the bounded Android/iOS fixtures described in [the companion README](../README.md)
and [local evidence](../LOCAL_VALIDATION.md). This host loads the actual Flutter SDK plus
native WebRTC/audio/preferences plugins, avoiding the full demo app's unrelated Firebase setup.
It proves production CallHandler-to-KMP integration, typed semantic events, sanitization, owner
adoption/cleanup and stale-fact process survival. It does not place a real telephone call.

The iOS probe uses CocoaPods per-project; the optional local official WebRTC simulator override
is checksum-verified using `tool/prepare_webrtc_candidate.py`. It never changes global Flutter
configuration or SDK/public dependency metadata. See local evidence for exact reproduction.
