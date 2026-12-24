/// Core data model: playlist sources and the media they expose.
library;

/// How a playlist is obtained.
enum SourceKind {
  /// A plain M3U/M3U8 playlist, either over HTTP or from a local file.
  m3u,

  /// An Xtream Codes panel, queried through `player_api.php`.
  xtream,
}

/// What a catalog entry is. Live items have no meaningful duration, so the
/// player hides the seek bar for them.
///
/// [series] is the odd one out: it is a folder, not something to play. It
/// carries no URL, so [MediaItem.isPlayable] is false for it, and opening one
/// fetches its seasons. The [episode]s inside behave like films.
enum MediaKind { live, movie, series, episode }

/// How the browse screen lays items out. Channels read better as a dense list,
/// films as posters, but which one is wanted differs per person and per
/// playlist, so it is a setting rather than a rule.
enum ViewMode {
  list,
  grid;

  ViewMode get other => this == ViewMode.list ? ViewMode.grid : ViewMode.list;
}

/// How much decoding work to trade away for smooth playback.
///
/// A weak device — a car head unit especially — cannot decode a 4K stream in
/// real time, and stutters even on a file already saved to it. Skipping work
/// the picture barely misses is what makes those devices watchable.
enum PlaybackProfile {
  quality('Full quality', 'Decode everything. For a capable device.'),
  balanced(
    'Balanced',
    'Drops a frame rather than falling behind. A good default.',
  ),
  smooth(
    'Smooth on weak devices',
    'Skips filtering and non-key frames, and scales cheaply. Softer picture, '
        'far fewer stutters — for car screens and older TV boxes.',
  );

  const PlaybackProfile(this.label, this.description);
  final String label;
  final String description;
}

/// How decoded frames reach the screen on Android.
enum VideoOutput {
  /// What media_kit picks by default: `mediacodec-copy`. The decoder hands
  /// frames back to memory, which are then uploaded to the GPU. Flexible —
  /// subtitles and filters work — but that round trip costs more than the
  /// decoding itself on a weak device.
  auto('Standard', 'Works everywhere. Subtitles and filters all available.'),

  /// `mediacodec_embed`: the decoder writes straight to the display surface,
  /// with no copy back to memory at all. Much lighter on a car head unit or
  /// an old TV box; rendered subtitles may not appear.
  direct(
    'Direct to screen',
    'Skips copying every frame through memory. Much lighter on weak devices '
        '— try this if the picture stutters. Subtitles may not show.',
  );

  const VideoOutput(this.label, this.description);
  final String label;
  final String description;
}

/// Which player decodes and draws the picture on Android.
///
/// Why there are two: a car head unit that stutters badly here plays the same
/// 1080p channel without a fault in a native Android IPTV app. Opening one of
/// those up settles why — ExoPlayer, MediaCodec and a SurfaceView, and no
/// libmpv anywhere. mpv on Android has to hand every frame to Flutter as a
/// texture; ExoPlayer on a surface hands it to the display controller, which
/// on a weak SoC is the whole difference.
enum PlayerEngine {
  /// libmpv, through media_kit. Every codec, every track, every tuning knob,
  /// and the only engine on Windows.
  mpv(
    'mpv (default)',
    'Widest format support, full track and buffer control. Best on a phone, '
        'a TV box or a PC.',
  ),

  /// Android's own ExoPlayer, drawing into a SurfaceView.
  native(
    'Android native',
    'What the IPTV apps built for car screens use. The picture goes straight '
        'to the display with no copy through Flutter — try this if playback '
        'stutters on a head unit.',
  );

  const PlayerEngine(this.label, this.description);
  final String label;
  final String description;
}

/// The container used when building Xtream live URLs. Panels differ in which
/// one they serve reliably, so this is user-switchable.
enum LiveContainer {
  ts,
  hls;

  String get extension => this == LiveContainer.ts ? 'ts' : 'm3u8';
  String get label => this == LiveContainer.ts ? 'MPEG-TS (.ts)' : 'HLS (.m3u8)';
}

/// A configured playlist. One app can hold several and switch between them.
class PlaylistSource {
  const PlaylistSource({
    required this.id,
    required this.name,
    required this.kind,
    this.url,
    this.isLocalFile = false,
    this.host,
    this.username,
    this.password,
    this.epgUrl,
    this.userAgent,
  });

  final String id;
  final String name;
  final SourceKind kind;

  /// M3U only: the playlist URL, or an absolute path when [isLocalFile].
  final String? url;
  final bool isLocalFile;

  /// Xtream only: panel origin (`http://host:port`) and credentials.
  final String? host;
  final String? username;
  final String? password;

  /// Optional XMLTV guide URL, used for the channel guide.
  final String? epgUrl;

  /// Sent as `User-Agent` on both playlist and stream requests. Some providers
  /// reject the default Dart agent.
  final String? userAgent;

  PlaylistSource copyWith({
    String? name,
    String? url,
    bool? isLocalFile,
    String? host,
    String? username,
    String? password,
    String? epgUrl,
    String? userAgent,
  }) {
    return PlaylistSource(
      id: id,
      name: name ?? this.name,
      kind: kind,
      url: url ?? this.url,
      isLocalFile: isLocalFile ?? this.isLocalFile,
      host: host ?? this.host,
      username: username ?? this.username,
      password: password ?? this.password,
      epgUrl: epgUrl ?? this.epgUrl,
      userAgent: userAgent ?? this.userAgent,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'kind': kind.name,
    'url': url,
    'isLocalFile': isLocalFile,
    'host': host,
    'username': username,
    'password': password,
    'epgUrl': epgUrl,
    'userAgent': userAgent,
  };

  static PlaylistSource fromJson(Map<String, dynamic> json) {
    return PlaylistSource(
      id: json['id'] as String,
      name: json['name'] as String? ?? 'Playlist',
      kind: SourceKind.values.firstWhere(
        (k) => k.name == json['kind'],
        orElse: () => SourceKind.m3u,
      ),
      url: json['url'] as String?,
      isLocalFile: json['isLocalFile'] as bool? ?? false,
      host: json['host'] as String?,
      username: json['username'] as String?,
      password: json['password'] as String?,
      epgUrl: json['epgUrl'] as String?,
      userAgent: json['userAgent'] as String?,
    );
  }
}

/// A single playable entry: one live channel or one movie.
class MediaItem {
  const MediaItem({
    required this.id,
    required this.name,
    required this.url,
    required this.kind,
    this.logo,
    this.group,
    this.tvgId,
    this.seriesId,
    this.httpHeaders = const {},
  });

  /// Stable across reloads of the same playlist, so favourites survive a
  /// refresh. Derived from the provider's own id when there is one.
  final String id;
  final String name;
  final String url;
  final MediaKind kind;
  final String? logo;
  final String? group;

  /// XMLTV channel id, used to match guide data.
  final String? tvgId;

  /// For an [MediaKind.episode] only: the id of the series it belongs to.
  /// Lets an episode opened on its own — from Recent, or a favourite — pull
  /// its series back so next/previous walk the rest of the run.
  final String? seriesId;

  /// Per-item headers (`User-Agent`, `Referer`) parsed from `#EXTVLCOPT`.
  final Map<String, String> httpHeaders;

  /// Stands in for an entry saved before the whole item was stored: it keeps
  /// the id alive so the favourite is not dropped, and is replaced the first
  /// time a catalog containing that id loads. It has no URL, so it is never
  /// offered for playback as-is.
  factory MediaItem.placeholder(String id) =>
      MediaItem(id: id, name: id, url: '', kind: MediaKind.live);

  bool get isPlayable => url.isNotEmpty;

  /// Whether a place in it is worth remembering. Films and episodes both run
  /// from a beginning to an end; a live channel does not, and a series is a
  /// folder.
  bool get hasPosition =>
      kind == MediaKind.movie || kind == MediaKind.episode;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'kind': kind.name,
    'logo': logo,
    'group': group,
    'tvgId': tvgId,
    if (seriesId != null) 'seriesId': seriesId,
    if (httpHeaders.isNotEmpty) 'httpHeaders': httpHeaders,
  };

  static MediaItem fromJson(Map<String, dynamic> json) {
    return MediaItem(
      id: json['id'] as String,
      name: json['name'] as String,
      url: json['url'] as String,
      kind: MediaKind.values.firstWhere(
        (k) => k.name == json['kind'],
        orElse: () => MediaKind.live,
      ),
      logo: json['logo'] as String?,
      group: json['group'] as String?,
      tvgId: json['tvgId'] as String?,
      seriesId: json['seriesId'] as String?,
      httpHeaders:
          (json['httpHeaders'] as Map?)?.cast<String, String>() ?? const {},
    );
  }
}

/// Everything a source exposes, after parsing.
class Catalog {
  const Catalog({
    this.live = const [],
    this.movies = const [],
    this.series = const [],
    this.epgUrl,
    this.fetchedAt,
  });

  final List<MediaItem> live;
  final List<MediaItem> movies;

  /// Series entries only — the folders. Their episodes are fetched when one is
  /// opened: a provider with thousands of series holds far more episodes than
  /// channels and films together, and nobody browses more than a few.
  final List<MediaItem> series;

  /// Guide URL advertised by the playlist (`url-tvg`) or configured by hand.
  final String? epgUrl;
  final DateTime? fetchedAt;

  bool get isEmpty => live.isEmpty && movies.isEmpty && series.isEmpty;
  int get total => live.length + movies.length + series.length;

  /// The entries of one kind. An episode belongs to no catalog list of its
  /// own — it is reached through its series — so it reads as empty here.
  List<MediaItem> of(MediaKind kind) => switch (kind) {
    MediaKind.live => live,
    MediaKind.movie => movies,
    MediaKind.series => series,
    MediaKind.episode => const [],
  };

  /// Distinct group names in playlist order, for the category sidebar.
  List<String> groupsOf(MediaKind kind) {
    final seen = <String>{};
    final out = <String>[];
    for (final item in of(kind)) {
      final g = (item.group ?? '').trim();
      if (g.isEmpty || !seen.add(g)) continue;
      out.add(g);
    }
    out.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return out;
  }

  Map<String, dynamic> toJson() => {
    'live': live.map((e) => e.toJson()).toList(),
    'movies': movies.map((e) => e.toJson()).toList(),
    'series': series.map((e) => e.toJson()).toList(),
    'epgUrl': epgUrl,
    'fetchedAt': fetchedAt?.toIso8601String(),
  };

  static Catalog fromJson(Map<String, dynamic> json) {
    List<MediaItem> read(String key) =>
        ((json[key] as List?) ?? const [])
            .cast<Map<String, dynamic>>()
            .map(MediaItem.fromJson)
            .toList();
    return Catalog(
      live: read('live'),
      movies: read('movies'),
      // Absent from catalogs written before series existed, which read as an
      // empty list rather than failing the whole file.
      series: read('series'),
      epgUrl: json['epgUrl'] as String?,
      fetchedAt: DateTime.tryParse(json['fetchedAt'] as String? ?? ''),
    );
  }
}

/// One season of a series, with its episodes in the order they air.
class SeriesSeason {
  const SeriesSeason({
    required this.number,
    required this.name,
    required this.episodes,
  });

  final int number;
  final String name;

  /// [MediaKind.episode] items, each playable on its own.
  final List<MediaItem> episodes;
}

/// What the provider knows about a film or a series beyond its name, shown
/// before it is played. Any of it may be missing: panels fill these in from a
/// public database, and plenty of titles were never matched.
class MediaDetails {
  const MediaDetails({
    this.plot,
    this.cover,
    this.genre,
    this.cast,
    this.director,
    this.year,
    this.rating,
    this.duration,
  });

  final String? plot;
  final String? cover;
  final String? genre;
  final String? cast;
  final String? director;
  final String? year;

  /// Out of ten.
  final double? rating;

  /// Films only; a series has one per episode.
  final Duration? duration;
}

/// What a series expands into when it is opened.
///
/// Fetched on demand rather than stored with the catalog: a panel with a few
/// thousand series holds more episodes than its channels and films together,
/// and nobody browses more than a handful.
class SeriesDetail {
  const SeriesDetail({
    required this.seriesId,
    required this.seasons,
    this.about = const MediaDetails(),
  });

  final String seriesId;
  final List<SeriesSeason> seasons;
  final MediaDetails about;

  String? get plot => about.plot;
  String? get cover => about.cover;

  bool get isEmpty => seasons.every((s) => s.episodes.isEmpty);
  int get episodeCount =>
      seasons.fold(0, (count, season) => count + season.episodes.length);

  /// Every episode in order, which is what "play next" walks.
  List<MediaItem> get allEpisodes => [
    for (final season in seasons) ...season.episodes,
  ];
}

/// App-wide preferences.
class Settings {
  const Settings({
    this.liveContainer = LiveContainer.ts,
    this.userAgent = defaultUserAgent,
    this.lastSourceId,
    this.lastPlayedId,
    this.hardwareDecoding = true,
    this.bufferMegabytes = 32,
    this.liveView = ViewMode.list,
    this.movieView = ViewMode.grid,
    this.resumePlayback = true,
    this.skipSeconds = 10,
    this.bufferAheadSeconds = 30,
    this.playbackProfile = PlaybackProfile.balanced,
    this.videoOutput = VideoOutput.auto,
    this.playerEngine = PlayerEngine.mpv,
    this.releaseOnBackground = true,
  });

  /// Offered in the settings screen for the double-tap skip.
  static const skipChoices = [5, 10, 15, 30];

  /// How far ahead to read, in seconds. A film can genuinely be read minutes
  /// ahead; a live stream only as fast as the server sends, so the larger
  /// values mostly help on demand.
  static const bufferAheadChoices = [10, 30, 60, 120, 300];

  /// Many providers key off a known player agent; this is the common default.
  static const defaultUserAgent =
      'VLC/3.0.20 LibVLC/3.0.20';

  final LiveContainer liveContainer;
  final String userAgent;
  final String? lastSourceId;
  final String? lastPlayedId;
  final bool hardwareDecoding;
  final int bufferMegabytes;

  /// Layout chosen per section, so channels and films can differ.
  final ViewMode liveView;
  final ViewMode movieView;

  /// Whether a film reopens where it was left off.
  final bool resumePlayback;

  /// How far one double-tap, or one arrow-key press, moves the playhead.
  final int skipSeconds;

  Duration get skip => Duration(seconds: skipSeconds);

  /// Seconds of video to keep ahead of the playhead, so a dip in the
  /// connection is ridden out instead of stopping playback.
  final int bufferAheadSeconds;

  /// How much decoding work to trade away for smooth playback.
  final PlaybackProfile playbackProfile;

  /// How decoded frames reach the screen. Android only.
  final VideoOutput videoOutput;

  /// Which player decodes and draws. Android only; Windows is always mpv.
  final PlayerEngine playerEngine;

  /// Whether leaving the app stops the stream and hands the provider's
  /// connection back.
  ///
  /// On by default, because most IPTV accounts allow one or two simultaneous
  /// connections and they are counted across every device. An app left open
  /// in the background holds one, which is enough to refuse every other
  /// screen on the account.
  final bool releaseOnBackground;

  /// Bytes to allow the demuxer, derived from the readahead at a generous
  /// 6 Mbps and capped at 512 MB. Without raising this, the seconds target is
  /// ignored — mpv stops reading when either limit is reached.
  int get bufferAheadBytes {
    const bytesPerSecond = 6 * 1024 * 1024 ~/ 8;
    final wanted = bufferAheadSeconds * bytesPerSecond;
    const floor = 32 * 1024 * 1024;
    const ceiling = 512 * 1024 * 1024;
    return wanted.clamp(floor, ceiling);
  }

  ViewMode viewFor(MediaKind kind) =>
      kind == MediaKind.live ? liveView : movieView;

  Settings copyWith({
    LiveContainer? liveContainer,
    String? userAgent,
    String? lastSourceId,
    String? lastPlayedId,
    bool? hardwareDecoding,
    int? bufferMegabytes,
    ViewMode? liveView,
    ViewMode? movieView,
    bool? resumePlayback,
    int? skipSeconds,
    int? bufferAheadSeconds,
    PlaybackProfile? playbackProfile,
    VideoOutput? videoOutput,
    PlayerEngine? playerEngine,
    bool? releaseOnBackground,
  }) {
    return Settings(
      liveContainer: liveContainer ?? this.liveContainer,
      userAgent: userAgent ?? this.userAgent,
      lastSourceId: lastSourceId ?? this.lastSourceId,
      lastPlayedId: lastPlayedId ?? this.lastPlayedId,
      hardwareDecoding: hardwareDecoding ?? this.hardwareDecoding,
      bufferMegabytes: bufferMegabytes ?? this.bufferMegabytes,
      liveView: liveView ?? this.liveView,
      movieView: movieView ?? this.movieView,
      resumePlayback: resumePlayback ?? this.resumePlayback,
      skipSeconds: skipSeconds ?? this.skipSeconds,
      bufferAheadSeconds: bufferAheadSeconds ?? this.bufferAheadSeconds,
      playbackProfile: playbackProfile ?? this.playbackProfile,
      videoOutput: videoOutput ?? this.videoOutput,
      playerEngine: playerEngine ?? this.playerEngine,
      releaseOnBackground: releaseOnBackground ?? this.releaseOnBackground,
    );
  }

  Map<String, dynamic> toJson() => {
    'liveContainer': liveContainer.name,
    'userAgent': userAgent,
    'lastSourceId': lastSourceId,
    'lastPlayedId': lastPlayedId,
    'hardwareDecoding': hardwareDecoding,
    'bufferMegabytes': bufferMegabytes,
    'liveView': liveView.name,
    'movieView': movieView.name,
    'resumePlayback': resumePlayback,
    'skipSeconds': skipSeconds,
    'bufferAheadSeconds': bufferAheadSeconds,
    'playbackProfile': playbackProfile.name,
    'videoOutput': videoOutput.name,
    'playerEngine': playerEngine.name,
    'releaseOnBackground': releaseOnBackground,
  };

  static Settings fromJson(Map<String, dynamic> json) {
    ViewMode view(String key, ViewMode fallback) => ViewMode.values.firstWhere(
      (v) => v.name == json[key],
      orElse: () => fallback,
    );
    return Settings(
      liveContainer: LiveContainer.values.firstWhere(
        (c) => c.name == json['liveContainer'],
        orElse: () => LiveContainer.ts,
      ),
      userAgent: json['userAgent'] as String? ?? defaultUserAgent,
      lastSourceId: json['lastSourceId'] as String?,
      lastPlayedId: json['lastPlayedId'] as String?,
      hardwareDecoding: json['hardwareDecoding'] as bool? ?? true,
      bufferMegabytes: json['bufferMegabytes'] as int? ?? 32,
      liveView: view('liveView', ViewMode.list),
      movieView: view('movieView', ViewMode.grid),
      resumePlayback: json['resumePlayback'] as bool? ?? true,
      skipSeconds: (json['skipSeconds'] as num?)?.toInt() ?? 10,
      bufferAheadSeconds:
          (json['bufferAheadSeconds'] as num?)?.toInt() ?? 30,
      playbackProfile: PlaybackProfile.values.firstWhere(
        (p) => p.name == json['playbackProfile'],
        orElse: () => PlaybackProfile.balanced,
      ),
      videoOutput: VideoOutput.values.firstWhere(
        (v) => v.name == json['videoOutput'],
        orElse: () => VideoOutput.auto,
      ),
      playerEngine: PlayerEngine.values.firstWhere(
        (e) => e.name == json['playerEngine'],
        orElse: () => PlayerEngine.mpv,
      ),
      releaseOnBackground: json['releaseOnBackground'] as bool? ?? true,
    );
  }
}

/// Where a saved-for-offline item is in its transfer.
enum DownloadState { queued, running, completed, failed }

/// A film kept on the device so it plays with no network — on a flight, or
/// anywhere the connection is not worth trusting.
class DownloadRecord {
  const DownloadRecord({
    required this.item,
    required this.path,
    this.state = DownloadState.queued,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.error,
    this.completedAt,
  });

  final MediaItem item;

  /// Absolute path to the finished file. While it is still arriving the bytes
  /// live beside it under the same name with `.part` appended.
  final String path;
  final DownloadState state;
  final int receivedBytes;
  final int totalBytes;
  final String? error;
  final DateTime? completedAt;

  bool get isComplete => state == DownloadState.completed;
  bool get isActive =>
      state == DownloadState.queued || state == DownloadState.running;

  /// 0..1, or 0 while the size is still unknown.
  double get fraction => totalBytes <= 0
      ? 0
      : (receivedBytes / totalBytes).clamp(0.0, 1.0);

  DownloadRecord copyWith({
    DownloadState? state,
    int? receivedBytes,
    int? totalBytes,
    String? error,
    DateTime? completedAt,
    bool clearError = false,
  }) {
    return DownloadRecord(
      item: item,
      path: path,
      state: state ?? this.state,
      receivedBytes: receivedBytes ?? this.receivedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      error: clearError ? null : (error ?? this.error),
      completedAt: completedAt ?? this.completedAt,
    );
  }

  Map<String, dynamic> toJson() => {
    'item': item.toJson(),
    'path': path,
    'state': state.name,
    'receivedBytes': receivedBytes,
    'totalBytes': totalBytes,
    'error': error,
    'completedAt': completedAt?.toIso8601String(),
  };

  static DownloadRecord fromJson(Map<String, dynamic> json) {
    return DownloadRecord(
      item: MediaItem.fromJson(
        (json['item'] as Map).cast<String, dynamic>(),
      ),
      path: json['path'] as String? ?? '',
      // Anything caught mid-transfer by a restart is resumable, not running.
      state: switch (json['state']) {
        'completed' => DownloadState.completed,
        'failed' => DownloadState.failed,
        _ => DownloadState.queued,
      },
      receivedBytes: (json['receivedBytes'] as num?)?.toInt() ?? 0,
      totalBytes: (json['totalBytes'] as num?)?.toInt() ?? 0,
      error: json['error'] as String?,
      completedAt: DateTime.tryParse(json['completedAt'] as String? ?? ''),
    );
  }
}

/// How far into a film or an episode the viewer got. Live channels have no
/// meaningful position; see [MediaItem.hasPosition].
class WatchProgress {
  const WatchProgress({required this.position, required this.duration});

  final Duration position;
  final Duration duration;

  /// 0..1, used to draw the bar across a poster.
  double get fraction => duration.inMilliseconds <= 0
      ? 0
      : (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);

  /// Below this there is nothing worth resuming; above it the film is
  /// effectively finished and should start over.
  static const minimum = Duration(seconds: 20);
  static const tailMargin = Duration(seconds: 45);

  bool get isResumable =>
      position >= minimum &&
      duration > Duration.zero &&
      position < duration - tailMargin;

  Map<String, dynamic> toJson() => {
    'position': position.inSeconds,
    'duration': duration.inSeconds,
  };

  static WatchProgress fromJson(Map<String, dynamic> json) => WatchProgress(
    position: Duration(seconds: (json['position'] as num?)?.toInt() ?? 0),
    duration: Duration(seconds: (json['duration'] as num?)?.toInt() ?? 0),
  );
}

/// Details reported by an Xtream panel after a successful login.
class XtreamAccount {
  const XtreamAccount({
    required this.username,
    required this.status,
    this.expiresAt,
    this.maxConnections,
    this.activeConnections,
    this.serverName,
  });

  final String username;
  final String status;
  final DateTime? expiresAt;
  final int? maxConnections;
  final int? activeConnections;
  final String? serverName;
}
