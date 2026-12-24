import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_tv/data/local_store.dart';
import 'package:my_tv/data/models.dart';
import 'package:my_tv/data/repository.dart';
import 'package:my_tv/data/update_service.dart';
import 'package:my_tv/main.dart';
import 'package:my_tv/state/app_state.dart';
import 'package:my_tv/ui/browse_page.dart';
import 'package:my_tv/ui/movie_page.dart';
import 'package:my_tv/ui/series_page.dart';
import 'package:my_tv/ui/widgets/common.dart';
import 'package:provider/provider.dart';

/// Following a series: an episode has to lead back to its series, and on to
/// the next episode, wherever it was opened from.
void main() {
  late Directory temp;
  late LocalStore store;
  late AppState state;

  /// As 1.13.0 saved it: a real title, and no note of its series.
  const legacyEpisode = MediaItem(
    id: 'xt:episode:900',
    name: '01. AR-SUBS: Some Heroes (2022) (GB) - S01E01 - Episode 1',
    url: 'http://old-host/series/u/p/900.mkv',
    kind: MediaKind.episode,
    group: 'Season 1',
  );
  const seriesId = 'xt:series:42';

  final panel = MockClient((request) async {
    final body = switch (request.url.queryParameters['action']) {
      null => {
        'user_info': {'auth': 1, 'username': 'u', 'status': 'Active'},
      },
      'get_live_streams' => [
        {'stream_id': 1, 'name': 'Channel'},
      ],
      'get_vod_streams' => [
        {'stream_id': 9, 'name': 'A Film', 'container_extension': 'mkv'},
      ],
      'get_series' => [
        {'series_id': 42, 'name': 'AR-SUBS: Some Heroes (2022) (GB)'},
        {'series_id': 43, 'name': 'Another Show'},
      ],
      'get_series_info' => {
        'info': {'plot': 'They are heroic.', 'genre': 'War', 'rating': '7.9'},
        'episodes': {
          '1': [
            {'id': '900', 'episode_num': 1, 'title': 'One'},
            {'id': '901', 'episode_num': 2, 'title': 'Two'},
          ],
          '2': [
            {'id': '910', 'episode_num': 1, 'title': 'Three'},
          ],
        },
      },
      'get_vod_info' => {
        'info': {
          'plot': 'A film about a film.',
          'cast': 'Someone, Someone Else',
          'releasedate': '1978-12-08',
          'rating': 8.1,
          'duration_secs': 10980,
        },
      },
      _ => const [],
    };
    return http.Response(
      jsonEncode(body),
      200,
      headers: {'content-type': 'application/json'},
    );
  });

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('my_tv_series');
    store = await LocalStore.openIn(temp);
    await store.writeSources(const [
      PlaylistSource(
        id: 'p',
        name: 'P',
        kind: SourceKind.xtream,
        host: 'http://panel.test',
        username: 'u',
        password: 'p',
      ),
    ]);
    await store.writeFavorites(const [legacyEpisode]);
    await store.writeRecents(const [legacyEpisode]);
    state = AppState(
      store,
      Repository(store, client: panel),
      updates: UpdateService(
        client: MockClient((_) async => http.Response('{}', 404)),
      ),
    );
    await state.bootstrap();
    await store.flush();
  });

  tearDown(() async {
    await store.flush();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<MediaItem> episode(String id) async => (await state.loadSeries(
    seriesId,
  )).allEpisodes.firstWhere((e) => e.id == id);

  group('favourites', () {
    test('an episode favourited before becomes its series', () {
      expect(state.favoriteItems.map((e) => e.id), [seriesId]);
      expect(state.favoriteItems.single.kind, MediaKind.series);
    });

    test(
      'starring an episode keeps the series, and unstarring drops it',
      () async {
        await state.clearFavorites();
        final second = await episode('xt:episode:901');

        await state.toggleFavorite(second);
        expect(state.favoriteItems.map((e) => e.id), [seriesId]);
        expect(state.isFavoriteItem(second), isTrue);

        await state.toggleFavorite(second);
        expect(state.favoriteItems, isEmpty);
      },
    );

    test(
      'a favourited series is listed, though it has no URL to play',
      () async {
        await state.clearFavorites();
        await state.toggleFavorite(state.itemById('xt:series:43')!);
        expect(state.favoriteItems.map((e) => e.name), ['Another Show']);
      },
    );
  });

  group('next and previous', () {
    test('an episode opened on its own finds the rest of its series', () async {
      expect(state.zapListFor(legacyEpisode), hasLength(1));
      await state.loadEpisodesAround(legacyEpisode);
      expect(state.zapListFor(legacyEpisode).map((e) => e.id), [
        'xt:episode:900',
        'xt:episode:901',
        'xt:episode:910',
      ]);
    });

    test('the series survives being saved and read back', () async {
      final saved = MediaItem.fromJson(
        (await episode('xt:episode:901')).toJson(),
      );
      expect(saved.seriesId, seriesId);
      expect(state.seriesFor(saved)?.id, seriesId);
    });

    test("another provider's episode is not matched to this one's series", () {
      const foreign = MediaItem(
        id: 'xt:episode:5',
        name: '05. Whatever',
        url: 'http://panel.test/series/someone-else/p/5.mkv',
        kind: MediaKind.episode,
        seriesId: seriesId,
      );
      expect(state.seriesFor(foreign), isNull);
    });

    test('a changed host still finds the series, on the same account', () {
      // legacyEpisode was saved from another host entirely.
      expect(state.seriesFor(legacyEpisode)?.id, seriesId);
    });

    test('an episode of nothing in the list is left alone', () {
      const stray = MediaItem(
        id: 'xt:episode:1',
        name: '01. Unknown Show - S01E01 - Pilot',
        url: 'http://x/1.mkv',
        kind: MediaKind.episode,
      );
      expect(state.seriesFor(stray), isNull);
      expect(state.zapListFor(stray), [stray]);
    });
  });

  test('an episode remembers its place, as a film does', () async {
    final first = await episode('xt:episode:900');
    await state.saveProgress(
      first,
      const Duration(minutes: 12),
      const Duration(minutes: 50),
    );
    expect(state.progressFor(first.id)?.position, const Duration(minutes: 12));
  });

  group('the pages before playback', () {
    Future<void> pump(WidgetTester tester, Widget page) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(home: page),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('a film says what it is and offers to play', (tester) async {
      await pump(tester, MoviePage(movie: state.itemById('xt:vod:9')!));
      expect(find.text('A film about a film.'), findsOneWidget);
      expect(find.text('1978'), findsOneWidget);
      expect(find.text('3h 3m'), findsOneWidget);
      expect(find.text('8.1'), findsOneWidget);
      expect(find.text('Play'), findsOneWidget);
      expect(find.text('Save for offline'), findsOneWidget);
    });

    testWidgets('a remote can reach the end of a long page', (tester) async {
      await pump(tester, MoviePage(movie: state.itemById('xt:vod:9')!));
      // A television is short once its pixels are scaled.
      tester.view.physicalSize = const Size(960, 260);
      await tester.pumpAndSettle();
      final scroll = tester.state<ScrollableState>(
        find.descendant(
          of: find.byType(SingleChildScrollView),
          matching: find.byType(Scrollable),
        ),
      );
      expect(scroll.position.maxScrollExtent, greaterThan(0));
      for (var i = 0; i < 6; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      expect(scroll.position.pixels, scroll.position.maxScrollExtent);
    });

    testWidgets('a series opens on what was watched last', (tester) async {
      await pump(tester, SeriesPage(series: state.itemById(seriesId)!));
      expect(find.text('They are heroic.'), findsOneWidget);
      expect(find.text('2 seasons · 3 episodes'), findsOneWidget);
      expect(find.text('Continue S1 E1'), findsOneWidget);
      expect(find.text('Next episode'), findsOneWidget);
    });

    testWidgets('an episode under Recent opens its series', (tester) async {
      await pump(tester, const BrowsePage());
      await tester.tap(find.text('Recent'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(legacyEpisode.name));
      await tester.pumpAndSettle();
      expect(find.byType(SeriesPage), findsOneWidget);
      expect(find.text('Continue S1 E1'), findsOneWidget);
    });

    testWidgets('a search does not follow into the personal lists', (
      tester,
    ) async {
      await pump(tester, const BrowsePage());
      await tester.enterText(find.byType(TextField), 'no such thing');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Recent'));
      await tester.pumpAndSettle();
      expect(find.text(legacyEpisode.name), findsOneWidget);
    });

    testWidgets('Escape and the mouse side button go back a page', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final name in ['window_manager', 'com.mytv.my_tv/window']) {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          MethodChannel(name),
          (call) async => call.method == 'isMaximized' ? false : null,
        );
      }
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: const MyTvApp(),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> openSeries() async {
        await tester.tap(find.text('Recent').first);
        await tester.pumpAndSettle();
        await tester.tap(find.text(legacyEpisode.name));
        await tester.pumpAndSettle();
        expect(find.byType(SeriesPage), findsOneWidget);
      }

      await openSeries();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(SeriesPage), findsNothing);

      await openSeries();
      await tester.tapAt(const Offset(640, 800), buttons: kBackMouseButton);
      await tester.pumpAndSettle();
      expect(find.byType(SeriesPage), findsNothing);
      expect(find.byType(BrowsePage), findsOneWidget);
    });
    testWidgets('a film opens its page rather than playing at once', (
      tester,
    ) async {
      await pump(tester, const BrowsePage());
      await tester.tap(find.text('Movies'));
      await tester.pumpAndSettle();
      // The middle of the poster, clear of the buttons in its corners.
      await tester.tapAt(tester.getCenter(find.byType(ChannelLogo).last));
      await tester.pumpAndSettle();
      expect(find.byType(MoviePage), findsOneWidget);
    });
  });
}
