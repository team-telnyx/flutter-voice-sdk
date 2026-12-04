class DisablePushMessage {
  DisablePushMessage({
    required this.id,
    required this.method,
    required this.params,
    required this.jsonrpc,
  });

  final String id;
  final String method;
  final DisablePushParams params;
  final String jsonrpc;

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'id': id,
      'method': method,
      'params': params.toJson(),
      'jsonrpc': jsonrpc,
    };
  }
}

class DisablePushParams {
  DisablePushParams({this.user, this.loginToken, required this.userVariables});

  final String? user;
  final String? loginToken;
  final PushUserVariables userVariables;

  Map<String, dynamic> toJson() {
    final Map<String, dynamic> data = {'User-Agent': userVariables.toJson()};
    if (user != null) {
      data['user'] = user;
    }
    if (loginToken != null) {
      data['login_token'] = loginToken;
    }
    return data;
  }
}

class PushUserVariables {
  PushUserVariables({
    required this.pushNotificationToken,
    required this.pushNotificationProvider,
    this.pushNotificationEnvironment,
  });

  final String pushNotificationToken;
  final String pushNotificationProvider;
  /// The push environment of the registration to remove, for example
  /// `production`. Not sent when null.
  final String? pushNotificationEnvironment;

  Map<String, dynamic> toJson() {
    // Same keys as the login message and the Android and iOS SDKs.
    return <String, dynamic>{
      'push_device_token': pushNotificationToken,
      'push_notification_provider': pushNotificationProvider,
      if (pushNotificationEnvironment != null)
        'push_notification_environment': pushNotificationEnvironment,
    };
  }
}
