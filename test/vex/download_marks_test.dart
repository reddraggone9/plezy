import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/database/download_operations.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/models/download_models.dart';
import 'package:plezy/navigation/profile_navigation_scope.dart';
import 'package:plezy/profiles/active_profile_provider.dart';
import 'package:plezy/providers/download_provider.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/providers/offline_mode_provider.dart';
import 'package:plezy/providers/offline_watch_provider.dart';
import 'package:plezy/providers/watch_state_store.dart';
import 'package:plezy/screens/media_detail_screen.dart';
import 'package:plezy/services/download_manager_service.dart';
import 'package:plezy/services/download_storage_service.dart';
import 'package:plezy/services/jellyfin_api_cache.dart';
import 'package:plezy/services/jellyfin_client.dart';
import 'package:plezy/services/multi_server_manager.dart';
import 'package:plezy/services/offline_watch_sync_service.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/theme/mono_theme.dart';
import 'package:plezy/utils/downloads_folder_actions.dart';
import 'package:plezy/widgets/media_context_menu.dart';
import 'package:provider/provider.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/download_fixtures.dart';
import '../test_helpers/media_items.dart';
import '../test_helpers/multi_server_fixtures.dart';
import '../test_helpers/prefs.dart';

const _serverId = 'jf';
final _scope = '$_serverId/user-1';

class _Mode extends ChangeNotifier implements OfflineModeProvider {
  bool offline = false;
  @override
  bool get isOffline => offline;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Profiles extends ChangeNotifier implements ActiveProfileProvider {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Two seasons of five episodes and a film. A mark on the show or a season
/// changes everything in it, as Jellyfin does.
class _Server {
  final played = <String>{};
  final marks = <String>[];

  static const seasons = {
    's1': ['e1', 'e2', 'e3', 'e4', 'e5'],
    's2': ['e6', 'e7', 'e8', 'e9', 'e10'],
  };
  static final all = {...seasons['s1']!, ...seasons['s2']!};

  Map<String, Object?> _item(String id) {
    final season = seasons.entries.where((s) => s.value.contains(id)).map((s) => s.key).firstOrNull;
    return {
      'Id': id,
      'Name': id,
      'Type': id == 'show'
          ? 'Series'
          : seasons.containsKey(id)
          ? 'Season'
          : season != null
          ? 'Episode'
          : 'Movie',
      if (season != null) ...{'SeasonId': season, 'SeriesId': 'show'},
      if (seasons.containsKey(id)) 'SeriesId': 'show',
      'UserData': {'Played': played.contains(id), 'PlayCount': played.contains(id) ? 1 : 0},
    };
  }

  Future<http.Response> handle(http.Request request) async {
    final path = request.url.pathSegments;
    if (path.first == 'UserPlayedItems') {
      final id = path.last;
      marks.add('${request.method == 'POST' ? '+' : '-'}$id');
      final hit = id == 'show' ? all : seasons[id]?.toSet() ?? {id};
      request.method == 'POST' ? played.addAll(hit) : played.removeAll(hit);
      return http.Response('{}', 200, headers: {'content-type': 'application/json'});
    }
    if (request.method == 'GET' && path.length == 4 && path[2] == 'Items') {
      return http.Response(jsonEncode(_item(path.last)), 200, headers: {'content-type': 'application/json'});
    }
    return http.Response('{}', 404);
  }
}

MediaItem _episode(String id, {bool watched = false}) {
  final season = _Server.seasons.entries.firstWhere((s) => s.value.contains(id)).key;
  return testMediaItem(
    id: id,
    backend: MediaBackend.jellyfin,
    kind: MediaKind.episode,
    title: id,
    index: int.parse(id.substring(1)),
    parentId: season,
    parentIndex: int.parse(season.substring(1)),
    parentTitle: 'Season ${season.substring(1)}',
    grandparentId: 'show',
    grandparentTitle: 'Show',
    serverId: _serverId,
    viewCount: watched ? 1 : 0,
  );
}

MediaItem _movie() => testMediaItem(
  id: 'film',
  backend: MediaBackend.jellyfin,
  kind: MediaKind.movie,
  title: 'Film',
  serverId: _serverId,
  viewCount: 0,
);

class _App {
  _App(this.tester);

  final WidgetTester tester;
  final server = _Server();
  final mode = _Mode();
  final navigator = GlobalKey<NavigatorState>();
  late final AppDatabase db;
  late final MultiServerManager manager;
  late final MultiServerProvider servers;
  late final JellyfinClient client;
  late final DownloadManagerService downloadManager;
  late final DownloadProvider downloads;
  late final OfflineWatchSyncService sync;
  late final OfflineWatchProvider offlineWatch;
  late final WatchStateStore store;

  Future<void> start(List<MediaItem> downloaded, {required bool online}) async {
    server.played.addAll([
      for (final item in downloaded)
        if (item.isWatched) item.id,
    ]);
    // Built outside the fake-async zone, so database work isn't bound to it.
    await tester.runAsync(() async {
      await SettingsService.getInstance();
      db = AppDatabase.forTesting(NativeDatabase.memory());
      PlexApiCache.initialize(db);
      JellyfinApiCache.initialize(db);
      client = JellyfinClient.forTesting(
        connection: testJellyfinConnection(machineId: _serverId),
        httpClient: MockClient(server.handle),
      );
      manager = MultiServerManager();
      servers = testMultiServerProvider(manager);
      sync = OfflineWatchSyncService(database: db, serverManager: manager);
      downloadManager = DownloadManagerService(
        database: db,
        storageService: DownloadStorageService.instance,
        clientResolver: (serverId, {clientScopeId}) => client,
      )..recoveryFuture = Future<void>.value();
      downloads = DownloadProvider.forTesting(downloadManager: downloadManager, database: db);
      offlineWatch = OfflineWatchProvider(syncService: sync, downloadProvider: downloads);
      store = WatchStateStore();
      await downloads.ensureInitialized();
      setOnline(online);
      sync.setActiveProfileId('p1', availableProfileCount: 1);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    sync.startConnectivityMonitoring(mode);
    seed(downloaded);
    addTearDown(() async {
      offlineWatch.dispose();
      downloads.dispose();
      downloadManager.dispose();
      store.dispose();
      sync.dispose();
      servers.dispose();
      manager.dispose();
      client.close();
      await db.close();
    });
    await tester.pumpWidget(
      TranslationProvider(
        child: MultiProvider(
          providers: [
            ChangeNotifierProvider<MultiServerProvider>.value(value: servers),
            ChangeNotifierProvider<DownloadProvider>.value(value: downloads),
            ChangeNotifierProvider<OfflineModeProvider>.value(value: mode),
            ChangeNotifierProvider<ActiveProfileProvider>(create: (_) => _Profiles()),
            ChangeNotifierProvider<OfflineWatchSyncService>.value(value: sync),
            ChangeNotifierProvider<OfflineWatchProvider>.value(value: offlineWatch),
            ChangeNotifierProvider<WatchStateStore>.value(value: store),
          ],
          child: MaterialApp(
            navigatorKey: navigator,
            theme: monoTheme(MonoPalette.dark),
            builder: (context, child) => ProfileNavigationScope(
              navigatorKey: navigator,
              routeObserver: RouteObserver<PageRoute<dynamic>>(),
              mainScaffoldMessengerKey: GlobalKey<ScaffoldMessengerState>(),
              child: child!,
            ),
            home: const Scaffold(body: SizedBox()),
          ),
        ),
      ),
    );
  }

  void seed(List<MediaItem> items) => downloads.debugSeedState(
    ownedDownloadKeys: {for (final item in items) item.globalKey},
    metadata: {for (final item in items) item.globalKey: item},
    downloads: {
      for (final item in items)
        item.globalKey: DownloadProgress(globalKey: item.globalKey, status: DownloadStatus.completed),
    },
  );

  void setOnline(bool online) {
    manager.debugRegisterJellyfinClientForTesting(client, online: online);
    mode.offline = !online;
    mode.notifyListeners();
  }

  Future<void> settle() async {
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  Future<void> open(MediaItem item) async {
    navigator.currentState!.push(mediaDetailRoute(metadata: item, isOffline: true)).ignore();
    await tester.pump();
    await settle();
  }

  /// The button on the page: a check mark, or a crossed one when watched.
  Future<void> tapMark({required bool watched}) async {
    final button = find.byTooltip(watched ? t.tooltips.markAsWatched : t.tooltips.markAsUnwatched);
    expect(button, findsOneWidget);
    await tester.tap(button);
    await settle();
  }

  Future<void> markFromMenu(String id, {required bool watched}) async {
    final menu = find.byWidgetPredicate((w) => w is MediaContextMenu && (w.item as MediaItem).id == id);
    tester.state<MediaContextMenuState>(menu).showContextMenu(tester.element(menu), position: const Offset(50, 50));
    await settle();
    await tester.tap(find.text(watched ? t.mediaMenu.markAsWatched : t.mediaMenu.markAsUnwatched));
    await settle();
  }

  Future<List<String>> queued() async => (await tester.runAsync(
    () async => [for (final a in await db.getPendingWatchActions(profileId: 'p1')) '${a.actionType} ${a.ratingKey}'],
  ))!..sort();

  /// Whether the copy kept for offline use says [id] is watched.
  Future<bool?> cachedPlayed(String id) => tester.runAsync<bool?>(() async {
    final row = await client.cache.get(ServerId(_scope), '/Users/user-1/Items/$id');
    return (row?['UserData'] as Map?)?['Played'] as bool?;
  });

  MediaItem get show => downloads.downloadedShows.single;
  MediaItem season(String id) => downloads.downloadedSeasons.firstWhere((s) => s.id == id);
}

void main() {
  setUp(resetSharedPreferencesForTest);
  setUpAll(() => LocaleSettings.setLocaleSync(AppLocale.en));

  Future<_App> start(WidgetTester tester, List<MediaItem> downloaded, {bool online = true}) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final app = _App(tester);
    await app.start(downloaded, online: online);
    return app;
  }

  List<MediaItem> some({required bool watched}) => [
    for (final id in ['e1', 'e2', 'e6']) _episode(id, watched: watched),
  ];

  for (final watched in [true, false]) {
    final word = watched ? 'watched' : 'unwatched';
    final sign = watched ? '+' : '-';

    testWidgets('show, $word, server reachable: only downloads, at once', (tester) async {
      final app = await start(tester, some(watched: !watched));
      app.server.played.add('e9');
      await app.open(app.show);
      await app.tapMark(watched: watched);

      expect(app.server.marks, unorderedEquals(['${sign}e1', '${sign}e2', '${sign}e6']));
      expect(app.server.played, watched ? {'e1', 'e2', 'e6', 'e9'} : {'e9'});
      expect(await app.queued(), isEmpty);
      // The copy kept for offline use agrees, or a restart without the server
      // would show the state from before the mark.
      for (final id in ['e1', 'e2', 'e6']) {
        expect(await app.cachedPlayed(id), watched, reason: id);
      }
      // The open page follows, so a second tap takes it back.
      app.server.marks.clear();
      await app.tapMark(watched: !watched);
      expect(app.server.marks, hasLength(3));
      expect(app.server.played, watched ? {'e9'} : {'e1', 'e2', 'e6', 'e9'});
    });

    testWidgets('season, $word, server reachable: only its downloads', (tester) async {
      final app = await start(tester, some(watched: !watched));
      await app.open(app.season('s1'));
      await app.tapMark(watched: watched);
      expect(app.server.marks, unorderedEquals(['${sign}e1', '${sign}e2']));
    });

    testWidgets('show, $word, offline: queued per episode, sent on reconnect', (tester) async {
      final app = await start(tester, some(watched: !watched), online: false);
      app.server.played.add('e9');
      await app.open(app.show);
      await app.tapMark(watched: watched);
      expect(app.server.marks, isEmpty);
      expect(await app.queued(), ['$word e1', '$word e2', '$word e6']);

      app.setOnline(true);
      await app.settle();
      expect(app.server.marks, unorderedEquals(['${sign}e1', '${sign}e2', '${sign}e6']));
      expect(app.server.played, watched ? {'e1', 'e2', 'e6', 'e9'} : {'e9'});
      expect(await app.queued(), isEmpty);
    });
  }

  testWidgets('season, offline then reconnect: only its downloads', (tester) async {
    final app = await start(tester, some(watched: true), online: false);
    await app.open(app.season('s1'));
    await app.tapMark(watched: false);
    app.setOnline(true);
    await app.settle();
    expect(app.server.marks, unorderedEquals(['-e1', '-e2']));
  });

  testWidgets('a partly watched show only sends the episodes that change', (tester) async {
    final app = await start(tester, [_episode('e1', watched: true), _episode('e2')]);
    await app.open(app.show);
    await app.tapMark(watched: true);
    expect(app.server.marks, ['+e2']);
  });

  testWidgets('marks queued while a run is sending are sent after it', (tester) async {
    final app = await start(tester, some(watched: true));
    await app.open(app.show);
    await tester.tap(find.byTooltip(t.tooltips.markAsUnwatched));
    for (var i = 0; i < 40 && find.byTooltip(t.tooltips.markAsWatched).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
      await tester.pump();
    }
    await app.tapMark(watched: true);
    await app.settle();
    expect(app.server.played, {'e1', 'e2', 'e6'});
    expect(await app.queued(), isEmpty);
  });

  for (final online in [true, false]) {
    testWidgets('an episode and a film mark themselves, online: $online', (tester) async {
      final app = await start(tester, [...some(watched: false), _movie()], online: online);
      for (final item in [_episode('e2'), _movie()]) {
        await app.open(item);
        await app.tapMark(watched: true);
        app.navigator.currentState!.pop();
        await app.settle();
      }
      if (!online) {
        expect(await app.queued(), ['watched e2', 'watched film']);
        app.setOnline(true);
        await app.settle();
      }
      expect(app.server.marks, ['+e2', '+film']);
    });

    testWidgets('the menu of a show card in Downloads covers only downloads, online: $online', (tester) async {
      final app = await start(tester, some(watched: true), online: online);
      final show = app.show;
      app.navigator.currentState!
          .push(
            MaterialPageRoute<void>(
              builder: (_) => Scaffold(
                body: MediaContextMenu(item: show, isOffline: true, child: const Text('card')),
              ),
            ),
          )
          .ignore();
      await app.settle();
      await app.markFromMenu(show.id, watched: false);
      // Still the item the card was built with: the menu follows the marks.
      if (online) await app.markFromMenu(show.id, watched: true);
      app.setOnline(true);
      await app.settle();
      expect(
        app.server.marks,
        unorderedEquals([
          for (final sign in ['-', if (online) '+'])
            for (final id in ['e1', 'e2', 'e6']) '$sign$id',
        ]),
      );
    });

    testWidgets('the menu of a season on a show page covers only downloads, online: $online', (tester) async {
      final app = await start(tester, some(watched: true), online: online);
      await app.open(app.show);
      await app.markFromMenu('s1', watched: false);
      app.setOnline(true);
      await app.settle();
      expect(app.server.marks, unorderedEquals(['-e1', '-e2']));
    });
  }

  testWidgets('a collection folder covers only the downloads of its shows', (tester) async {
    final app = await start(tester, [...some(watched: false), _movie()]);
    app.downloads.debugSeedState(
      collections: [
        (
          collection: testMediaItem(id: 'folder', kind: MediaKind.collection, title: 'Folder', serverId: _serverId),
          memberIds: ['show', 'film'],
        ),
      ],
    );
    final folder = app.downloads.groupDownloadsByCollection([
      ...app.downloads.downloadedShows,
      ...app.downloads.downloadedMovies,
    ]).single;
    await tester.runAsync(() => setDownloadsFolderWatched(app.navigator.currentContext!, folder, watched: true));
    await app.settle();
    expect(app.server.marks, unorderedEquals(['+e1', '+e2', '+e6', '+film']));
  });

  group('marks queued by an older version', () {
    Future<void> queueOld(_App app, String id, {String type = 'unwatched'}) async {
      final old = DateTime.now().millisecondsSinceEpoch - 60000;
      await app.db
          .into(app.db.offlineWatchProgress)
          .insert(
            OfflineWatchProgressCompanion.insert(
              serverId: _serverId,
              profileId: const Value('p1'),
              clientScopeId: Value(_scope),
              ratingKey: id,
              globalKey: '$_serverId:$id',
              actionType: type,
              createdAt: old,
              updatedAt: old,
            ),
          );
    }

    Future<void> download(_App app, String id) async {
      final episode = _episode(id);
      await app.db.insertDownload(
        serverId: ServerId(_serverId),
        ratingKey: id,
        globalKey: episode.globalKey,
        type: 'episode',
        parentRatingKey: episode.parentId,
        grandparentRatingKey: 'show',
        status: DownloadStatus.completed.index,
      );
      await app.db.addDownloadOwner(profileId: 'p1', globalKey: episode.globalKey);
    }

    testWidgets('on a show are narrowed to its downloads, newer episode marks win', (tester) async {
      final app = await start(tester, const []);
      app.server.played.addAll(_Server.all);
      await tester.runAsync(() async {
        for (final id in ['e1', 'e2', 'e6']) {
          await download(app, id);
        }
        await queueOld(app, 'show');
        await app.sync.queueMarkWatched(serverId: ServerId(_serverId), itemId: 'e2');
        await app.sync.syncPendingItems();
      });
      expect(app.server.marks, unorderedEquals(['-e1', '-e6', '+e2']));
      expect(app.server.played, _Server.all.difference({'e1', 'e6'}));
      expect(await app.queued(), isEmpty);
    });

    testWidgets('on a show without downloads are dropped, on a film sent', (tester) async {
      final app = await start(tester, const []);
      app.server.played.addAll({..._Server.all, 'film'});
      await tester.runAsync(() async {
        await queueOld(app, 'show');
        await queueOld(app, 'film');
        await app.sync.syncPendingItems();
      });
      expect(app.server.marks, ['-film']);
      expect(await app.queued(), isEmpty);
    });
  });

  testWidgets('a show marked elsewhere while offline is still sent whole', (tester) async {
    final app = await start(tester, const []);
    await tester.runAsync(() async {
      await app.sync.queueMarkWatched(serverId: ServerId(_serverId), itemId: 'show');
      await app.sync.syncPendingItems();
    });
    expect(app.server.marks, ['+show']);
  });
}
