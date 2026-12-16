import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:telnyx_flutter_webrtc/provider/profile_provider.dart';
import 'package:telnyx_flutter_webrtc/view/telnyx_client_view_model.dart';
import 'package:telnyx_webrtc/model/tx_server_configuration.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ProfileProvider persisted-environment readiness', () {
    test('exposes the shared prefs key other isolates read', () {
      expect(
        ProfileProvider.isDevEnvironmentPrefsKey,
        'is_dev_environment',
      );
    });

    test('reports the persisted dev flag once ready and not before', () async {
      SharedPreferences.setMockInitialValues({'is_dev_environment': true});
      final provider = ProfileProvider();
      expect(provider.isLoaded, isFalse);

      await provider.ready;

      expect(provider.isLoaded, isTrue);
      expect(provider.isDevEnvironment, isTrue);
    });

    test('defaults to production when nothing is persisted (new installs)',
        () async {
      SharedPreferences.setMockInitialValues(const {});
      final provider = ProfileProvider();

      await provider.ready;

      expect(provider.isLoaded, isTrue);
      expect(provider.isDevEnvironment, isFalse);
    });
  });

  group('TelnyxClientViewModel environment gating', () {
    test('derives the host from the persisted flag after the load completes',
        () async {
      SharedPreferences.setMockInitialValues({'is_dev_environment': true});
      final provider = ProfileProvider();
      final viewModel = TelnyxClientViewModel()
        ..attachProfileProvider(provider);
      addTearDown(viewModel.dispose);

      await viewModel.ensureEnvironmentApplied();

      expect(
        viewModel.telnyxClient.serverConfiguration.environment,
        WebRTCEnvironment.development,
      );
      expect(
        viewModel.telnyxClient.serverConfiguration.host,
        'rtcdev.telnyx.com',
      );
    });

    test('uses production when the persisted flag is absent', () async {
      SharedPreferences.setMockInitialValues(const {});
      final provider = ProfileProvider();
      final viewModel = TelnyxClientViewModel()
        ..attachProfileProvider(provider);
      addTearDown(viewModel.dispose);

      await viewModel.ensureEnvironmentApplied();

      expect(
        viewModel.telnyxClient.serverConfiguration.environment,
        WebRTCEnvironment.production,
      );
      expect(
        viewModel.telnyxClient.serverConfiguration.host,
        'rtc.telnyx.com',
      );
    });

    test('never applies the pre-load prod default while the flag is loading',
        () async {
      SharedPreferences.setMockInitialValues({'is_dev_environment': true});
      final provider = ProfileProvider();
      final viewModel = TelnyxClientViewModel()
        ..attachProfileProvider(provider);
      addTearDown(viewModel.dispose);

      // Not awaited: while the provider is still loading, the connect path
      // must wait rather than proceed with the prod default.
      final applied = viewModel.ensureEnvironmentApplied();
      await provider.ready;
      await applied;

      expect(
        viewModel.telnyxClient.serverConfiguration.environment,
        WebRTCEnvironment.development,
      );
    });
  });
}
