import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/database/download_operations.dart';
import 'package:plezy/media/download_resolution.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/media/media_server_client.dart';
import 'package:plezy/models/download_models.dart';
import 'package:plezy/services/download_manager_service.dart';
import 'package:plezy/services/download_storage_service.dart';
import 'package:plezy/services/jellyfin_api_cache.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/utils/media_server_http_client.dart';

import '../test_helpers/download_fixtures.dart';
import '../test_helpers/io_fakes.dart';
import '../test_helpers/media_items.dart';
import '../test_helpers/prefs.dart';

const _scope = 'srv/user1';
const _key = 'srv:item-1';

/// Answers like Jellyfin 12: [external] files at once; every other track only
/// after one extraction that the first request starts and nobody can cancel.
class _ExtractingServer {
  _ExtractingServer(this._server) {
    _server.listen((request) async {
      final track = int.parse(request.uri.pathSegments.last);
      requests.add(track);
      if (track == broken) {
        request.response.statusCode = 500;
      } else {
        if (!external.contains(track)) {
          final extraction = _extraction ??= extractionTime == null
              ? Completer<void>().future
              : Future.delayed(extractionTime!);
          await extraction;
        }
        request.response.write('sub-$track');
      }
      try {
        await request.response.close();
      } catch (_) {
        // The client gave up.
      }
    });
  }

  static Future<_ExtractingServer> start() async =>
      _ExtractingServer(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  final requests = <int>[];
  Set<int> external = {};
  int? broken;

  /// Null: never done.
  Duration? extractionTime = const Duration(milliseconds: 900);
  Future<void>? _extraction;

  void finishExtraction() => _extraction = Future.value();
  String url(int track) => 'http://127.0.0.1:${_server.port}/subtitles/$track';
  Future<void> stop() => _server.close(force: true);
}

class _Client implements MediaServerClient, ScopedMediaServerClient {
  _Client(this.server, this.tracks);
  final _ExtractingServer server;
  List<int> tracks;

  @override
  ServerId get serverId => ServerId('srv');
  @override
  String get scopedServerId => _scope;
  @override
  String? get serverName => 'Server';
  @override
  MediaBackend get backend => MediaBackend.jellyfin;

  Map<String, dynamic> get _item => {
    'Id': 'item-1',
    'Type': 'Movie',
    'Name': 'Movie',
    'MediaSources': [
      {
        'Id': 'item-1',
        'MediaStreams': [
          for (final track in tracks)
            {'Index': track, 'Type': 'Subtitle', 'Codec': 'subrip', 'IsExternal': server.external.contains(track)},
        ],
      },
    ],
  };

  @override
  Future<MediaItem?> fetchItem(String id) async {
    await JellyfinApiCache.instance.put(ServerId(_scope), '/Users/user1/Items/item-1', _item);
    return testMediaItem(id: 'item-1', backend: MediaBackend.jellyfin, kind: MediaKind.movie, title: 'Movie');
  }

  @override
  Future<DownloadResolution> resolveDownload(MediaItem item, {int mediaIndex = 0, String? mediaSourceId}) async =>
      DownloadResolution(
        videoUrl: 'https://example.test/video',
        externalSubtitles: [for (final t in tracks) DownloadSubtitleSpec(id: t, url: server.url(t), codec: 'srt')],
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory temp;
  late PathProviderPlatform previousPaths;
  late AppDatabase db;
  late SettingsService settings;
  late _ExtractingServer server;
  late _Client client;
  late DownloadManagerService manager;
  final managers = <DownloadManagerService>[];
  final retryDelay = vexSubtitleRetryDelay;

  // As in the app, but a request gives up after 200 ms instead of 40 s.
  DownloadManagerService newManager() {
    final created = DownloadManagerService(
      database: db,
      storageService: DownloadStorageService.instance,
      clientResolver: (serverId, {clientScopeId}) => client,
      http: MediaServerHttpClient(
        connectTimeout: const Duration(milliseconds: 100),
        responseTimeout: const Duration(milliseconds: 100),
      ),
      downloadsSupportedOverride: false,
    );
    managers.add(created);
    return created;
  }

  setUp(() async {
    resetSharedPreferencesForTest();
    HttpOverrides.global = null; // the test binding answers every request with 400
    SettingsService.resetForTesting();
    DownloadStorageService.resetForTesting();
    temp = await Directory.systemTemp.createTemp('vex_subtitle_retry_test_');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = FakePathProvider(temp);
    settings = await SettingsService.getInstance();
    await DownloadStorageService.instance.initialize(settings);
    db = AppDatabase.forTesting(NativeDatabase.memory());
    PlexApiCache.initialize(db);
    JellyfinApiCache.initialize(db);
    await db
        .into(db.connections)
        .insert(
          ConnectionsCompanion.insert(
            id: _scope,
            kind: 'jellyfin',
            displayName: 'Server',
            configJson: jsonEncode({
              'baseUrl': 'http://example.lan',
              'serverName': 'Server',
              'serverMachineId': 'srv',
              'userId': 'user1',
              'userName': 'someone',
              'accessToken': 'token',
              'deviceId': 'device',
            }),
            createdAt: 0,
          ),
        );
    server = await _ExtractingServer.start();
    client = _Client(server, [2, 3, 5]);
    vexSubtitleRetryDelay = const Duration(milliseconds: 100);
    await db.insertDownload(
      serverId: ServerId('srv'),
      clientScopeId: _scope,
      ratingKey: 'item-1',
      globalKey: _key,
      type: 'movie',
      status: DownloadStatus.downloading.index,
    );
    await db.updateBgTaskId(_key, 'task');
    await db.addToQueue(mediaGlobalKey: _key, downloadArtwork: false);
    await client.fetchItem('item-1');
    manager = newManager();
  });

  tearDown(() async {
    vexSubtitleRetryDelay = retryDelay;
    for (final m in managers) {
      m.dispose();
    }
    managers.clear();
    // A repair that was still waiting gives up on its own before the database goes.
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await server.stop();
    await db.close();
    DownloadStorageService.resetForTesting();
    SettingsService.resetForTesting();
    PathProviderPlatform.instance = previousPaths;
    await temp.delete(recursive: true);
  });

  /// The video itself has arrived.
  Future<void> complete() => manager.debugHandleTaskStatus(
    TaskStatusUpdate(
      DownloadTask(
        taskId: 'task',
        url: 'https://example.test/video.mp4',
        filename: 'video.mp4',
        directory: 'downloads/srv/item-1',
        baseDirectory: BaseDirectory.applicationDocuments,
        metaData: _key,
      ),
      TaskStatus.complete,
    ),
  );

  Future<List<String>> files() async {
    final storage = DownloadStorageService.instance;
    final video = (await db.getDownloadedMedia(_key))!.videoFilePath!;
    final dir = Directory(storage.sidecarSubtitlesDirectoryPath(await storage.ensureAbsolutePath(video)));
    if (!dir.existsSync()) return [];
    return [for (final f in dir.listSync().whereType<File>()) p.basename(f.path)]..sort();
  }

  Future<bool> pending() async => (await db.getPendingSupplementaryQueueItems()).any((r) => r.downloadSubtitles);

  Future<void> settled() async {
    final limit = DateTime.now().add(const Duration(seconds: 10));
    while (await pending()) {
      if (DateTime.now().isAfter(limit)) fail('subtitles still pending; requests ${server.requests}');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  test('subtitles the server is still extracting arrive without a reconnect or restart', () async {
    await complete();
    expect((await db.getDownloadedMedia(_key))!.status, DownloadStatus.completed.index);
    expect(await files(), isEmpty);
    expect(await pending(), isTrue);

    await settled();
    expect(await files(), ['2.srt', '3.srt', '5.srt']);
  });

  test('a finished video waits for one timeout, not one per track', () async {
    server.extractionTime = null;
    vexSubtitleRetryDelay = const Duration(minutes: 1);
    await complete();
    expect(server.requests, [2]);
  });

  test('a track the server refuses does not keep the others back', () async {
    server.broken = 2;
    server.extractionTime = Duration.zero;
    vexSubtitleRetryDelay = const Duration(minutes: 1);
    await complete();
    expect(server.requests, [2, 3, 5]);
    expect(await files(), ['3.srt', '5.srt']);
    expect(await pending(), isTrue);
  });

  test('the app being killed meanwhile only delays them to the next headless run', () async {
    server.extractionTime = null;
    vexSubtitleRetryDelay = const Duration(minutes: 1);
    await complete();
    manager.dispose();

    // Still extracting: the run ends in time and leaves the row alone.
    manager = newManager();
    await manager.vexRepairSubtitlesHeadless(timeout: const Duration(milliseconds: 50));
    expect(await pending(), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    manager.dispose();

    server.finishExtraction();
    manager = newManager();
    await manager.vexRepairSubtitlesHeadless();
    expect(await files(), ['2.srt', '3.srt', '5.srt']);
    expect(await pending(), isFalse);
  });

  test('a refresh that got only the external subtitle still brings the embedded ones', () async {
    server.extractionTime = Duration.zero;
    await complete();
    expect(await files(), ['2.srt', '3.srt', '5.srt']);
    expect(await pending(), isFalse);

    // Bazarr adds a file: Jellyfin renumbers, and has to extract again.
    server
      ..external = {0}
      ..extractionTime = const Duration(milliseconds: 900)
      .._extraction = null;
    client.tracks = [0, 3, 4, 6];
    await manager.vexRefreshDownloadedSubtitles(settings, force: true);
    expect(await files(), ['0.srt']);
    expect(await pending(), isTrue);

    await settled();
    expect(await files(), ['0.srt', '3.srt', '4.srt', '6.srt']);
  });
}
