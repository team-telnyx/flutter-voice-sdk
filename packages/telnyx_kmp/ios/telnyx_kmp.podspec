Pod::Spec.new do |s|
  s.name = 'telnyx_kmp'
  s.version = '0.1.0'
  s.summary = 'Typed native candidate bridge for Telnyx Call Report V2'
  s.homepage = 'https://github.com/team-telnyx/flutter-voice-sdk'
  s.license = { :type => 'MIT' }
  s.author = { 'Telnyx' => 'developers@telnyx.com' }
  s.source = { :path => '.' }
  s.source_files = 'Classes/**/*'
  s.dependency 'Flutter'
  s.platform = :ios, '13.0'
  s.swift_version = '5.9'
  s.static_framework = true
  # Published release binary (TelnyxSharedModule 0.2.10, team-telnyx/telnyx-shared-module).
  # A local candidate is no longer required; the released 0.2.10 binary contains V2.
  s.dependency 'TelnyxSharedModule', '0.2.10'
end
