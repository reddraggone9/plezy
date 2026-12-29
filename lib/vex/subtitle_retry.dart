// Vex fork: subtitles the server is still extracting are asked for again.
//
// A transcoded download gets its embedded text subtitles as separate files.
// Jellyfin first extracts them from the original, all of a file's tracks in
// one ffmpeg run that takes 4-9 minutes for an 80 GB film. Each request waits
// for that run and gives up after 40 s (MediaServerTimeouts connect +
// response), so every track failed in turn while the next video waited. The
// run goes on after the client gives up. So the first timeout ends the round,
// and the queue row upstream keeps for unsettled subtitles is retried shortly,
// not only when a server next connects.
//
// A part of download_manager_service.dart only to reach its private helpers.

part of '../services/download_manager_service.dart';

/// Pause between two rounds. No cap on the rounds: Jellyfin ends a stuck
/// extraction itself, and its error answer is not a timeout.
@visibleForTesting
Duration vexSubtitleRetryDelay = const Duration(minutes: 2);

final _vexSubtitleRetry = Expando<Timer>('vexSubtitleRetry');

extension VexSubtitleRetry on DownloadManagerService {
  /// Whether [error] means the server is still busy. If so, a retry is planned
  /// and the caller should not ask for the other tracks now.
  bool _vexRetrySubtitlesLater(Object error) {
    if (error is! MediaServerHttpException ||
        (error.type != MediaServerHttpErrorType.connectionTimeout &&
            error.type != MediaServerHttpErrorType.receiveTimeout)) {
      return false;
    }
    if (!_disposed && !(_vexSubtitleRetry[this]?.isActive ?? false)) {
      _vexSubtitleRetry[this] = Timer(vexSubtitleRetryDelay, () async {
        // A pass already running may have started before this row was pending.
        await _supplementaryRepairFuture;
        await repairPendingSupplementaryDownloads();
      });
    }
    return true;
  }

  /// One repair pass for the headless refill. Bounded, because opening the app
  /// waits for that engine; the request alone gets the server extracting, and
  /// whatever is missing stays pending for the next run.
  Future<void> vexRepairSubtitlesHeadless({Duration timeout = const Duration(seconds: 45)}) =>
      repairPendingSupplementaryDownloads().timeout(
        timeout,
        onTimeout: () => appLogger.i('Vex: subtitles still being extracted; left for the next run'),
      );

  /// Keep a subtitle refresh that got only part of the new set pending.
  Future<void> _vexKeepSubtitlesPending(String globalKey) async {
    final row = await _queueItemFor(globalKey);
    await _database.addToQueue(
      mediaGlobalKey: globalKey,
      priority: row?.priority ?? 0,
      downloadArtwork: row?.downloadArtwork ?? false,
    );
  }
}
