import 'package:drift/drift.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../database/app_database.dart';
import '../database/download_operations.dart';
import '../media/ids.dart';
import '../media/media_item.dart';
import '../media/media_kind.dart';
import '../media/media_server_client.dart';
import '../models/download_models.dart';
import '../providers/download_provider.dart';
import '../providers/offline_watch_provider.dart';
import '../services/settings_service.dart';
import '../services/watch_actions.dart';
import '../utils/app_logger.dart';

/// When this device first ran a version whose Downloads marks are per episode,
/// in ms since the epoch.
const _perEpisodeMarksSince = IntPref('vex_per_episode_marks_since');

/// Watched marks made on downloaded content.
///
/// Downloads shows a container's state from its downloaded items alone, but a
/// mark that names a show or season makes the server change every episode of
/// it. So a mark made there is queued per downloaded item, and sent at once
/// when the server is reachable.
abstract final class VexDownloadMarks {
  /// The completed downloads inside [item], or null when it isn't a container.
  static List<MediaItem>? _leaves(DownloadProvider downloads, MediaItem item) {
    bool sameServer(MediaItem leaf) => leaf.serverId == item.serverId;
    return switch (item.kind) {
      MediaKind.show => downloads.getDownloadedEpisodesForShow(item.globalKey),
      MediaKind.season => [
        for (final episode in downloads.downloadedEpisodes)
          if (sameServer(episode) && _seasonIdOf(episode) == item.id) episode,
      ],
      MediaKind.album => [
        for (final track in downloads.downloadedTracks)
          if (sameServer(track) && track.parentId == item.id) track,
      ],
      MediaKind.artist => [
        for (final track in downloads.downloadedTracks)
          if (sameServer(track) && track.grandparentId == item.id) track,
      ],
      _ => null,
    };
  }

  /// Mirrors the id [DownloadProvider.downloadedSeasons] gives a season whose
  /// episodes carry no season id.
  static String _seasonIdOf(MediaItem episode) {
    final id = episode.parentId;
    return id != null && id.isNotEmpty ? id : '${episode.grandparentId}#s${episode.parentIndex ?? 0}';
  }

  /// [item] with the watched counts of its downloaded items, so an open page
  /// or menu follows marks made on those.
  static MediaItem state(DownloadProvider downloads, MediaItem item) {
    final leaves = _leaves(downloads, item);
    if (leaves == null || leaves.isEmpty) return item;
    return item.copyWith(leafCount: leaves.length, viewedLeafCount: leaves.where((leaf) => leaf.isWatched).length);
  }

  /// Marks [item], or for a container its downloaded items that aren't in the
  /// wanted state yet.
  static Future<WatchMarkOutcome> mark(BuildContext context, MediaItem item, {required bool watched}) async {
    final serverId = serverIdOrNull(item.serverId);
    if (serverId == null) return WatchMarkOutcome.skipped;
    final offlineWatch = context.read<OfflineWatchProvider>();
    final leaves = _leaves(context.read<DownloadProvider>(), item);
    if (leaves != null && leaves.isEmpty) return WatchMarkOutcome.skipped;

    if (leaves == null) {
      await (watched
          ? offlineWatch.markAsWatched(serverId: serverId, itemId: item.id)
          : offlineWatch.markAsUnwatched(serverId: serverId, itemId: item.id));
    } else {
      for (final leaf in leaves) {
        if (leaf.isWatched == watched && !leaf.hasActiveProgress) continue;
        // The app's sweep after a watched event removes watched downloads in
        // one go, with one message.
        await (watched
            ? offlineWatch.markAsWatched(serverId: serverId, itemId: leaf.id, autoDelete: false)
            : offlineWatch.markAsUnwatched(serverId: serverId, itemId: leaf.id));
      }
    }
    return offlineWatch.sendQueuedMarks(serverId) ? WatchMarkOutcome.marked : WatchMarkOutcome.queuedOffline;
  }

  /// Repeats a sent mark in the offline copy of the item. Sending one fetches
  /// the item first, which puts its state from before the mark in that copy.
  static Future<void> cacheSentMark(MediaServerClient client, String itemId, {required bool isWatched}) async {
    try {
      await client.cache.applyWatchState(
        serverId: ServerId(client.cacheServerId),
        itemId: itemId,
        isWatched: isWatched,
      );
    } catch (e) {
      appLogger.w('Failed to keep the sent mark on $itemId for offline use', error: e);
    }
  }

  // Marks queued by versions before this one. They can name a show or season
  // and are sent at the first start after the update. Marks queued since are
  // sent as they are.

  /// Records the first run, and returns when it was (0 when unknown).
  static Future<int> perEpisodeSince() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    try {
      final settings = await SettingsService.getInstance();
      final since = settings.read(_perEpisodeMarksSince);
      if (since > 0) return since;
      await settings.write(_perEpisodeMarksSince, now);
      return now;
    } catch (e) {
      appLogger.w('Could not read when per-episode marks began', error: e);
      return 0;
    }
  }

  static bool _isOldMark(OfflineWatchProgressItem action, int since) =>
      action.createdAt < since && action.actionType != OfflineActionType.progress.id;

  /// Replaces [profileId]'s old marks on a container by one per download the
  /// profile has in it. A newer action on an episode wins.
  static Future<void> narrowOldMarks(AppDatabase db, String profileId, int since) async {
    final old = (await db.getPendingWatchActions(profileId: profileId)).where((a) => _isOldMark(a, since)).toList();
    if (old.isEmpty) return;
    final owned = await db.getDownloadOwnerKeysForProfile(profileId);
    final downloads = (await db.getAllDownloadedMetadata()).where((d) => owned.contains(d.globalKey)).toList();
    for (final action in old) {
      final inside = downloads
          .where(
            (d) =>
                d.serverId == action.serverId &&
                d.status == DownloadStatus.completed.index &&
                (d.parentRatingKey == action.ratingKey || d.grandparentRatingKey == action.ratingKey),
          )
          .toList();
      if (inside.isEmpty) continue;
      await db.transaction(() async {
        final table = db.offlineWatchProgress;
        for (final download in inside) {
          final sameItem = await (db.select(
            table,
          )..where((t) => t.profileId.equals(profileId) & t.globalKey.equals(download.globalKey))).get();
          if (sameItem.any((row) => row.updatedAt > action.updatedAt)) continue;
          for (final row in sameItem) {
            await (db.delete(table)..where((t) => t.id.equals(row.id))).go();
          }
          await db
              .into(table)
              .insert(
                OfflineWatchProgressCompanion.insert(
                  serverId: action.serverId,
                  profileId: Value(profileId),
                  clientScopeId: Value(action.clientScopeId),
                  ratingKey: download.ratingKey,
                  globalKey: download.globalKey,
                  actionType: action.actionType,
                  createdAt: action.createdAt,
                  updatedAt: action.updatedAt,
                ),
              );
        }
        await (db.delete(table)..where((t) => t.id.equals(action.id))).go();
      });
      appLogger.i('Old mark on ${action.globalKey} now covers its ${inside.length} downloads');
    }
  }

  /// Whether [action] is an old mark on a container that has no downloads left
  /// to narrow it to, so it must not be sent. Throws, which keeps it queued,
  /// when [item] could not be fetched and it can't be told.
  static Future<bool> mustDrop(AppDatabase db, OfflineWatchProgressItem action, MediaItem item, int since) async {
    if (!_isOldMark(action, since)) return false;
    if (item.kind == MediaKind.unknown && await db.getDownloadedMedia(action.globalKey) == null) {
      throw StateError('kind of ${action.globalKey} unknown');
    }
    return item.kind.usesLeafWatchCounts;
  }
}
