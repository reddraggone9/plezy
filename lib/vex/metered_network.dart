// Vex fork: upstream's "Download on Wi-Fi only" becomes "Don't download on
// metered networks" (Lee 11-29). Same pref key (`download_on_wifi_only`), so
// an install that had it on keeps it on. Upstream only blocks a cellular-only
// link; a phone hotspot is Wi-Fi that Android marks metered, so it slipped
// through. The native downloader (background_downloader vex/foreground)
// requires NOT_METERED for the same setting.
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/services.dart';

import '../utils/connectivity_link_type.dart';

abstract final class VexMeteredNetwork {
  // Attached to every engine by RefillBridge.attach (UI and headless).
  static const _channel = MethodChannel('com.plezy.vex/refill');

  // English only, to keep the fork off upstream's i18n files.
  static const settingTitle = "Don't download on metered networks";
  static const settingSubtitle =
      "Wait for a network that isn't metered. Mobile data and phone hotspots are metered, "
      'and Android lets you mark any Wi-Fi as metered.';
  static const blockedMessage =
      'Downloads are off on metered networks such as mobile data or a phone hotspot. '
      'Use an unmetered Wi-Fi or change the setting.';

  /// Whether [connectivity] is a metered link: cellular only, or a Wi-Fi or
  /// Ethernet link Android reports as metered. An empty or unknown snapshot
  /// stays "not known to be metered", as upstream treats it.
  static Future<bool> isMetered(List<ConnectivityResult> connectivity) async {
    if (connectivity.isCellularOnly) return true;
    if (!connectivity.hasWifiOrEthernet) return false;
    return activeNetworkMetered();
  }

  /// Android's ConnectivityManager.isActiveNetworkMetered. False where the
  /// platform does not answer (not Android), which keeps upstream's behavior.
  static Future<bool> activeNetworkMetered() async {
    try {
      return await _channel.invokeMethod<bool>('isActiveNetworkMetered') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
