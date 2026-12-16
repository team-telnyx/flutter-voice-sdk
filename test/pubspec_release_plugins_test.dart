import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Returns the package names declared directly under a top-level pubspec
/// section (e.g. `dependencies:` or `dev_dependencies:`).
Set<String> _sectionPackages(List<String> lines, String section) {
  final names = <String>{};
  var inSection = false;
  for (final line in lines) {
    if (line.trim().isEmpty || line.trimLeft().startsWith('#')) continue;
    final isTopLevel = !line.startsWith(' ') && !line.startsWith('\t');
    if (isTopLevel) {
      inSection = line.trim() == '$section:';
      continue;
    }
    if (!inSection) continue;
    final match = RegExp(r'^  ([A-Za-z0-9_]+):').firstMatch(line);
    if (match != null) names.add(match.group(1)!);
  }
  return names;
}

void main() {
  // Flutter drops every plugin that is only reachable through a
  // dev_dependency from release builds (flutter_tools flutter_plugins.dart,
  // "Filter out dev dependencies for release builds"). The demo app's SDK
  // brings flutter_webrtc and telnyx_kmp, so if telnyx_webrtc sits under
  // dev_dependencies a release APK/IPA has no FlutterWebRTCPlugin or
  // TelnyxKmpPlugin: MissingPluginException on accept and no V2 telemetry.
  test('demo app depends on telnyx_webrtc as a regular dependency', () {
    final lines = File('pubspec.yaml').readAsLinesSync();
    final deps = _sectionPackages(lines, 'dependencies');
    final devDeps = _sectionPackages(lines, 'dev_dependencies');

    expect(deps, contains('telnyx_webrtc'));
    expect(devDeps, isNot(contains('telnyx_webrtc')),
        reason: 'a dev_dependency entry marks the SDK plugins as '
            'dev-only and release builds would drop them');
  });
}
