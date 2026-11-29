// Vex fork: let a headless refill finish what the downloader told it.
//
// The background refill's engine lives for seconds; the transfers it queues
// outlive it, so their completions are stored natively and handed to the
// next engine that starts. That engine's pass usually has nothing to queue
// and tears down at once, closing the database while the replayed completion
// is still being recorded. The completion is lost (the downloader only hands
// it over once), the row stays "downloading" without a file, and the pass
// after that re-queues it as an orphan and deletes the finished file: one
// full re-download every other pass (AYN Thor, 11-26 to 11-28). The headless
// teardown waits for that work here.
//
// A part of download_manager_service.dart only to reach its private state.

part of '../services/download_manager_service.dart';

final _vexStatusWork = Expando<Set<Future<void>>>('vexStatusWork');

extension VexDownloadSettle on DownloadManagerService {
  /// Track the handling of one downloader status update for [vexSettle].
  Future<void> _vexTrackStatus(Future<void> work) {
    final pending = _vexStatusWork[this] ??= <Future<void>>{};
    pending.add(work);
    return work.whenComplete(() => pending.remove(work));
  }

  /// Downloader status updates still being handled.
  @visibleForTesting
  int get vexPendingStatusWork => _vexStatusWork[this]?.length ?? 0;

  /// Deliver [update] the way the downloader's callback does (not awaited).
  @visibleForTesting
  void vexDebugDeliverTaskStatus(TaskStatusUpdate update) => _onTaskStatusChanged(update);

  /// Wait until recovery, every downloader status update received so far
  /// (including completions replayed from an earlier engine) and the queue
  /// drains they start have finished. Bounded by [timeout], so a stuck
  /// request cannot hold the background worker past its own limit.
  Future<void> vexSettle({Duration timeout = const Duration(minutes: 4)}) async {
    Future<void> settle() async {
      try {
        await recoveryFuture;
      } catch (_) {
        // Not started (no recovery in this engine) or already reported.
      }
      while (true) {
        final pending = List.of(_vexStatusWork[this] ?? const <Future<void>>{});
        if (pending.isNotEmpty) await Future.wait(pending);
        await waitForQueueHandoff();
        if ((_vexStatusWork[this]?.isEmpty ?? true) && !_isProcessingQueue) return;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }

    await settle().timeout(
      timeout,
      onTimeout: () => appLogger.w('Vex: download work still running after ${timeout.inSeconds}s; stopping anyway'),
    );
  }
}
