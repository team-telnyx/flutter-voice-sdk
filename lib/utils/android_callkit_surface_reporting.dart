/// Reporting policy for Android CallKit surface observations.
///
/// flutter_callkit_incoming fans every event out to every isolate that
/// subscribed, and re-emits a `decline` for a call notification it still
/// owns when the call is torn down by the app (for example when an in-app
/// answered call ends). A surface `decline` is only a real user decline while
/// the call is still ringing or unanswered; once the call was answered,
/// activated or ended locally, the plugin event carries no decline intent and
/// must not be reported as one.
class AndroidCallKitSurfaceReporting {
  /// Decides whether a CallKit `decline` event may be reported as a
  /// `call_notification` stage `action` observation with action `decline`.
  ///
  /// - [declinedCallId]: the CallKit event's call id, when the event carries
  ///   one. Events without an id cannot be correlated and stay reportable to
  ///   keep the surface observation complete.
  /// - [ringingCallId]: the call id of the invitation still ringing in the
  ///   view model, when one exists.
  /// - [answeredCallId]: the call id of the call currently answered, active
  ///   or just ended locally in the view model, when one exists.
  /// - [ignoreCallKitEvent]: result of the view model's stale-event guard.
  static bool shouldReportDecline({
    required String? declinedCallId,
    required String? ringingCallId,
    required String? answeredCallId,
    required bool ignoreCallKitEvent,
  }) {
    if (ignoreCallKitEvent) {
      return false;
    }
    if (declinedCallId == null || declinedCallId.isEmpty) {
      return true;
    }
    if (ringingCallId != null && ringingCallId == declinedCallId) {
      return true;
    }
    if (answeredCallId != null && answeredCallId == declinedCallId) {
      return false;
    }
    return true;
  }
}
