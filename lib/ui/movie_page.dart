import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../data/models.dart';
import '../state/app_state.dart';
import 'player_page.dart';
import 'widgets/title_info.dart';

/// What a film is, before it plays.
class MoviePage extends StatefulWidget {
  const MoviePage({super.key, required this.movie});

  final MediaItem movie;

  @override
  State<MoviePage> createState() => _MoviePageState();
}

class _MoviePageState extends State<MoviePage> {
  /// Null while it is on its way.
  MediaDetails? _details;

  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// Scrolls the story from a remote. It holds nothing to focus, so without
  /// this a long one ends below the screen with no way down to it. At either
  /// end the key is left alone, and moves between the buttons as usual.
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent || !_scroll.hasClients) {
      return KeyEventResult.ignored;
    }
    final step = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowDown => 120.0,
      LogicalKeyboardKey.arrowUp => -120.0,
      _ => 0.0,
    };
    final position = _scroll.position;
    final target = (position.pixels + step).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (step == 0 || target == position.pixels) return KeyEventResult.ignored;
    _scroll.animateTo(
      target,
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOut,
    );
    return KeyEventResult.handled;
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    MediaDetails details;
    try {
      details = await context.read<AppState>().loadMovieDetails(widget.movie);
    } catch (_) {
      // A synopsis that will not load is no reason to show an error over a
      // film that will play.
      details = const MediaDetails();
    }
    if (mounted) setState(() => _details = details);
  }

  Future<void> _play({bool fromStart = false}) async {
    final navigator = Navigator.of(context);
    if (fromStart) {
      await context.read<AppState>().clearProgress(widget.movie.id);
    }
    await navigator.push(
      MaterialPageRoute<void>(
        builder: (_) => PlayerPage(item: widget.movie),
        fullscreenDialog: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final movie = widget.movie;
    final isFavorite = state.isFavorite(movie.id);
    final watched = state.settings.resumePlayback
        ? state.progressFor(movie.id)
        : null;

    return Scaffold(
      appBar: AppBar(
        title: Text(movie.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            onPressed: () => state.toggleFavorite(movie),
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
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: _onKey,
          child: SingleChildScrollView(
            controller: _scroll,
            child: TitleInfo(
              item: movie,
              details: _details,
              actions: [
                FilledButton.icon(
                  // One press from here plays it, on a remote as well.
                  autofocus: true,
                  onPressed: _play,
                  icon: const Icon(Icons.play_arrow_rounded),
                  label: Text(
                    watched == null
                        ? 'Play'
                        : 'Resume from ${formatClock(watched.position)}',
                  ),
                ),
                if (watched != null)
                  OutlinedButton.icon(
                    onPressed: () => _play(fromStart: true),
                    icon: const Icon(Icons.replay_rounded, size: 19),
                    label: const Text('Start over'),
                  ),
                _OfflineAction(item: movie),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The offline button with its name on it, since there is room for one here.
class _OfflineAction extends StatelessWidget {
  const _OfflineAction({required this.item});

  final MediaItem item;

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final record = state.downloads.recordFor(item.id);

    if (record != null && record.isActive) {
      return OutlinedButton.icon(
        onPressed: null,
        icon: SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(
            value: record.totalBytes > 0 ? record.fraction : null,
            strokeWidth: 2.2,
          ),
        ),
        label: Text(
          record.totalBytes > 0
              ? 'Saving ${(record.fraction * 100).round()}%'
              : 'Saving…',
        ),
      );
    }
    final saved = record?.isComplete ?? false;
    return OutlinedButton.icon(
      onPressed: saved ? null : () => state.downloadItem(item),
      icon: Icon(
        saved ? Icons.offline_pin_rounded : Icons.download_for_offline_outlined,
        size: 19,
      ),
      label: Text(saved ? 'Saved on this device' : 'Save for offline'),
    );
  }
}
