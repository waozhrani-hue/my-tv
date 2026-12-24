import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../data/models.dart';
import '../state/app_state.dart';
import 'browse_page.dart' show SaveOfflineButton, ProgressStripe;
import 'player_page.dart';
import 'widgets/common.dart';
import 'widgets/title_info.dart';

/// The episodes of one series.
///
/// A series entry in the catalog is a folder, not something to play, so
/// opening one comes here instead of to the player. The seasons are fetched
/// the first time and kept for the session: a panel with thousands of series
/// holds more episodes than its channels and films together, so storing them
/// all with the catalog would cost far more than it saves.
class SeriesPage extends StatefulWidget {
  const SeriesPage({super.key, required this.series});

  final MediaItem series;

  @override
  State<SeriesPage> createState() => _SeriesPageState();
}

class _SeriesPageState extends State<SeriesPage> {
  late Future<SeriesDetail> _detail;

  /// The season picked by hand. Until one is, the page follows whatever was
  /// watched last, so coming back to a series lands where it was left.
  int? _season;

  @override
  void initState() {
    super.initState();
    _detail = context.read<AppState>().loadSeries(widget.series.id);
  }

  void _reload() {
    setState(() {
      _detail = context.read<AppState>().loadSeries(
        widget.series.id,
        refresh: true,
      );
    });
  }

  void _play(MediaItem episode) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlayerPage(item: episode),
        fullscreenDialog: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final isFavorite = state.isFavorite(widget.series.id);

    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.series.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            onPressed: () => state.toggleFavorite(widget.series),
            tooltip: isFavorite
                ? 'Remove from favourites'
                : 'Add to favourites',
            icon: Icon(
              isFavorite ? Icons.star_rounded : Icons.star_outline_rounded,
              color: isFavorite ? const Color(0xFFFFC53D) : null,
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: FutureBuilder<SeriesDetail>(
          future: _detail,
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting) {
              return const LoadingView(label: 'Loading episodes…');
            }
            if (snapshot.hasError) {
              // The list needs the network; an episode already known, and
              // one saved to the device above all, does not.
              final last = state.lastWatchedOf(widget.series.id);
              return StatusView(
                icon: Icons.cloud_off_rounded,
                title: 'Could not load this series',
                message: '${snapshot.error}',
                isError: true,
                action: Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  alignment: WrapAlignment.center,
                  children: [
                    FilledButton(
                      onPressed: _reload,
                      child: const Text('Try again'),
                    ),
                    if (last != null)
                      OutlinedButton(
                        onPressed: () => _play(last),
                        child: const Text('Play last watched episode'),
                      ),
                  ],
                ),
              );
            }

            final detail = snapshot.data;
            if (detail == null || detail.isEmpty) {
              return const StatusView(
                icon: Icons.inbox_rounded,
                title: 'No episodes listed',
                message: 'The provider returned nothing for this series.',
              );
            }
            return _body(detail);
          },
        ),
      ),
    );
  }

  Widget _body(SeriesDetail detail) {
    final state = context.watch<AppState>();
    final seasons = detail.seasons;
    final episodes = detail.allEpisodes;

    final lastId = state.lastWatchedOf(widget.series.id)?.id;
    final at = episodes.indexWhere((e) => e.id == lastId);
    final last = at < 0 ? null : episodes[at];
    final next = at >= 0 && at + 1 < episodes.length ? episodes[at + 1] : null;
    final lastSeason = last == null
        ? 0
        : seasons.indexWhere((s) => s.episodes.any((e) => e.id == last.id));

    final index = (_season ?? lastSeason).clamp(0, seasons.length - 1);
    final season = seasons[index];
    final count = detail.episodeCount;

    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: TitleInfo(
            item: widget.series,
            details: detail.about,
            extraFact:
                '${seasons.length} ${seasons.length == 1 ? 'season' : 'seasons'}'
                ' · $count ${count == 1 ? 'episode' : 'episodes'}',
            actions: [
              FilledButton.icon(
                autofocus: true,
                onPressed: () => _play(last ?? episodes.first),
                icon: const Icon(Icons.play_arrow_rounded),
                label: Text(
                  last == null
                      ? 'Play first episode'
                      : 'Continue ${_shortName(detail, last)}',
                ),
              ),
              if (next != null)
                OutlinedButton.icon(
                  onPressed: () => _play(next),
                  icon: const Icon(Icons.skip_next_rounded, size: 20),
                  label: const Text('Next episode'),
                ),
            ],
          ),
        ),
        // One season needs no picker; it would only be a row that never
        // changes anything.
        if (seasons.length > 1)
          SliverToBoxAdapter(
            child: SizedBox(
              height: 54,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                itemCount: seasons.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (context, i) => ChoiceChip(
                  selected: i == index,
                  onSelected: (_) => setState(() => _season = i),
                  label: Text(seasons[i].name),
                ),
              ),
            ),
          ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          sliver: SliverList.separated(
            itemCount: season.episodes.length,
            separatorBuilder: (_, _) => const SizedBox(height: 2),
            itemBuilder: (context, i) => _EpisodeRow(
              episode: season.episodes[i],
              isLast: season.episodes[i].id == last?.id,
              onPlay: _play,
            ),
          ),
        ),
      ],
    );
  }

  /// `S2 E5`, counted from the lists: the title itself is usually too long
  /// for a button.
  static String _shortName(SeriesDetail detail, MediaItem episode) {
    for (final season in detail.seasons) {
      final i = season.episodes.indexWhere((e) => e.id == episode.id);
      if (i >= 0) return 'S${season.number} E${i + 1}';
    }
    return '';
  }
}

/// One episode: artwork, title, how far through it the viewer got, and the
/// same offline button a film has — a flight is exactly when a series matters.
class _EpisodeRow extends StatelessWidget {
  const _EpisodeRow({
    required this.episode,
    required this.isLast,
    required this.onPlay,
  });

  final MediaItem episode;

  /// The one watched most recently, tinted so it can be found in the list.
  final bool isLast;
  final ValueChanged<MediaItem> onPlay;

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final watched = state.progressFor(episode.id);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Material(
        color: isLast
            ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.12)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(11),
        child: InkWell(
          onTap: () => onPlay(episode),
          borderRadius: BorderRadius.circular(11),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    ChannelLogo(
                      url: episode.logo,
                      name: episode.name,
                      size: 44,
                    ),
                    const SizedBox(width: 13),
                    Expanded(
                      child: Text(
                        episode.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    SaveOfflineButton(item: episode),
                  ],
                ),
                if (watched != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 7, left: 57, right: 8),
                    child: ProgressStripe(fraction: watched.fraction),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
