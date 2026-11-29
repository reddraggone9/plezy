import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/database/download_operations.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/models/download_models.dart';
import 'package:plezy/services/download_manager_service.dart';
import 'package:plezy/services/download_storage_service.dart';
import 'package:plezy/services/jellyfin_api_cache.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/settings_service.dart';

import '../test_helpers/download_fixtures.dart';
import '../test_helpers/io_fakes.dart';
import '../test_helpers/prefs.dart';
import 'fmp4_fixture.dart';

const _globalKey = 'srv:item-1';

/// A headless refill engine receives the completion of a transfer the previous
/// engine queued, and must record it before it tears down (AYN Thor 11-26..28:
/// every other pass lost it, the next re-downloaded the episode).
void main() {
  late Directory tempDir;
  late PathProviderPlatform previousPathProvider;
  late AppDatabase db;
  late DownloadManagerService manager;

  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    DownloadStorageService.resetForTesting();
    tempDir = await Directory.systemTemp.createTemp('vex_download_settle_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = FakePathProvider(tempDir);
    await DownloadStorageService.instance.initialize(await SettingsService.getInstance());
    db = AppDatabase.forTesting(NativeDatabase(File(p.join(tempDir.path, 'downloads.sqlite'))));
    PlexApiCache.initialize(db);
    JellyfinApiCache.initialize(db);
    await PlexApiCache.instance.put(ServerId('srv'), '/library/metadata/item-1', {
      'MediaContainer': {
        'Metadata': [
          {'ratingKey': 'item-1', 'type': 'movie', 'title': 'Movie', 'duration': 60000},
        ],
      },
    });
    await db.insertDownload(
      serverId: ServerId('srv'),
      ratingKey: 'item-1',
      globalKey: _globalKey,
      type: 'movie',
      status: DownloadStatus.downloading.index,
    );
    await db.updateBgTaskId(_globalKey, 'earlier-engine-task');
    await db.addToQueue(mediaGlobalKey: _globalKey, downloadSubtitles: false, downloadArtwork: false);
    manager = DownloadManagerService(
      database: db,
      storageService: DownloadStorageService.instance,
      clientResolver: (serverId, {clientScopeId}) => null,
      downloadsSupportedOverride: false,
    );
  });

  tearDown(() async {
    manager.dispose();
    await db.close();
    DownloadStorageService.resetForTesting();
    SettingsService.resetForTesting();
    PathProviderPlatform.instance = previousPathProvider;
    await tempDir.delete(recursive: true);
  });

  test('settling waits for a replayed completion to be recorded', () async {
    final task = DownloadTask(
      taskId: 'earlier-engine-task',
      url: 'https://example.test/Videos/item-1/stream.mp4',
      filename: 'video.mp4',
      directory: p.join(tempDir.path, 'media'),
      baseDirectory: BaseDirectory.root,
      metaData: _globalKey,
      allowPause: false,
    );
    final file = File(await task.filePath());
    await file.parent.create(recursive: true);
    await file.writeAsBytes(fragmentedMp4(fragments: 30));

    // The downloader hands the stored completion over without waiting.
    manager.vexDebugDeliverTaskStatus(TaskStatusUpdate(task, TaskStatus.complete));
    expect(manager.vexPendingStatusWork, 1);
    expect((await db.getDownloadedMedia(_globalKey))?.status, DownloadStatus.downloading.index);

    await manager.vexSettle();

    expect(manager.vexPendingStatusWork, 0);
    final row = await db.getDownloadedMedia(_globalKey);
    expect(row?.status, DownloadStatus.completed.index);
    expect(row?.videoFilePath, isNotNull);
    expect(file.existsSync(), isTrue);
  });

  test('settling with nothing pending returns at once', () async {
    await manager.vexSettle(timeout: const Duration(seconds: 2));
    expect(manager.vexPendingStatusWork, 0);
  });
}
