import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../data/models.dart';
import '../state/app_state.dart';
import 'browse_page.dart' show SaveOfflineButton, ProgressStripe;
import 'player_page.dart';
import 'widgets/common.dart';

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
  int _season = 0;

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
        title: Text(widget.series.name, maxLines: 1),
        actions: [
          IconButton(
            onPressed: () => state.toggleFavorite(widget.series),
            tooltip: isFavorite ? 'Remove from favourites' : 'Add to favourites',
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
              return StatusView(
                icon: Icons.cloud_off_rounded,
                title: 'Could not load this series',
                message: '${snapshot.error}',
                isError: true,
                action: FilledButton(
                  onPressed: _reload,
                  child: const Text('Try again'),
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
    final seasons = detail.seasons;
    final index = _season.clamp(0, seasons.length - 1);
    final season = seasons[index];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if ((detail.plot ?? '').trim().isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Text(
              detail.plot!.trim(),
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                height: 1.45,
                color: Colors.white.withValues(alpha: 0.6),
              ),
            ),
          ),
        // One season needs no picker; it would only be a row that never
        // changes anything.
        if (seasons.length > 1)
          SizedBox(
            height: 54,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              itemCount: seasons.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, i) => ChoiceChip(
                selected: i == index,
                onSelected: (_) => setState(() => _season = i),
                label: Text(seasons[i].name),
              ),
            ),
          ),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.symmetric(vertical: 6),
            itemCount: season.episodes.length,
            separatorBuilder: (_, _) => const SizedBox(height: 2),
            itemBuilder: (context, i) => _EpisodeRow(
              episode: season.episodes[i],
              onPlay: _play,
            ),
          ),
        ),
      ],
    );
  }
}

/// One episode: artwork, title, how far through it the viewer got, and the
/// same offline button a film has — a flight is exactly when a series matters.
class _EpisodeRow extends StatelessWidget {
  const _EpisodeRow({required this.episode, required this.onPlay});

  final MediaItem episode;
  final ValueChanged<MediaItem> onPlay;

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final watched = state.progressFor(episode.id);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Material(
        color: Colors.transparent,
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
                    ChannelLogo(url: episode.logo, name: episode.name, size: 44),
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
