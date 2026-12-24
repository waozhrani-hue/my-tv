import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_tv/data/models.dart';
import 'package:my_tv/data/xtream_client.dart';

/// Panels disagree about the series endpoints more than anywhere else in the
/// Xtream API: `episodes` comes back as an object keyed by season on most and
/// as a flat list on some, and season numbers arrive as both strings and
/// integers. These pin down that the client takes all of it.
MockClient _panel({
  List<Map<String, dynamic>>? categories,
  List<Map<String, dynamic>>? series,
  Map<String, dynamic>? info,
  int status = 200,
}) {
  return MockClient((request) async {
    if (status != 200) return http.Response('nope', status);
    final action = request.url.queryParameters['action'];
    final body = switch (action) {
      null => {
        'user_info': {'auth': 1, 'username': 'u', 'status': 'Active'},
      },
      'get_series_categories' => categories ?? const [],
      'get_series' => series ?? const [],
      'get_series_info' => info ?? const {},
      _ => const [],
    };
    return http.Response(
      jsonEncode(body),
      200,
      headers: {'content-type': 'application/json'},
    );
  });
}

XtreamClient _client(http.Client inner) => XtreamClient(
  host: 'example.com:8080',
  username: 'user',
  password: 'pass',
  userAgent: 'Test/1.0',
  client: inner,
);

void main() {
  group('the series list', () {
    test('reads as folders with no URL, so nothing tries to play one', () async {
      final client = _client(
        _panel(
          categories: [
            {'category_id': '7', 'category_name': 'Drama'},
          ],
          series: [
            {
              'series_id': 42,
              'name': 'A Show',
              'cover': 'http://img/a.jpg',
              'category_id': '7',
            },
          ],
        ),
      );

      final list = await client.seriesStreams();
      expect(list, hasLength(1));
      expect(list.single.id, 'xt:series:42');
      expect(list.single.kind, MediaKind.series);
      expect(list.single.group, 'Drama');
      expect(list.single.logo, 'http://img/a.jpg');
      expect(
        list.single.isPlayable,
        isFalse,
        reason: 'a series is opened, never played',
      );
    });

    test('a row with no id or no name is skipped, not guessed at', () async {
      final client = _client(
        _panel(
          series: [
            {'series_id': 1, 'name': ''},
            {'name': 'No id'},
            {'series_id': 2, 'name': 'Fine'},
          ],
        ),
      );
      final list = await client.seriesStreams();
      expect(list.map((e) => e.name), ['Fine']);
    });
  });

  group('episodes', () {
    final keyedBySeason = {
      'info': {'plot': 'Something happens.', 'cover': 'http://img/c.jpg'},
      'seasons': [
        {'season_number': 1, 'name': 'The First'},
      ],
      'episodes': {
        '1': [
          {
            'id': '901',
            'episode_num': 2,
            'title': 'Second',
            'container_extension': 'mkv',
          },
          {'id': '900', 'episode_num': 1, 'title': 'First'},
        ],
        '2': [
          {'id': '910', 'episode_num': 1, 'title': 'Back again'},
        ],
      },
    };

    test('seasons come back in order, with their episodes', () async {
      final client = _client(_panel(info: keyedBySeason));
      final detail = await client.seriesDetail('xt:series:42');

      expect(detail.seasons.map((s) => s.number), [1, 2]);
      expect(detail.seasons.first.name, 'The First');
      // A season the panel did not name still reads sensibly.
      expect(detail.seasons.last.name, 'Season 2');
      expect(detail.episodeCount, 3);
      expect(detail.plot, 'Something happens.');
    });

    test('episodes sort by number, not by the order the panel sent', () async {
      final client = _client(_panel(info: keyedBySeason));
      final detail = await client.seriesDetail('xt:series:42');
      expect(detail.seasons.first.episodes.map((e) => e.name), [
        '01. First',
        '02. Second',
      ]);
    });

    test('an episode URL uses the series path and its own extension', () async {
      final client = _client(_panel(info: keyedBySeason));
      final detail = await client.seriesDetail('xt:series:42');
      final episodes = detail.seasons.first.episodes;

      expect(
        episodes.last.url,
        'http://example.com:8080/series/user/pass/901.mkv',
      );
      // No extension given falls back rather than building a broken URL.
      expect(episodes.first.url, endsWith('/900.mp4'));
      expect(episodes.first.kind, MediaKind.episode);
      expect(episodes.first.id, 'xt:episode:900');
    });

    test('a flat episode list is read too', () async {
      final client = _client(
        _panel(
          info: {
            'episodes': [
              {'id': '1', 'season': 1, 'episode_num': 1, 'title': 'One'},
              {'id': '2', 'season': 2, 'episode_num': 1, 'title': 'Two'},
            ],
          },
        ),
      );
      final detail = await client.seriesDetail('xt:series:42');
      expect(detail.seasons.map((s) => s.number), [1, 2]);
      expect(detail.episodeCount, 2);
    });

    test('allEpisodes walks every season in order, for play-next', () async {
      final client = _client(_panel(info: keyedBySeason));
      final detail = await client.seriesDetail('xt:series:42');
      expect(detail.allEpisodes.map((e) => e.id), [
        'xt:episode:900',
        'xt:episode:901',
        'xt:episode:910',
      ]);
    });

    test('a panel error is reported rather than read as no episodes', () async {
      final client = _client(
        _panel(info: const {'error': 'series not found'}),
      );
      expect(
        () => client.seriesDetail('xt:series:42'),
        throwsA(isA<XtreamException>()),
      );
    });

    test('episode 100 follows 99 rather than 10', () async {
      final client = _client(
        _panel(
          info: {
            'episodes': {
              '1': [
                for (final n in [100, 11, 99, 10])
                  {'id': '$n', 'episode_num': n, 'title': 'E'},
              ],
            },
          },
        ),
      );
      final detail = await client.seriesDetail('xt:series:42');
      expect(detail.allEpisodes.map((e) => e.id.split(':').last), [
        '10',
        '11',
        '99',
        '100',
      ]);
    });

    test('empty lists where objects belong do not break the page', () async {
      // What a PHP panel sends for a series it has no details on.
      final client = _client(
        _panel(
          info: {
            'info': const [],
            'seasons': const {},
            'episodes': {
              '1': [
                {'id': 7, 'episode_num': '1', 'title': 24, 'info': const []},
              ],
            },
          },
        ),
      );
      final detail = await client.seriesDetail('xt:series:42');
      expect(detail.allEpisodes.single.name, '01. 24');
      expect(detail.plot, isNull);
    });

    test('an unrated title has no rating rather than zero', () async {
      final client = _client(
        _panel(
          info: {
            'info': {'rating': '0', 'releaseDate': '2022-10-30'},
          },
        ),
      );
      final detail = await client.seriesDetail('xt:series:42');
      expect(detail.about.rating, isNull);
      expect(detail.about.year, '2022');
    });
    test('an empty answer is empty, not an error', () async {
      final client = _client(_panel(info: const {}));
      final detail = await client.seriesDetail('xt:series:42');
      expect(detail.isEmpty, isTrue);
      expect(detail.seasons, isEmpty);
    });
  });

  group('the catalog', () {
    test('keeps series through a round trip', () {
      const catalog = Catalog(
        live: [
          MediaItem(id: 'a', name: 'A', url: 'u', kind: MediaKind.live),
        ],
        series: [
          MediaItem(id: 'xt:series:1', name: 'S', url: '', kind: MediaKind.series),
        ],
      );
      final restored = Catalog.fromJson(catalog.toJson());
      expect(restored.series.single.id, 'xt:series:1');
      expect(restored.series.single.kind, MediaKind.series);
      expect(restored.total, 2);
    });

    test('a catalog written before series existed still reads', () {
      final restored = Catalog.fromJson(const {
        'live': [],
        'movies': [],
      });
      expect(restored.series, isEmpty);
      expect(restored.isEmpty, isTrue);
    });

    test('of() returns the list for each kind', () {
      const catalog = Catalog(
        movies: [
          MediaItem(id: 'm', name: 'M', url: 'u', kind: MediaKind.movie),
        ],
      );
      expect(catalog.of(MediaKind.movie), hasLength(1));
      expect(catalog.of(MediaKind.series), isEmpty);
      // An episode is reached through its series, never listed on its own.
      expect(catalog.of(MediaKind.episode), isEmpty);
    });
  });
}
