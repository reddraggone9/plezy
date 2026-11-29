import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/services/download_manager_service.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/vex/metered_network.dart';

import '../test_helpers/prefs.dart';
import 'metered_network_mock.dart';

class _Link extends ConnectivityPlatform {
  _Link(this.links);
  final List<ConnectivityResult> links;
  @override
  Future<List<ConnectivityResult>> checkConnectivity() async => links;
}

// "Don't download on metered networks" (pref download_on_wifi_only) is the one
// gate every Dart download path asks: manual and transcoded downloads
// (DownloadProvider queueing), Keep Synced (SyncRuleExecutor) and the
// background refill (VexBackgroundRefill).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    resetSharedPreferencesForTest();
    final old = ConnectivityPlatform.instance;
    addTearDown(() => ConnectivityPlatform.instance = old);
  });

  Future<bool> blocked(List<ConnectivityResult> links, {required bool metered, required bool on}) async {
    ConnectivityPlatform.instance = _Link(links);
    mockActiveNetworkMetered(metered);
    final settings = await SettingsService.getInstance();
    await settings.write(SettingsService.downloadOnWifiOnly, on);
    return DownloadManagerService.shouldBlockDownloadOnCellular();
  }

  test('a metered Wi-Fi (phone hotspot) blocks downloads when the setting is on', () async {
    expect(await blocked([ConnectivityResult.wifi], metered: true, on: true), isTrue);
  });

  test('a metered Wi-Fi is allowed when the setting is off', () async {
    expect(await blocked([ConnectivityResult.wifi], metered: true, on: false), isFalse);
  });

  test('an unmetered Wi-Fi or Ethernet is allowed with the setting on', () async {
    expect(await blocked([ConnectivityResult.wifi], metered: false, on: true), isFalse);
    expect(await blocked([ConnectivityResult.ethernet], metered: false, on: true), isFalse);
  });

  test('a metered Ethernet blocks with the setting on', () async {
    expect(await blocked([ConnectivityResult.ethernet], metered: true, on: true), isTrue);
  });

  test('mobile data still blocks with the setting on, whatever Android answers', () async {
    expect(await blocked([ConnectivityResult.mobile], metered: false, on: true), isTrue);
  });

  test('an unknown or empty link is not treated as metered (upstream behavior)', () async {
    expect(await blocked(const [], metered: true, on: true), isFalse);
    expect(await blocked([ConnectivityResult.none], metered: true, on: true), isFalse);
  });

  test('no platform answer keeps upstream behavior', () async {
    // No mock: MissingPluginException -> not metered.
    expect(await VexMeteredNetwork.activeNetworkMetered(), isFalse);
  });

  test('the toggle keeps upstream pref key, so an existing on-state carries over', () {
    expect(SettingsService.downloadOnWifiOnly.key, 'download_on_wifi_only');
  });
}
