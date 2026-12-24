import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../data/download_manager.dart';
import '../data/local_store.dart';
import '../data/models.dart';
import '../data/playback_diagnosis.dart';
import '../data/repository.dart';
import '../data/update_service.dart';

enum LoadStatus { idle, loading, ready, error }

/// The single source of truth for the UI. Owns the configured playlists, the
/// catalog of whichever one is selected, and the user's favourites, history
/// and settings.
class AppState extends ChangeNotifier {
  AppState(
    this._store,
    this._repository, {
    UpdateService? updates,
    DownloadManager? downloads,
  }) : _updates = updates ?? UpdateService(),
       downloads = downloads ?? DownloadManager(_store) {
    // The download list is its own notifier; forward it so any screen
    // watching AppState sees progress without subscribing separately.
    this.downloads.addListener(notifyListeners);
  }

  final LocalStore _store;
  final Repository _repository;
  final UpdateService _updates;

  /// Films kept on the device for offline playback.
  final DownloadManager downloads;

  /// Most recent items kept in history.
  static const _recentLimit = 40;

  List<PlaylistSource> _sources = const [];
  PlaylistSource? _current;
  Catalog _catalog = const Catalog();
  LoadStatus _status = LoadStatus.idle;
  String? _error;
  /// id -> item, so a favourite can be shown and played without the catalog.
  Map<String, MediaItem> _favorites = const {};

  /// Most recent first.
  List<MediaItem> _recents = const [];
  Map<String, WatchProgress> _progress = const {};
  Settings _settings = const Settings();
  var _booted = false;

  /// id -> item, rebuilt whenever a catalog lands.
  Map<String, MediaItem> _index = const {};

  List<PlaylistSource> get sources => _sources;
  PlaylistSource? get current => _current;
  Catalog get catalog => _catalog;
  LoadStatus get status => _status;
  String? get error => _error;
  Settings get settings => _settings;
  bool get booted => _booted;
  bool get hasSources => _sources.isNotEmpty;

  bool isFavorite(String id) => _favorites.containsKey(id);

  /// Whether the star on [item] should be lit. An episode answers for its
  /// series, because that is what its star keeps.
  bool isFavoriteItem(MediaItem item) =>
      isFavorite(item.id) || isFavorite(_favoriteTarget(item).id);

  /// What starring [item] should keep. One episode is a dead end - there is
  /// no way on to the next one - so an episode keeps its whole series.
  MediaItem _favoriteTarget(MediaItem item) => seriesFor(item) ?? item;

  MediaItem? itemById(String id) => _index[id];

  /// Reads everything off disk and loads the last used playlist.
  Future<void> bootstrap() async {
    _sources = await _store.readSources();
    _favorites = {for (final item in await _store.readFavorites()) item.id: item};
    _recents = await _store.readRecents();
    _progress = await _store.readProgress();
    _settings = await _store.readSettings();
    _booted = true;

    // None of these is awaited: they must never hold up the first screen.
    unawaited(checkForUpdate());
    unawaited(syncBackgroundDownload());
    unawaited(downloads.load());

    final wanted = _settings.lastSourceId;
    final start = _sources.firstWhereOrNull((s) => s.id == wanted) ??
        (_sources.isEmpty ? null : _sources.first);
    if (start == null) {
      notifyListeners();
      return;
    }
    _current = start;
    notifyListeners();
    await _load(start);
  }

  Future<void> addSource(PlaylistSource source) async {
    _sources = [..._sources, source];
    await _store.writeSources(_sources);
    await selectSource(source.id);
  }

  Future<void> updateSource(PlaylistSource source) async {
    _sources = [
      for (final s in _sources) if (s.id == source.id) source else s,
    ];
    await _store.writeSources(_sources);
    await _store.deleteCatalog(source.id);
    if (_current?.id == source.id) {
      _current = source;
      await _load(source, forceRefresh: true);
    } else {
      notifyListeners();
    }
  }

  Future<void> removeSource(String id) async {
    _sources = _sources.where((s) => s.id != id).toList();
    await _store.writeSources(_sources);
    await _store.deleteCatalog(id);

    if (_current?.id == id) {
      _current = _sources.isEmpty ? null : _sources.first;
      _catalog = const Catalog();
      _index = const {};
      _seriesByName = const {};
      _status = LoadStatus.idle;
      _error = null;
      final next = _current;
      notifyListeners();
      if (next != null) await _load(next);
    } else {
      notifyListeners();
    }
  }

  Future<void> selectSource(String id) async {
    final source = _sources.firstWhereOrNull((s) => s.id == id);
    if (source == null || _current?.id == id && _status == LoadStatus.ready) {
      return;
    }
    _current = source;
    await _saveSettings(_settings.copyWith(lastSourceId: id));
    await _load(source);
  }

  Future<void> refresh() async {
    final source = _current;
    if (source == null) return;
    await _load(source, forceRefresh: true);
  }

  Future<void> _load(PlaylistSource source, {bool forceRefresh = false}) async {
    _status = LoadStatus.loading;
    _error = null;
    // Ids are only unique within one provider, so what was fetched for the
    // last playlist must not answer for this one.
    _seriesCache.clear();
    _movieCache.clear();
    notifyListeners();

    try {
      final catalog = await _repository.load(
        source,
        _settings,
        forceRefresh: forceRefresh,
      );
      // A slower load for a playlist the user has since navigated away from
      // must not overwrite the current one.
      if (_current?.id != source.id) return;
      _catalog = catalog;
      _index = {
        for (final item in [
          ...catalog.live,
          ...catalog.movies,
          ...catalog.series,
        ])
          item.id: item,
      };
      _seriesByName = _uniqueNames(catalog.series);
      _status = LoadStatus.ready;
      _error = null;
      unawaited(_refreshSavedItems());
    } catch (e) {
      if (_current?.id != source.id) return;
      _catalog = const Catalog();
      _index = const {};
      _seriesByName = const {};
      _status = LoadStatus.error;
      _error = e is PlaylistException ? e.message : e.toString();
    }
    notifyListeners();
  }

  // --- Favourites and history ---------------------------------------------

  Future<void> toggleFavorite(MediaItem item) async {
    final next = {..._favorites};
    final target = _favoriteTarget(item);
    if (isFavoriteItem(item)) {
      next
        ..remove(item.id)
        ..remove(target.id);
    } else {
      next[target.id] = target;
    }
    _favorites = next;
    notifyListeners();
    await _store.writeFavorites(next.values.toList());
  }

  Future<void> noteWatched(MediaItem item) async {
    _recents = [
      item,
      ..._recents.where((e) => e.id != item.id),
    ].take(_recentLimit).toList();
    await _store.writeRecents(_recents);
    await _saveSettings(_settings.copyWith(lastPlayedId: item.id));
  }

  /// Forgets everything watched. Favourites and resume positions are kept;
  /// each is cleared on its own.
  Future<void> clearRecents() async {
    if (_recents.isEmpty) return;
    _recents = const [];
    notifyListeners();
    await _store.writeRecents(const []);
  }

  /// Drops a single entry from the history.
  Future<void> removeRecent(String id) async {
    if (!_recents.any((e) => e.id == id)) return;
    _recents = _recents.where((e) => e.id != id).toList();
    notifyListeners();
    await _store.writeRecents(_recents);
  }

  Future<void> clearFavorites() async {
    if (_favorites.isEmpty) return;
    _favorites = const {};
    notifyListeners();
    await _store.writeFavorites(const []);
  }

  /// Forgets where every film was left off, so they all start from the top.
  Future<void> clearAllProgress() async {
    if (_progress.isEmpty) return;
    _progress = const {};
    notifyListeners();
    await _store.writeProgress(const {});
  }

  int get recentCount => _recents.length;
  int get favoriteCount => _favorites.length;
  int get progressCount => _progress.length;

  /// Favourites, preferring the catalog's copy when it is loaded so the URL
  /// and artwork are current, and otherwise the saved one.
  List<MediaItem> get favoriteItems => [
    for (final saved in _favorites.values) ?_resolve(saved),
  ];

  /// History, most recent first, on the same terms.
  List<MediaItem> get recentItems => [
    for (final saved in _recents) ?_resolve(saved),
  ];

  /// The catalog's copy when it is loaded, else the saved one — unless that
  /// is a pre-1.4 placeholder, which carries no URL and cannot be played. A
  /// series carries none either, but it is opened rather than played.
  MediaItem? _resolve(MediaItem saved) =>
      _freshCopy(saved) ??
      (saved.isPlayable || saved.kind == MediaKind.series ? saved : null);

  /// The catalog's copy of something saved. A series has no URL to tell two
  /// providers' number 42 apart, so for those the name has to agree as well.
  MediaItem? _freshCopy(MediaItem saved) {
    final fresh = _index[saved.id];
    if (fresh == null || saved.kind != MediaKind.series) return fresh;
    return _nameKey(fresh.name) == _nameKey(saved.name) ? fresh : null;
  }

  /// Replaces saved favourites and history with the catalog's own copies, so
  /// a renamed channel or a changed stream URL is picked up, and entries saved
  /// before whole items were stored get filled in.
  Future<void> _refreshSavedItems() async {
    if (_index.isEmpty) return;

    var favoritesChanged = false;
    final favorites = <String, MediaItem>{};
    for (final entry in _favorites.entries) {
      // Episodes used to be kept on their own; they become their series here,
      // so an old favourite leads somewhere too.
      final series = seriesFor(entry.value);
      if (series != null) {
        favorites[series.id] = series;
        favoritesChanged = true;
        continue;
      }
      final fresh = _freshCopy(entry.value);
      favorites[entry.key] = fresh ?? entry.value;
      if (fresh != null && fresh.url != entry.value.url) favoritesChanged = true;
    }

    var recentsChanged = false;
    final recents = <MediaItem>[];
    for (final saved in _recents) {
      final fresh = _index[saved.id];
      recents.add(fresh ?? saved);
      if (fresh != null && fresh.url != saved.url) recentsChanged = true;
    }

    if (favoritesChanged) {
      _favorites = favorites;
      await _store.writeFavorites(favorites.values.toList());
    }
    if (recentsChanged) {
      _recents = recents;
      await _store.writeRecents(recents);
    }
    if (favoritesChanged || recentsChanged) notifyListeners();
  }

  MediaItem? get lastPlayed {
    final id = _settings.lastPlayedId;
    return id == null ? null : _index[id];
  }

  // --- Watch progress ------------------------------------------------------

  /// Where this film was left off, or null if there is nothing to resume.
  WatchProgress? progressFor(String id) {
    final saved = _progress[id];
    return (saved != null && saved.isResumable) ? saved : null;
  }

  /// Records how far into [item] the viewer got. A film that has run to its
  /// last minute is dropped rather than stored, so it starts over next time.
  Future<void> saveProgress(
    MediaItem item,
    Duration position,
    Duration duration,
  ) async {
    if (!item.hasPosition) return;

    final entry = WatchProgress(position: position, duration: duration);
    final next = {..._progress};
    if (entry.isResumable) {
      final existing = next[item.id];
      // Avoid a disk write for a position that has barely moved.
      if (existing != null &&
          (existing.position - position).abs() < const Duration(seconds: 3)) {
        return;
      }
      next[item.id] = entry;
    } else if (!next.containsKey(item.id)) {
      return;
    } else {
      next.remove(item.id);
    }

    _progress = next;
    notifyListeners();
    await _store.writeProgress(next);
  }

  Future<void> clearProgress(String id) async {
    if (!_progress.containsKey(id)) return;
    final next = {..._progress}..remove(id);
    _progress = next;
    notifyListeners();
    await _store.writeProgress(next);
  }

  // --- Settings ------------------------------------------------------------

  Future<void> updateSettings(Settings next) async {
    final containerChanged = next.liveContainer != _settings.liveContainer;
    final agentChanged = next.userAgent != _settings.userAgent;
    await _saveSettings(next);

    // Xtream stream URLs embed the container, and the cached catalog holds
    // those URLs, so both of these invalidate the cache.
    if (containerChanged || agentChanged) {
      for (final source in _sources) {
        await _store.deleteCatalog(source.id);
      }
      await refresh();
    }
  }

  Future<void> _saveSettings(Settings next) async {
    _settings = next;
    notifyListeners();
    await _store.writeSettings(next);
  }

  // --- Updates -------------------------------------------------------------

  AppRelease? _update;
  var _updateChecked = false;

  UpdateService get updates => _updates;

  /// The newest published release when it is ahead of this build.
  AppRelease? get availableUpdate => _update;
  bool get updateChecked => _updateChecked;

  /// Asks GitHub whether there is a newer build. Startup calls this without
  /// awaiting it, so a slow or absent network never delays the UI.
  Future<AppRelease?> checkForUpdate() async {
    final previous = _update?.version;
    try {
      _update = await _updates.check();
    } on UpdateException {
      _update = null;
    } catch (_) {
      _update = null;
    }
    // A file downloaded for an older release must not be offered for a new
    // one; a download in flight is left alone.
    if (_update?.version != previous && !_downloading) {
      _downloadedUpdate = null;
      _downloadProgress = 0;
      _downloadError = null;
    }
    _updateChecked = true;
    notifyListeners();
    return _update;
  }

  // --- Update download ------------------------------------------------------
  //
  // Held here rather than in the settings screen so that leaving that screen
  // does not abandon a download part-way: the transfer keeps going and the
  // progress is still there when the user comes back, or shows on the header
  // badge from anywhere in the app.

  var _downloading = false;
  var _downloadProgress = 0.0;
  File? _downloadedUpdate;
  String? _downloadError;

  bool get isDownloadingUpdate => _downloading;
  double get downloadProgress => _downloadProgress;
  File? get downloadedUpdate => _downloadedUpdate;
  String? get downloadError => _downloadError;

  Timer? _downloadPoll;

  /// Picks up a download that the foreground service may still be running, or
  /// has finished, from a previous run of the app.
  Future<void> syncBackgroundDownload() async {
    if (!Platform.isAndroid) return;
    final status = await _updates.backgroundStatus();
    switch (status.state) {
      case UpdateDownloadState.running:
        _downloading = true;
        _downloadProgress = status.progress;
        _watchBackgroundDownload();
      case UpdateDownloadState.done:
        _downloading = false;
        _downloadProgress = 1;
        _downloadedUpdate = status.file;
      case UpdateDownloadState.failed:
        _downloading = false;
        _downloadError = status.error;
      case UpdateDownloadState.idle:
        return;
    }
    notifyListeners();
  }

  /// Mirrors the service's progress into the UI while the app is open. The
  /// download itself does not depend on this timer.
  void _watchBackgroundDownload() {
    _downloadPoll?.cancel();
    _downloadPoll = Timer.periodic(const Duration(milliseconds: 600), (
      timer,
    ) async {
      final status = await _updates.backgroundStatus();
      switch (status.state) {
        case UpdateDownloadState.running:
          if ((status.progress - _downloadProgress).abs() < 0.005) return;
          _downloadProgress = status.progress;
        case UpdateDownloadState.done:
          timer.cancel();
          _downloading = false;
          _downloadProgress = 1;
          _downloadedUpdate = status.file;
        case UpdateDownloadState.failed:
          timer.cancel();
          _downloading = false;
          _downloadError = status.error ?? 'The download failed.';
        case UpdateDownloadState.idle:
          timer.cancel();
          _downloading = false;
      }
      notifyListeners();
    });
  }

  @override
  void dispose() {
    _downloadPoll?.cancel();
    downloads.removeListener(notifyListeners);
    downloads.dispose();
    super.dispose();
  }

  // --- Offline downloads ---------------------------------------------------

  /// Saves a film to the device. Live channels are not offered.
  Future<void> downloadItem(MediaItem item) =>
      downloads.enqueue(item, userAgent: _settings.userAgent);

  Future<void> retryDownload(String id) =>
      downloads.retry(id, userAgent: _settings.userAgent);

  /// The on-device copy when there is one, so playback can skip the network.
  MediaItem playableFor(MediaItem item) {
    final path = downloads.localPathFor(item.id);
    if (path == null) return item;
    return MediaItem(
      id: item.id,
      name: item.name,
      url: Uri.file(path).toString(),
      kind: item.kind,
      logo: item.logo,
      group: item.group,
      tvgId: item.tvgId,
      seriesId: item.seriesId,
    );
  }

  bool isDownloaded(String id) => downloads.localPathFor(id) != null;

  /// Fetches the pending release. Safe to call again while one is running:
  /// the second call returns the same work rather than starting a parallel
  /// download of the same file.
  ///
  /// On Android this starts a foreground service and returns immediately —
  /// the transfer continues with the app closed, and the finished file
  /// arrives through [syncBackgroundDownload] or the poll above.
  Future<File?> downloadUpdate() async {
    final release = _update;
    if (release == null) return null;
    if (_downloading) return null;
    if (_downloadedUpdate != null) return _downloadedUpdate;

    _downloading = true;
    _downloadProgress = 0;
    _downloadError = null;
    notifyListeners();

    if (Platform.isAndroid) {
      try {
        await _updates.clearBackgroundStatus();
        await _updates.startBackgroundDownload(release);
        _watchBackgroundDownload();
      } catch (e) {
        _downloading = false;
        _downloadError = e is UpdateException
            ? e.message
            : 'Could not start the download — $e';
        notifyListeners();
      }
      return null;
    }

    try {
      // Notify once per whole percent; a 90 MB file arrives in thousands of
      // chunks and rebuilding the UI for each would be pointless work.
      var lastPercent = -1;
      final file = await _updates.download(
        release,
        onProgress: (p) {
          final percent = (p * 100).round();
          if (percent == lastPercent) return;
          lastPercent = percent;
          _downloadProgress = p;
          notifyListeners();
        },
      );
      _downloadedUpdate = file;
      return file;
    } on UpdateException catch (e) {
      _downloadError = e.message;
      return null;
    } catch (e) {
      _downloadError = 'The download failed — $e';
      return null;
    } finally {
      _downloading = false;
      notifyListeners();
    }
  }

  void clearDownloadError() {
    if (_downloadError == null) return;
    _downloadError = null;
    notifyListeners();
  }

  /// Checks Xtream credentials from the add/edit form, before anything is
  /// written to disk.
  Future<XtreamAccount> verifyXtream({
    required String host,
    required String username,
    required String password,
    String? userAgent,
  }) {
    return _repository.verifyXtream(
      host,
      username,
      password,
      userAgent ?? _settings.userAgent,
    );
  }

  /// Asks the provider why a stream would not play.
  ///
  /// Worth the extra request when playback fails: the usual answer is one the
  /// stream itself cannot give. Returns null when the account is fine and the
  /// failure deserves a retry instead of a message.
  Future<String?> explainPlaybackFailure() async {
    final source = _current;
    if (source == null || source.kind != SourceKind.xtream) return null;
    final host = source.host;
    final username = source.username;
    final password = source.password;
    if (host == null || username == null || password == null) return null;

    try {
      final account = await _repository.verifyXtream(
        host,
        username,
        password,
        source.userAgent ?? _settings.userAgent,
      );
      return PlaybackDiagnosis.forAccount(account);
    } catch (_) {
      // The panel is unreachable or refused the login. The player's own
      // message is no worse than a guess here.
      return null;
    }
  }

  // --- Queries -------------------------------------------------------------

  /// Filters the catalog for the browse screen.
  List<MediaItem> query({
    required MediaKind kind,
    String? group,
    String search = '',
  }) {
    final needle = search.trim().toLowerCase();
    final source = _catalog.of(kind);
    return [
      for (final item in source)
        if ((group == null || (item.group ?? '').trim() == group) &&
            (needle.isEmpty || item.name.toLowerCase().contains(needle)))
          item,
    ];
  }

  // --- Series ---------------------------------------------------------------

  /// Episode lists already fetched this session, keyed by series id.
  final _seriesCache = <String, SeriesDetail>{};

  /// Film details already fetched this session, keyed by film id.
  final _movieCache = <String, MediaDetails>{};

  /// Name -> series, for episodes saved before they recorded which series
  /// they came from.
  Map<String, MediaItem> _seriesByName = const {};

  static String _nameKey(String name) => name.trim().toLowerCase();

  /// A name listed twice - in two qualities, say - identifies neither.
  static Map<String, MediaItem> _uniqueNames(List<MediaItem> series) {
    final byName = <String, MediaItem>{};
    final repeated = <String>{};
    for (final item in series) {
      final key = _nameKey(item.name);
      if (byName.containsKey(key)) repeated.add(key);
      byName[key] = item;
    }
    return byName..removeWhere((name, _) => repeated.contains(name));
  }

  /// Whether an episode came from the account that is loaded now. Ids are
  /// only unique within one provider. Goes by the account rather than the
  /// host, which providers move without anything else changing.
  bool _isFromCurrentAccount(MediaItem episode) {
    final username = _current?.username?.trim();
    if (username == null || username.isEmpty) return false;
    return episode.url.contains('/series/${Uri.encodeComponent(username)}/');
  }

  static final _episodeNumber = RegExp(r'^\d+\.\s+');
  static final _episodeMarker = RegExp(
    r'[\s\-–|:]+S\d{1,3}\s*E\d{1,4}\b.*$',
    caseSensitive: false,
  );

  SeriesDetail? cachedSeries(String seriesId) => _seriesCache[seriesId];

  /// The series an episode belongs to, or null for anything else, and for an
  /// episode whose series this playlist does not list.
  MediaItem? seriesFor(MediaItem item) {
    if (item.kind != MediaKind.episode || !_isFromCurrentAccount(item)) {
      return null;
    }
    final id = item.seriesId;
    if (id != null) return _index[id];
    // Panels title episodes "Series name - S01E02 - Episode name", so an
    // older entry can still be traced. Only an exact name counts.
    final name = item.name.replaceFirst(_episodeNumber, '');
    final marker = _episodeMarker.firstMatch(name);
    if (marker == null) return null;
    return _seriesByName[_nameKey(name.substring(0, marker.start))];
  }

  /// The episode of [seriesId] watched most recently, if any is remembered.
  MediaItem? lastWatchedOf(String seriesId) => _recents.firstWhereOrNull(
    (e) =>
        seriesFor(e)?.id == seriesId,
  );

  /// Fetches a series' seasons, remembering the result for this session.
  Future<SeriesDetail> loadSeries(String seriesId, {bool refresh = false}) async {
    final cached = _seriesCache[seriesId];
    if (cached != null && !refresh) return cached;
    final source = _current;
    if (source == null) {
      throw PlaylistException('No playlist is loaded.');
    }
    final detail = await _repository.seriesDetail(source, _settings, seriesId);
    // The very same source, not just the same id: an edited playlist keeps
    // its id while pointing somewhere else.
    if (identical(_current, source)) _seriesCache[seriesId] = detail;
    return detail;
  }

  /// Makes sure [zapListFor] can answer for an episode that was opened on its
  /// own, from the history or a download, rather than from its series.
  Future<void> loadEpisodesAround(MediaItem episode) async {
    final id = seriesFor(episode)?.id;
    if (id != null) await loadSeries(id);
  }

  /// Plot, cast, year and so on for a film, remembered for this session.
  Future<MediaDetails> loadMovieDetails(MediaItem movie) async {
    final cached = _movieCache[movie.id];
    if (cached != null) return cached;
    final source = _current;
    if (source == null) return const MediaDetails();
    final details = await _repository.movieDetails(source, _settings, movie.id);
    if (identical(_current, source)) _movieCache[movie.id] = details;
    return details;
  }
  /// Channels adjacent to [item] within its own group, for next/previous
  /// zapping in the player.
  List<MediaItem> zapListFor(MediaItem item) {
    // An episode's neighbours are the rest of its series, in order — which is
    // what "next" should mean while watching one.
    if (item.kind == MediaKind.episode) {
      final detail = _seriesCache[seriesFor(item)?.id];
      final episodes = detail?.allEpisodes ?? const <MediaItem>[];
      return episodes.any((e) => e.id == item.id) ? episodes : [item];
    }
    final pool = _catalog.of(item.kind);
    final group = (item.group ?? '').trim();
    if (group.isEmpty) return pool;
    final inGroup = pool.where((e) => (e.group ?? '').trim() == group).toList();
    return inGroup.length > 1 ? inGroup : pool;
  }
}

extension _FirstWhereOrNull<T> on List<T> {
  T? firstWhereOrNull(bool Function(T) test) {
    for (final element in this) {
      if (test(element)) return element;
    }
    return null;
  }
}
