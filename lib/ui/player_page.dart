import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:provider/provider.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../data/exo_engine.dart';
import '../data/models.dart';
import '../state/app_state.dart';
import 'theme.dart';
import 'widgets/common.dart';
import 'widgets/window_chrome.dart';

/// Full-screen playback with its own controls. One [Player] is kept alive for
/// the whole visit, so zapping between channels reuses the decoder.
class PlayerPage extends StatefulWidget {
  const PlayerPage({super.key, required this.item});

  final MediaItem item;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> with WidgetsBindingObserver {
  /// Players on screen, so one that is closing does not hand the connection
  /// to the downloads after another has already opened.
  static var _openPlayers = 0;

  static const _hideDelay = Duration(milliseconds: 3500);

  /// How long the skip indicator stays up. Another double-tap inside this
  /// window adds to the same burst instead of starting a new one, which is
  /// what makes repeated taps feel like one continuous scrub.
  static const _burstWindow = Duration(milliseconds: 900);

  // Exactly one engine is live, decided by [Settings.playerEngine]. Off
  // Android there is only mpv. Everything above these two — every control,
  // overlay and list — is the same either way.
  Player? _mpv;
  VideoController? _mpvController;
  ExoEngine? _exo;

  final _subscriptions = <StreamSubscription<Object?>>[];
  final _focus = FocusNode();

  late final AppState _app;
  late MediaItem _item;
  Timer? _hideTimer;
  Timer? _progressTimer;

  /// Set when a film has a saved position; applied once the duration is known,
  /// because seeking before that is ignored.
  Duration? _pendingResume;

  // Double-tap skip, YouTube style: the running total for the current burst,
  // which side it is on, and whether the indicator is showing.
  Timer? _burstTimer;
  var _burstSeconds = 0;
  var _burstForward = true;
  var _burstVisible = false;
  Offset? _lastTapPosition;
  PointerDeviceKind? _lastTapKind;

  // The channel list that slides over the video. It keeps its own hide timer:
  // a longer one than the controls, because reading a list takes longer than
  // glancing at a progress bar.
  static const _listHideDelay = Duration(seconds: 9);
  Timer? _listTimer;
  var _listVisible = false;
  final _listScroll = ScrollController();

  // What the decoder is actually doing, shown by the playback-info overlay.
  // Dropped frames climbing while the picture stutters is the proof that the
  // device cannot keep up, as opposed to the connection.
  var _statsVisible = false;
  String? _hwdec;
  String? _codec;
  var _droppedVo = 0;
  var _droppedDecoder = 0;

  /// The picture's own size, whichever engine reported it.
  int? get _pictureWidth {
    final exo = _exo;
    if (exo != null) return exo.width == 0 ? null : exo.width;
    return _mpv?.state.width;
  }

  int? get _pictureHeight {
    final exo = _exo;
    if (exo != null) return exo.height == 0 ? null : exo.height;
    return _mpv?.state.height;
  }

  var _controlsVisible = true;
  var _playing = false;
  var _buffering = true;
  var _fullscreen = false;
  var _muted = false;
  double _volume = 100;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  late Tracks _tracks;
  late Track _activeTrack;
  String? _error;

  bool get _isLive => _item.kind == MediaKind.live;

  @override
  void initState() {
    super.initState();
    _app = context.read<AppState>();
    _item = widget.item;

    final settings = _app.settings;
    if (_useExo(settings)) {
      final exo = ExoEngine();
      _exo = exo;
      _tracks = const Tracks();
      _activeTrack = const Track();
      exo.create(
        bufferAheadSeconds: settings.bufferAheadSeconds,
        bufferAheadBytes: settings.bufferAheadBytes,
      );
    } else {
      final player = Player(
        configuration: PlayerConfiguration(
          title: 'My TV',
          // Live streams stall on small buffers; this is the main knob that
          // decides how well a flaky provider plays.
          bufferSize: settings.bufferMegabytes * 1024 * 1024,
          logLevel: MPVLogLevel.error,
        ),
      );
      _mpv = player;
      _mpvController = VideoController(
        player,
        configuration: _videoConfig(settings),
      );
      _tracks = player.state.tracks;
      _activeTrack = player.state.track;
      _volume = player.state.volume;
    }

    // A provider that allows one connection at a time gives it to whichever
    // asks first, so a running download would leave nothing to play with.
    _openPlayers++;
    _app.downloads.suspendForPlayback();
    WidgetsBinding.instance.addObserver(this);

    _listen();
    _applyNativeOptions(settings);
    _open(_item);
    WakelockPlus.enable();
    _restartHideTimer();

    // Films remember where they were left off; the timer keeps that current
    // so a crash or a force-quit still leaves a usable position.
    _progressTimer = Timer.periodic(
      const Duration(seconds: 5),
      // Only while it moves: a stream that has been let go reports position
      // zero, which would erase the real one.
      (_) {
        if (_playing) _recordProgress();
      },
    );
  }

  void _recordProgress() {
    if (!_positionIsReal) return;
    _app.saveProgress(_item, _position, _duration);
  }

  /// Whether the position is worth keeping. In the first moments it is not:
  /// the seek to the saved place has yet to land, and storing the zero that
  /// stands in for it would erase that place. A dropped stream looks the same.
  bool get _positionIsReal =>
      _item.hasPosition &&
      !_released &&
      _pendingResume == null &&
      _duration > Duration.zero &&
      _position >= WatchProgress.minimum;

  /// Decides how decoded frames reach the screen.
  ///
  /// The default on Android is `mediacodec-copy`: hardware decodes, then every
  /// frame is copied back to memory and uploaded to the GPU. On a head unit
  /// that round trip costs more than the decoding — a 1080p H.264 stream was
  /// dropping about a thousand frames with hardware decoding active, and more
  /// at output than at decode, which points at the path to the screen rather
  /// than the decoder. Direct output writes straight to the display surface
  /// and skips the copy entirely.
  VideoControllerConfiguration _videoConfig(Settings settings) {
    final direct =
        !kIsWeb &&
        Platform.isAndroid &&
        settings.videoOutput == VideoOutput.direct;

    if (direct) {
      return const VideoControllerConfiguration(
        vo: 'mediacodec_embed',
        hwdec: 'mediacodec',
        enableHardwareAcceleration: true,
      );
    }

    // Rendering below the picture's own resolution is the cheapest saving
    // there is, but only off Android: media_kit's Android controller refuses
    // setSize outright, so a scale here would be silently ignored.
    final scalable = !kIsWeb && !Platform.isAndroid;
    return VideoControllerConfiguration(
      enableHardwareAcceleration: settings.hardwareDecoding,
      scale: scalable && settings.playbackProfile == PlaybackProfile.smooth
          ? 0.7
          : 1.0,
    );
  }

  /// ExoPlayer only exists on Android; everywhere else mpv is the only engine.
  static bool _useExo(Settings settings) =>
      !kIsWeb &&
      Platform.isAndroid &&
      settings.playerEngine == PlayerEngine.native;

  // --- One set of commands, either engine ------------------------------------

  void _cmdPlayOrPause() {
    _exo?.playOrPause();
    _mpv?.playOrPause();
  }

  void _cmdSeek(Duration position) {
    _exo?.seek(position);
    _mpv?.seek(position);
  }

  void _cmdVolume(double percent) {
    _exo?.setVolume(percent);
    _mpv?.setVolume(percent);
  }

  Future<void> _cmdOpen(String url, Map<String, String> headers) async {
    final exo = _exo;
    if (exo != null) {
      await exo.open(url, headers: headers, startAt: _pendingResume);
      // ExoPlayer takes the start position with the stream rather than after
      // it, so the resume is already done by the time it plays.
      _pendingResume = null;
      return;
    }
    final player = _mpv;
    if (player == null) return;
    final id = _openId;
    _opening = true;
    await player.open(Media(url, httpHeaders: headers));
    if (!mounted || id != _openId) return;
    _opening = false;
    // A file on the device can report its length before this line.
    _applyPendingResume(player.state.duration);
  }

  /// Counts deliberate opens, so an answer about one item is not applied to
  /// the next.
  var _openId = 0;

  /// While true, a length that arrives may still be the previous item's, and
  /// must not use up this one's saved place.
  var _opening = false;

  void _listen() {
    final exo = _exo;
    if (exo != null) {
      _subscriptions.addAll([
        exo.playingStream.listen((v) {
          if (!mounted) return;
          setState(() {
            _playing = v;
            if (v && _reconnecting) {
              _reconnecting = false;
              _retries = 0;
            }
          });
        }),
        exo.bufferingStream.listen((v) {
          if (mounted) setState(() => _buffering = v);
        }),
        exo.positionStream.listen((v) {
          if (mounted) setState(() => _position = v);
        }),
        exo.durationStream.listen((v) {
          if (!mounted) return;
          setState(() => _duration = v);
          _applyPendingResume(v);
        }),
        exo.tracksStream.listen((v) {
          if (mounted) setState(() => _tracks = v);
        }),
        exo.trackStream.listen((v) {
          if (mounted) setState(() => _activeTrack = v);
        }),
        exo.errorStream.listen(_onStreamError),
      ]);
      // The decoder figures arrive with every position tick, so the overlay
      // follows them without a second subscription.
      _subscriptions.add(
        exo.positionStream.listen((_) {
          if (!mounted || !_statsVisible) return;
          setState(() {
            _hwdec = exo.decoder;
            _codec = exo.codec;
            // ExoPlayer counts frames dropped on the way out; it has no
            // separate figure for ones the decoder skipped.
            _droppedVo = exo.droppedFrames;
          });
        }),
      );
      return;
    }

    final player = _mpv!;
    _subscriptions.addAll([
      player.stream.playing.listen((v) {
        if (mounted) setState(() => _playing = v);
      }),
      player.stream.completed.listen((v) {
        if (v) _onEnded();
      }),
      player.stream.buffering.listen((v) {
        if (mounted) setState(() => _buffering = v);
      }),
      player.stream.position.listen((v) {
        if (!mounted) return;
        setState(() {
          _position = v;
          // Pictures are back, so the retry budget is spent no longer. mpv
          // says "playing" as soon as it is asked to, connected or not; only
          // a moving position means it worked.
          if (_reconnecting && _reopened && v > Duration.zero) {
            _reconnecting = false;
            _retries = 0;
          }
        });
      }),
      player.stream.duration.listen((v) {
        if (!mounted) return;
        setState(() => _duration = v);
        if (!_opening) _applyPendingResume(v);
      }),
      player.stream.volume.listen((v) {
        // Muting is volume zero; keeping that would forget where to return.
        if (mounted && !_muted) setState(() => _volume = v);
      }),
      player.stream.tracks.listen((v) {
        if (mounted) setState(() => _tracks = v);
      }),
      player.stream.track.listen((v) {
        if (mounted) setState(() => _activeTrack = v);
      }),
      player.stream.error.listen(_onStreamError),
    ]);
  }

  /// mpv options that are not exposed through [PlayerConfiguration] but matter
  /// for IPTV: a sane network timeout and the provider's expected User-Agent.
  Future<void> _applyNativeOptions(Settings settings) async {
    final platform = _mpv?.platform;
    if (platform is! NativePlayer) return;
    try {
      await platform.setProperty('network-timeout', '20');
      await platform.setProperty('user-agent', settings.userAgent);

      // Read ahead of the playhead so a dip in the connection is ridden out
      // instead of stopping playback. Both limits matter: mpv stops reading
      // when either the seconds or the bytes target is reached, so raising
      // one without the other does nothing.
      await platform.setProperty('cache', 'yes');
      await platform.setProperty(
        'demuxer-readahead-secs',
        '${settings.bufferAheadSeconds}',
      );
      await platform.setProperty(
        'cache-secs',
        '${settings.bufferAheadSeconds}',
      );
      await platform.setProperty(
        'demuxer-max-bytes',
        '${settings.bufferAheadBytes}',
      );
      // Enough behind the playhead to step back without refetching.
      await platform.setProperty(
        'demuxer-max-back-bytes',
        '${16 * 1024 * 1024}',
      );

      // Fill a little before starting, so playback does not begin on empty.
      await platform.setProperty('cache-pause-initial', 'yes');
      await platform.setProperty('cache-pause-wait', '2');

      await _applyProfile(platform, settings.playbackProfile);
      await _observeStats(platform);
    } catch (_) {
      // Non-fatal: these are tuning hints, not requirements.
    }
  }

  /// Trades decoding work for smoothness.
  ///
  /// A car head unit cannot decode 4K in real time — it stutters even on a
  /// file already on the device, which is what rules the network out. These
  /// are the knobs that buy the most throughput for the least visible loss:
  /// the loop filter is expensive and its absence is subtle, and a dropped
  /// non-reference frame is cheaper than falling behind.
  Future<void> _applyProfile(
    NativePlayer platform,
    PlaybackProfile profile,
  ) async {
    switch (profile) {
      case PlaybackProfile.quality:
        await platform.setProperty('framedrop', 'vo');
        await platform.setProperty('vd-lavc-skiploopfilter', 'no');
        await platform.setProperty('vd-lavc-skipframe', 'no');
        await platform.setProperty('vd-lavc-fast', 'no');

      case PlaybackProfile.balanced:
        await platform.setProperty('framedrop', 'decoder+vo');
        await platform.setProperty('vd-lavc-skiploopfilter', 'nonref');
        await platform.setProperty('vd-lavc-skipframe', 'no');
        await platform.setProperty('vd-lavc-fast', 'yes');

      case PlaybackProfile.smooth:
        await platform.setProperty('framedrop', 'decoder+vo');
        // Skipping the loop filter outright is the single biggest saving on
        // H.264 and HEVC; it softens edges and nothing more.
        await platform.setProperty('vd-lavc-skiploopfilter', 'all');
        await platform.setProperty('vd-lavc-skipframe', 'nonref');
        await platform.setProperty('vd-lavc-fast', 'yes');
        // Cheapest scalers, and no extra passes over the picture.
        await platform.setProperty('scale', 'bilinear');
        await platform.setProperty('dscale', 'bilinear');
        await platform.setProperty('cscale', 'bilinear');
        await platform.setProperty('dither', 'no');
        await platform.setProperty('correct-downscaling', 'no');
        await platform.setProperty('sigmoid-upscaling', 'no');
        await platform.setProperty('deband', 'no');
    }
    // Let every core help; the default leaves some idle on small SoCs.
    await platform.setProperty('vd-lavc-threads', '0');
    await platform.setProperty('video-sync', 'audio');
  }

  /// Watches the few figures that say whether the device is keeping up.
  Future<void> _observeStats(NativePlayer platform) async {
    Future<void> watch(String property, void Function(String) apply) async {
      try {
        await platform.observeProperty(property, (value) async {
          if (mounted) setState(() => apply(value));
        });
      } catch (_) {
        // Not every build exposes every property.
      }
    }

    await watch('hwdec-current', (v) => _hwdec = v);
    await watch('video-format', (v) => _codec = v);
    await watch('frame-drop-count', (v) => _droppedVo = int.tryParse(v) ?? 0);
    await watch(
      'decoder-frame-drop-count',
      (v) => _droppedDecoder = int.tryParse(v) ?? 0,
    );
  }

  Future<void> _open(MediaItem item) async {
    _openId++;
    _lastCut = null;
    _seekTarget = null;
    _resumeNotice?.close();
    setState(() {
      _error = null;
      _buffering = true;
      _position = Duration.zero;
      _duration = Duration.zero;
      // A deliberate open starts the retry budget over.
      _reconnecting = false;
      _retries = 0;
    });
    _retryTimer?.cancel();

    _refreshList();
    _pendingResume = item.hasPosition && _app.settings.resumePlayback
        ? _app.progressFor(item.id)?.position
        : null;

    // A saved copy plays from the device, so a film opened on a flight needs
    // no network at all.
    final playable = _app.playableFor(item);
    final headers = <String, String>{
      'User-Agent': _app.settings.userAgent,
      ...playable.httpHeaders,
    };

    try {
      await _cmdOpen(playable.url, headers);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
    await _app.noteWatched(item);
  }

  // --- Leaving the app ------------------------------------------------------

  /// Where playback was when the app went to the background, if the stream was
  /// handed back. Null means nothing to restore.
  Duration? _releasedAt;
  var _released = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Only a real background counts. `inactive` and `hidden` arrive for a
    // notification shade or an unfocused desktop window, where stopping
    // playback would be wrong.
    if (state == AppLifecycleState.paused) {
      _releaseConnection();
    } else if (state == AppLifecycleState.resumed) {
      _restoreConnection();
    }
  }

  /// Hands the provider's connection back when the app is left.
  ///
  /// Pausing does not do this: the socket stays open and the account stays at
  /// its limit, which on a one-connection subscription refuses every other
  /// device — a phone left open in the background is enough to stop the car
  /// screen and the TV both.
  Future<void> _releaseConnection() async {
    if (_released || !_app.settings.releaseOnBackground) return;
    _recordProgress();
    _released = true;
    _releasedAt = _isLive ? null : _position;
    _retryTimer?.cancel();
    await _exo?.stop();
    await _mpv?.stop();
  }

  Future<void> _restoreConnection() async {
    if (!_released) return;
    _released = false;
    final at = _releasedAt;
    _releasedAt = null;
    if (!mounted) return;
    setState(() {
      _buffering = true;
      _error = null;
      _retries = 0;
      _reconnecting = false;
    });
    await _reopen(resumeAt: at);
  }

  // --- Reconnecting ---------------------------------------------------------

  /// A dropped stream is usually the network rather than the channel, so the
  /// player retries before showing anything, backing off a little each time.
  static const _maxRetries = 4;
  Timer? _retryTimer;
  var _retries = 0;
  var _reconnecting = false;

  /// Set once a retry has actually been sent, so that a position left over
  /// from before the drop is not mistaken for recovery.
  var _reopened = false;

  void _onStreamError(String message) {
    if (!mounted) return;
    // Nothing is wrong while the app is in the background with the stream
    // deliberately let go.
    if (_released) return;
    // One failure is often several messages. The first is being dealt with.
    if (_retryTimer?.isActive ?? false) return;

    final id = _openId;
    final at = _position;
    final started = at > Duration.zero;

    // Ask the provider in parallel. If the answer is that the account is at
    // its connection limit or out of date, retrying is pointless and the
    // message below would hide the only thing worth knowing.
    if (!started) _diagnose();

    if (_retries >= _maxRetries) {
      setState(() {
        _error = message;
        _reconnecting = false;
      });
      return;
    }

    _retries++;
    _reopened = false;
    // 2s, 4s, 6s, 8s: long enough for a passing dip, short enough to feel
    // like the app is trying.
    final wait = Duration(seconds: 2 * _retries);
    if (!started) {
      setState(() {
        _error = null;
        _reconnecting = true;
      });
    }

    _retryTimer = Timer(wait, () {
      if (!mounted || _released || id != _openId) return;
      // A damaged packet is reported the same way as a lost connection. If
      // the picture has kept moving there is nothing to mend.
      if (started && _playing && _position > at) {
        _retries = 0;
        return;
      }
      if (started) _diagnose();
      setState(() {
        _error = null;
        _reconnecting = true;
      });
      // Resume where it dropped rather than from the start of a film.
      _reopen(resumeAt: _isLive ? null : _position);
    });
  }

  /// Where a film was last cut short, to tell that apart from a file whose
  /// stated length is simply wrong.
  Duration? _lastCut;

  /// The stream ran out, which mpv does not report as an error.
  void _onEnded() {
    if (!mounted || _released) return;
    if (_isLive) {
      _onStreamError('The channel stopped sending.');
      return;
    }
    final at = _position;
    final cut = _lastCut;
    final short =
        _duration > Duration.zero && at < _duration - WatchProgress.tailMargin;
    if (short &&
        at > Duration.zero &&
        (cut == null || (at - cut).abs() > const Duration(seconds: 30))) {
      _lastCut = at;
      _onStreamError('The stream stopped before the end.');
      return;
    }
    // Finished: bring the controls up, since the next thing to do is there.
    _hideTimer?.cancel();
    setState(() => _controlsVisible = true);
  }

  /// Replaces the player's own message when the provider gives a better one.
  ///
  /// Only one question per item is in flight at a time: the retries would
  /// otherwise ask the panel four times over for the same answer.
  int? _diagnosing;

  Future<void> _diagnose() async {
    final id = _openId;
    if (_diagnosing == id) return;
    _diagnosing = id;
    try {
      final reason = await _app.explainPlaybackFailure();
      if (!mounted || reason == null || _released) return;
      // Too late to matter: something else is playing, or this is again.
      if (id != _openId || (!_reconnecting && _error == null)) return;
      _retryTimer?.cancel();
      setState(() {
        _error = reason;
        _reconnecting = false;
        _retries = _maxRetries;
      });
    } finally {
      if (_diagnosing == id) _diagnosing = null;
    }
  }

  /// Reopens the current item, keeping the retry counter so repeated failures
  /// eventually give up instead of looping.
  Future<void> _reopen({Duration? resumeAt}) async {
    if (resumeAt != null && resumeAt > WatchProgress.minimum) {
      _pendingResume = resumeAt;
    }
    final headers = <String, String>{
      'User-Agent': _app.settings.userAgent,
      ..._item.httpHeaders,
    };
    try {
      await _cmdOpen(_app.playableFor(_item).url, headers);
      _reopened = true;
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _reconnecting = false;
        });
      }
    }
  }

  /// mpv only reports a duration once it has read the container header, and a
  /// seek issued before that is dropped — so the resume waits for it.
  void _applyPendingResume(Duration duration) {
    final target = _pendingResume;
    if (target == null || duration <= Duration.zero) return;
    _pendingResume = null;
    if (target >= duration - WatchProgress.tailMargin) return;
    _cmdSeek(target);
    _showResumeNotice(target);
  }

  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _resumeNotice;

  void _showResumeNotice(Duration at) {
    if (!mounted) return;
    final itemId = _item.id;
    final notice = ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Resumed from ${formatClock(at)}'),
        duration: const Duration(seconds: 5),
        // One with a button stays up for good unless told otherwise.
        persist: false,
        action: SnackBarAction(
          label: 'Start over',
          onPressed: () {
            if (!mounted || _item.id != itemId) return;
            _cmdSeek(Duration.zero);
            _app.clearProgress(itemId);
          },
        ),
      ),
    );
    _resumeNotice = notice;
    notice.closed.whenComplete(() {
      if (identical(_resumeNotice, notice)) _resumeNotice = null;
    });
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _progressTimer?.cancel();
    _burstTimer?.cancel();
    _listTimer?.cancel();
    _retryTimer?.cancel();
    _listScroll.dispose();
    // Capture the final position before the player is torn down.
    final app = _app;
    final item = _item;
    final position = _position;
    final duration = _duration;
    final wasFullscreen = _fullscreen;
    final keep = _positionIsReal;
    final notice = _resumeNotice;
    _openPlayers--;
    // These tell the rest of the app to rebuild, which it cannot do while
    // this page is still being taken down.
    final closed = _mpv?.dispose();
    scheduleMicrotask(() async {
      if (keep) app.saveProgress(item, position, duration);
      notice?.close();
      // Leaving the player must not leave the shell in fullscreen.
      if (wasFullscreen) _exitFullscreenChrome();
      // The account may allow one connection, so a download has to wait for
      // the stream to let go of it.
      try {
        await closed;
      } catch (_) {
        // Gone either way.
      }
      if (_openPlayers == 0) app.downloads.resumeAfterPlayback();
    });
    for (final sub in _subscriptions) {
      sub.cancel();
    }
    _focus.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _exo?.dispose();
    WakelockPlus.disable();
    super.dispose();
  }

  // --- Controls visibility --------------------------------------------------

  void _restartHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(_hideDelay, () {
      if (!mounted || !_playing) return;
      // Under a resting pointer they are about to be clicked.
      if (_overControls) {
        _restartHideTimer();
        return;
      }
      setState(() => _controlsVisible = false);
    });
  }

  var _overControls = false;

  Widget _hoverable(Widget bar) => MouseRegion(
    onEnter: (_) => _overControls = true,
    onExit: (_) => _overControls = false,
    child: bar,
  );

  void _poke() {
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _restartHideTimer();
  }

  void _toggleControls() {
    // With the list open, a tap on the video dismisses it rather than
    // toggling the controls underneath — the nearer thing wins.
    if (_listVisible) {
      _hideList();
      return;
    }
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) _restartHideTimer();
  }

  // --- Channel list ---------------------------------------------------------

  /// Everything that can be switched to from here: the current category, or
  /// the whole section when the category holds only this one item.
  ///
  /// Worked out once per item. Every position tick rebuilds this page, and
  /// filtering sixteen thousand channels each time is work the picture needs.
  List<MediaItem> _listItems = const [];
  String? _listedFor;

  void _refreshList() {
    final item = _item;
    if (_listedFor == item.id) return;
    _listedFor = item.id;
    _listItems = _app.zapListFor(item);
    if (item.kind != MediaKind.episode || _listItems.length > 1) return;

    // Opened from the history rather than from its series, so the rest of
    // the run is not known yet. Playback does not wait for it, and if it
    // cannot be fetched the episode simply has no neighbours.
    _app
        .loadEpisodesAround(item)
        .then((_) {
          if (!mounted || _item.id != item.id) return;
          setState(() => _listItems = _app.zapListFor(item));
        })
        .catchError((Object _) {});
  }

  int get _listIndex => _listItems.indexWhere((e) => e.id == _item.id);

  /// Channels go round in a circle, the way a remote does. Episodes have a
  /// first and a last.
  bool _canZap(int offset) {
    if (_listItems.length < 2) return false;
    if (_item.kind != MediaKind.episode) return true;
    final target = _listIndex + offset;
    return target >= 0 && target < _listItems.length;
  }

  void _showList() {
    // Nothing to switch between, so the panel would be an empty overlay.
    if (_listVisible || _listItems.length < 2) return;
    setState(() {
      _listVisible = true;
      _controlsVisible = true;
    });
    _restartListTimer();
    _restartHideTimer();
    // Open on the channel being watched rather than at the top of 16,000.
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToCurrent());
  }

  void _hideList() {
    if (!_listVisible) return;
    _listTimer?.cancel();
    setState(() => _listVisible = false);
    _restartHideTimer();
  }

  void _toggleList() => _listVisible ? _hideList() : _showList();

  void _restartListTimer() {
    _listTimer?.cancel();
    _listTimer = Timer(_listHideDelay, () {
      if (mounted && _playing) _hideList();
    });
  }

  void _scrollToCurrent() {
    if (!_listScroll.hasClients) return;
    final index = _listIndex;
    if (index < 0) return;
    const rowHeight = _ChannelList.rowHeight;
    final viewport = _listScroll.position.viewportDimension;
    final target = (index * rowHeight) - (viewport / 2) + (rowHeight / 2);
    _listScroll.jumpTo(target.clamp(0.0, _listScroll.position.maxScrollExtent));
  }

  /// Switches without leaving playback, which is the point of the list.
  void _playFromList(MediaItem item) {
    _restartListTimer();
    if (item.id == _item.id) {
      _hideList();
      return;
    }
    _recordProgress();
    setState(() => _item = item);
    _open(item);
    // Let the new name register, then get out of the way.
    Timer(const Duration(milliseconds: 1200), () {
      if (mounted) _hideList();
    });
  }

  // --- Playback actions -----------------------------------------------------

  void _togglePlay() {
    _cmdPlayOrPause();
    _poke();
  }

  Duration? _seekTarget;

  void _seekBy(Duration delta) {
    // Works wherever mpv reports a duration, which covers films and any live
    // stream with a DVR window. A plain live feed reports none, so this is a
    // no-op there without a separate check.
    if (_duration <= Duration.zero) return;
    // Quick presses add up from where the last one was heading: the player
    // reports the new position only once it gets there.
    var target = (_seekTarget ?? _position) + delta;
    if (target < Duration.zero) target = Duration.zero;
    if (target > _duration) target = _duration;
    _seekTarget = target;
    _cmdSeek(target);
    _poke();
  }

  /// With a mouse, a double-click means full screen, as it does in every
  /// desktop player. With a finger it depends on where it landed: the outer
  /// thirds skip, the middle third plays or pauses.
  void _handleDoubleTap(double width) {
    if (_lastTapKind == PointerDeviceKind.mouse) {
      _toggleFullscreen();
      return;
    }
    final x = _lastTapPosition?.dx;
    final zone = width / 3;
    if (x == null || (x >= zone && x <= width - zone)) {
      _togglePlay();
      return;
    }
    _skip(forward: x > zone);
  }

  /// One skip step, accumulating into the visible burst when taps come in
  /// quick succession.
  void _skip({required bool forward}) {
    _poke();
    if (_duration <= Duration.zero) return;

    final step = _app.settings.skipSeconds;
    setState(() {
      // A tap on the other side starts a fresh count rather than subtracting.
      if (!_burstVisible || forward != _burstForward) _burstSeconds = 0;
      _burstForward = forward;
      _burstSeconds += step;
      _burstVisible = true;
    });
    _seekBy(Duration(seconds: forward ? step : -step));

    _burstTimer?.cancel();
    _burstTimer = Timer(_burstWindow, () {
      _seekTarget = null;
      if (mounted) setState(() => _burstVisible = false);
    });
  }

  void _setVolume(double value) {
    final v = value.clamp(0.0, 100.0);
    _cmdVolume(v);
    setState(() {
      _volume = v;
      _muted = v == 0;
    });
    _poke();
  }

  void _toggleMute() {
    if (_muted || _volume == 0) {
      _cmdVolume(_volume == 0 ? 100 : _volume);
      setState(() => _muted = false);
    } else {
      _cmdVolume(0);
      setState(() => _muted = true);
    }
    _poke();
  }

  Future<void> _toggleFullscreen() async {
    final next = !_fullscreen;
    setState(() => _fullscreen = next);
    if (next) {
      if (Platform.isWindows) {
        await WindowChrome.setFullScreen(true);
      } else {
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
      }
    } else {
      await _exitFullscreenChrome();
    }
    _poke();
  }

  Future<void> _exitFullscreenChrome() async {
    if (Platform.isWindows) {
      await WindowChrome.setFullScreen(false);
    } else {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    }
  }

  /// Moves [offset] places through the current channel's own category.
  void _zap(int offset) {
    if (!_canZap(offset)) return;
    final index = _listIndex;
    if (index < 0) return;
    // The outgoing item keeps its position before we move away from it.
    _recordProgress();
    final next = _listItems[(index + offset) % _listItems.length];
    setState(() => _item = next);
    _open(next);
    _poke();
  }

  Future<void> _close() async {
    if (_fullscreen) {
      await _toggleFullscreen();
      return;
    }
    if (mounted) Navigator.of(context).maybePop();
  }

  // --- Keyboard -------------------------------------------------------------

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    _poke();
    // Held down, only seeking and volume should carry on. Anything else
    // would flip back and forth, or skip through the list a stream at a time.
    if (event is KeyRepeatEvent &&
        !{
          LogicalKeyboardKey.arrowLeft,
          LogicalKeyboardKey.arrowRight,
          LogicalKeyboardKey.arrowUp,
          LogicalKeyboardKey.arrowDown,
        }.contains(event.logicalKey)) {
      return KeyEventResult.handled;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.space:
      case LogicalKeyboardKey.keyK:
      case LogicalKeyboardKey.mediaPlayPause:
        _togglePlay();
      case LogicalKeyboardKey.arrowRight:
        if (_listVisible) {
          _hideList();
        } else {
          _skip(forward: true);
        }
      case LogicalKeyboardKey.arrowLeft:
        // On a remote the left edge is where the list lives, so pressing
        // into it opens the list rather than seeking.
        if (!_listVisible && _listItems.length > 1 && _isLive) {
          _showList();
        } else if (_listVisible) {
          // Already open: leave the arrows to the list's own focus.
          _restartListTimer();
        } else {
          _skip(forward: false);
        }
      case LogicalKeyboardKey.arrowUp:
        _setVolume(_volume + 5);
      case LogicalKeyboardKey.arrowDown:
        _setVolume(_volume - 5);
      case LogicalKeyboardKey.keyF:
        _toggleFullscreen();
      case LogicalKeyboardKey.keyM:
        _toggleMute();
      case LogicalKeyboardKey.keyL:
      case LogicalKeyboardKey.contextMenu:
        _toggleList();
      case LogicalKeyboardKey.keyI:
        setState(() => _statsVisible = !_statsVisible);
      case LogicalKeyboardKey.escape:
        // Closes the list first, then fullscreen, then the player: one step
        // back at a time rather than dropping out of everything at once.
        if (_listVisible) {
          _hideList();
        } else {
          _close();
        }
      case LogicalKeyboardKey.keyN:
      case LogicalKeyboardKey.pageUp:
      case LogicalKeyboardKey.channelUp:
        _zap(1);
      case LogicalKeyboardKey.keyP:
      case LogicalKeyboardKey.pageDown:
      case LogicalKeyboardKey.channelDown:
        _zap(-1);
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  // --- Build ----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Back peels off one layer at a time: the list, then fullscreen, then
      // the player itself.
      canPop: !_fullscreen && !_listVisible,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_listVisible) {
          _hideList();
        } else if (_fullscreen) {
          _toggleFullscreen();
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Focus(
          focusNode: _focus,
          autofocus: true,
          onKeyEvent: _onKey,
          child: MouseRegion(
            onHover: (_) => _poke(),
            cursor: _controlsVisible
                ? SystemMouseCursors.basic
                : SystemMouseCursors.none,
            child: Stack(
              fit: StackFit.expand,
              children: [
                LayoutBuilder(
                  builder: (context, constraints) => GestureDetector(
                    onTap: _toggleControls,
                    onDoubleTapDown: (d) {
                      _lastTapPosition = d.localPosition;
                      _lastTapKind = d.kind;
                    },
                    onDoubleTap: () => _handleDoubleTap(constraints.maxWidth),
                    // A swipe in from the left edge opens the list; a swipe
                    // back out closes it.
                    onHorizontalDragEnd: (details) {
                      final v = details.primaryVelocity ?? 0;
                      if (v > 320 && !_listVisible && _listItems.length > 1) {
                        _showList();
                      } else if (v < -320 && _listVisible) {
                        _hideList();
                      }
                    },
                    behavior: HitTestBehavior.opaque,
                    child: ColoredBox(
                      color: Colors.black,
                      child: _videoSurface(),
                    ),
                  ),
                ),
                if (_error != null) _errorLayer(),
                if (_error == null && _reconnecting)
                  _ReconnectingLayer(attempt: _retries, of: _maxRetries),
                if (_error == null && !_reconnecting && _buffering)
                  const _BufferingLayer(),
                Positioned.fill(
                  child: IgnorePointer(
                    child: AnimatedOpacity(
                      opacity: _burstVisible ? 1 : 0,
                      duration: const Duration(milliseconds: 180),
                      child: _SkipBurst(
                        forward: _burstForward,
                        seconds: _burstSeconds,
                      ),
                    ),
                  ),
                ),
                AnimatedOpacity(
                  opacity: _controlsVisible ? 1 : 0,
                  duration: const Duration(milliseconds: 180),
                  child: IgnorePointer(
                    ignoring: !_controlsVisible,
                    child: _controlsLayer(),
                  ),
                ),
                if (_statsVisible)
                  _StatsOverlay(
                    width: _pictureWidth,
                    height: _pictureHeight,
                    hwdec: _hwdec,
                    codec: _codec,
                    droppedDecoder: _droppedDecoder,
                    droppedOutput: _droppedVo,
                    profile: _app.settings.playbackProfile,
                    bufferAhead: _app.settings.bufferAheadSeconds,
                  ),
                _ChannelList(
                  visible: _listVisible,
                  items: _listItems,
                  currentId: _item.id,
                  controller: _listScroll,
                  isFavorite: _app.isFavorite,
                  onSelected: _playFromList,
                  onClose: _hideList,
                  onInteract: _restartListTimer,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The picture. Both engines letterbox to fit, so this is the only place in
  /// the page that knows which one is playing.
  Widget _videoSurface() {
    if (_exo != null) return const ExoVideo();
    return Video(
      controller: _mpvController!,
      controls: NoVideoControls,
      fit: BoxFit.contain,
    );
  }

  Widget _errorLayer() {
    return ColoredBox(
      color: Colors.black.withValues(alpha: 0.86),
      child: StatusView(
        icon: Icons.sensors_off_rounded,
        title: 'This stream will not play',
        message: _error,
        isError: true,
        action: Wrap(
          spacing: 10,
          runSpacing: 10,
          alignment: WrapAlignment.center,
          children: [
            FilledButton.icon(
              onPressed: () => _open(_item),
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('Retry'),
            ),
            OutlinedButton(
              onPressed: () => Navigator.of(context).maybePop(),
              child: const Text('Back'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _controlsLayer() {
    return Column(
      children: [
        _hoverable(
          _TopBar(
            title: _item.name,
            subtitle: _item.group,
            isLive: _isLive,
            onBack: _close,
            onShowList: _listItems.length > 1 ? _toggleList : null,
            listOpen: _listVisible,
            onToggleStats: () {
              setState(() => _statsVisible = !_statsVisible);
              _poke();
            },
            statsOpen: _statsVisible,
            trailing: _TrackMenus(
              tracks: _tracks,
              active: _activeTrack,
              onAudio: (t) {
                _exo?.setAudioTrack(t);
                _mpv?.setAudioTrack(t);
                _poke();
              },
              onSubtitle: (t) {
                _exo?.setSubtitleTrack(t);
                _mpv?.setSubtitleTrack(t);
                _poke();
              },
            ),
          ),
        ),
        const Spacer(),
        _hoverable(
          _BottomBar(
            isLive: _isLive,
            playing: _playing,
            position: _position,
            duration: _duration,
            volume: _volume,
            muted: _muted || _volume == 0,
            fullscreen: _fullscreen,
            canZap: _listItems.length > 1,
            isEpisode: _item.kind == MediaKind.episode,
            onTogglePlay: _togglePlay,
            onSeek: (d) {
              _cmdSeek(d);
              // Stay where it was put rather than jump back until mpv arrives.
              setState(() => _position = d);
              _poke();
            },
            onScrub: _poke,
            onVolume: _setVolume,
            onToggleMute: _toggleMute,
            onToggleFullscreen: _toggleFullscreen,
            onPrevious: _canZap(-1) ? () => _zap(-1) : null,
            onNext: _canZap(1) ? () => _zap(1) : null,
          ),
        ),
      ],
    );
  }
}

/// `m:ss`, or `h:mm:ss` once past an hour.
String formatClock(Duration d) {
  final hours = d.inHours;
  final minutes = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
}

// --- Overlay pieces ----------------------------------------------------------

/// The skip indicator: a dimmed rounded panel over the half that was tapped,
/// showing the running total for the current burst.
class _SkipBurst extends StatelessWidget {
  const _SkipBurst({required this.forward, required this.seconds});

  final bool forward;
  final int seconds;

  @override
  Widget build(BuildContext context) {
    const corner = Radius.circular(280);
    return Align(
      alignment: forward ? Alignment.centerRight : Alignment.centerLeft,
      child: FractionallySizedBox(
        widthFactor: 0.38,
        heightFactor: 1,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.32),
            borderRadius: BorderRadius.horizontal(
              left: forward ? corner : Radius.zero,
              right: forward ? Radius.zero : corner,
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                forward
                    ? Icons.fast_forward_rounded
                    : Icons.fast_rewind_rounded,
                size: 44,
                color: Colors.white,
              ),
              const SizedBox(height: 6),
              Text(
                '$seconds seconds',
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// What the decoder is actually doing.
///
/// This exists to settle one question quickly: is the picture stuttering
/// because of the connection, or because the device cannot decode what it is
/// being sent? Dropped frames climbing on a file already saved to the device
/// answers it — that is decoding, not network.
class _StatsOverlay extends StatelessWidget {
  const _StatsOverlay({
    required this.width,
    required this.height,
    required this.hwdec,
    required this.codec,
    required this.droppedDecoder,
    required this.droppedOutput,
    required this.profile,
    required this.bufferAhead,
  });

  final int? width;
  final int? height;
  final String? hwdec;
  final String? codec;
  final int droppedDecoder;
  final int droppedOutput;
  final PlaybackProfile profile;
  final int bufferAhead;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hardware = hwdec != null && hwdec != 'no' && hwdec!.isNotEmpty;
    final dropping = droppedDecoder + droppedOutput > 0;

    return Positioned(
      top: 78,
      right: 14,
      child: IgnorePointer(
        child: Container(
          width: 250,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.75),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'PLAYBACK',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.2,
                  color: scheme.primary,
                ),
              ),
              const SizedBox(height: 8),
              _row(
                'Resolution',
                width == null || height == null ? '—' : '${width}x$height',
              ),
              _row('Codec', codec ?? '—'),
              _row(
                'Decoder',
                hardware ? 'hardware ($hwdec)' : 'software',
                warn: !hardware,
              ),
              _row(
                'Frames dropped',
                '$droppedDecoder decode / $droppedOutput output',
                warn: dropping,
              ),
              _row('Profile', profile.label),
              _row('Buffer ahead', '${bufferAhead}s'),
              if (dropping) ...[
                const SizedBox(height: 8),
                Text(
                  !hardware
                      ? 'Decoding in software and dropping frames — this '
                            'device cannot keep up with this stream. Try '
                            'Smooth in Settings.'
                      : 'Dropping frames. Try Smooth in Settings, or a '
                            'lower-quality version of this channel.',
                  style: TextStyle(
                    fontSize: 11,
                    height: 1.4,
                    color: scheme.error,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _row(String label, String value, {bool warn = false}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 96,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                color: Colors.white.withValues(alpha: 0.5),
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: warn ? const Color(0xFFFF8077) : Colors.white,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Shown instead of an error while the player is trying again, so a passing
/// dip in the connection does not look like a dead channel.
class _ReconnectingLayer extends StatelessWidget {
  const _ReconnectingLayer({required this.attempt, required this.of});

  final int attempt;
  final int of;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 18),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.7),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 34,
                height: 34,
                child: CircularProgressIndicator(
                  strokeWidth: 2.6,
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 14),
              const Text(
                'Connection lost — reconnecting',
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Attempt $attempt of $of',
                style: TextStyle(
                  fontSize: 12.5,
                  color: Colors.white.withValues(alpha: 0.6),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BufferingLayer extends StatelessWidget {
  const _BufferingLayer();

  @override
  Widget build(BuildContext context) {
    return const IgnorePointer(
      child: Center(
        child: SizedBox(
          width: 44,
          height: 44,
          child: CircularProgressIndicator(strokeWidth: 3, color: Colors.white),
        ),
      ),
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.title,
    required this.subtitle,
    required this.isLive,
    required this.onBack,
    required this.trailing,
    required this.onToggleStats,
    required this.statsOpen,
    this.onShowList,
    this.listOpen = false,
  });

  final VoidCallback onToggleStats;
  final bool statsOpen;

  final String title;
  final String? subtitle;
  final bool isLive;
  final VoidCallback onBack;
  final Widget trailing;

  /// Null when there is nothing else in this category to switch to.
  final VoidCallback? onShowList;
  final bool listOpen;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.only(
        top: MediaQuery.paddingOf(context).top + 6,
        left: 6,
        right: 10,
        bottom: 22,
      ),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.black.withValues(alpha: 0.78), Colors.transparent],
        ),
      ),
      child: Row(
        children: [
          IconButton(
            onPressed: onBack,
            icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
            tooltip: 'Back',
          ),
          const SizedBox(width: 2),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    if (isLive) ...[
                      const LiveBadge(),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16.5,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ),
                if ((subtitle ?? '').trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      subtitle!.trim(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: Colors.white.withValues(alpha: 0.6),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          IconButton(
            onPressed: onToggleStats,
            tooltip: 'Playback info (I)',
            icon: Icon(
              Icons.insights_rounded,
              color: statsOpen
                  ? Theme.of(context).colorScheme.primary
                  : Colors.white,
            ),
          ),
          if (onShowList case final show?)
            IconButton(
              onPressed: show,
              tooltip: listOpen ? 'Hide the list (L)' : 'Show the list (L)',
              icon: Icon(
                listOpen
                    ? Icons.playlist_remove_rounded
                    : Icons.playlist_play_rounded,
                color: Colors.white,
              ),
            ),
          trailing,
        ],
      ),
    );
  }
}

/// The channel list that slides over the video while it keeps playing.
///
/// Dismissed by a tap on the video, Back, Escape, or on its own after a
/// while — picking the next thing to watch should not mean leaving what is
/// already on.
class _ChannelList extends StatelessWidget {
  const _ChannelList({
    required this.visible,
    required this.items,
    required this.currentId,
    required this.controller,
    required this.isFavorite,
    required this.onSelected,
    required this.onClose,
    required this.onInteract,
  });

  static const rowHeight = 58.0;
  static const _width = 340.0;

  final bool visible;
  final List<MediaItem> items;
  final String currentId;
  final ScrollController controller;
  final bool Function(String id) isFavorite;
  final ValueChanged<MediaItem> onSelected;
  final VoidCallback onClose;
  final VoidCallback onInteract;

  @override
  Widget build(BuildContext context) {
    // Built even while hidden so it can animate in, so an empty catalog must
    // not reach the panel — it indexes the list to find the current item.
    if (items.isEmpty) return const SizedBox.shrink();

    final scheme = Theme.of(context).colorScheme;
    final width = _width.clamp(0.0, MediaQuery.sizeOf(context).width * 0.86);

    return Positioned.fill(
      child: IgnorePointer(
        ignoring: !visible,
        child: Stack(
          children: [
            // Dimming the rest doubles as the tap target that closes it.
            AnimatedOpacity(
              opacity: visible ? 1 : 0,
              duration: const Duration(milliseconds: 200),
              child: GestureDetector(
                onTap: onClose,
                behavior: HitTestBehavior.opaque,
                child: ColoredBox(
                  color: Colors.black.withValues(alpha: 0.35),
                  child: const SizedBox.expand(),
                ),
              ),
            ),
            AnimatedPositioned(
              duration: const Duration(milliseconds: 260),
              curve: Curves.easeOutCubic,
              left: visible ? 0 : -width,
              top: 0,
              bottom: 0,
              width: width,
              child: _Panel(
                items: items,
                currentId: currentId,
                controller: controller,
                isFavorite: isFavorite,
                onSelected: onSelected,
                onClose: onClose,
                onInteract: onInteract,
                accent: scheme.primary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Panel extends StatelessWidget {
  const _Panel({
    required this.items,
    required this.currentId,
    required this.controller,
    required this.isFavorite,
    required this.onSelected,
    required this.onClose,
    required this.onInteract,
    required this.accent,
  });

  final List<MediaItem> items;
  final String currentId;
  final ScrollController controller;
  final bool Function(String id) isFavorite;
  final ValueChanged<MediaItem> onSelected;
  final VoidCallback onClose;
  final VoidCallback onInteract;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final group = items
        .firstWhere((e) => e.id == currentId, orElse: () => items.first)
        .group;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: AppTheme.background.withValues(alpha: 0.93),
        border: const Border(right: BorderSide(color: AppTheme.outline)),
      ),
      child: SafeArea(
        right: false,
        child: Listener(
          // Any touch inside keeps it open; it only times out when ignored.
          onPointerDown: (_) => onInteract(),
          onPointerSignal: (_) => onInteract(),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 6, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            (group ?? '').trim().isEmpty
                                ? 'Up next'
                                : group!.trim(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            '${items.length} items',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: Colors.white.withValues(alpha: 0.45),
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      onPressed: onClose,
                      tooltip: 'Close',
                      icon: const Icon(Icons.close_rounded, size: 19),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: ListView.builder(
                  controller: controller,
                  // Fixed height is what lets the current row be scrolled to
                  // without measuring 16,000 of them.
                  itemExtent: _ChannelList.rowHeight,
                  itemCount: items.length,
                  itemBuilder: (context, index) {
                    final item = items[index];
                    final current = item.id == currentId;
                    return Material(
                      color: current
                          ? accent.withValues(alpha: 0.16)
                          : Colors.transparent,
                      child: InkWell(
                        onTap: () => onSelected(item),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: Row(
                            children: [
                              ChannelLogo(
                                url: item.logo,
                                name: item.name,
                                size: 34,
                                radius: 8,
                              ),
                              const SizedBox(width: 11),
                              Expanded(
                                child: Text(
                                  item.name,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13,
                                    height: 1.25,
                                    fontWeight: current
                                        ? FontWeight.w600
                                        : FontWeight.w400,
                                    color: current ? accent : Colors.white,
                                  ),
                                ),
                              ),
                              if (isFavorite(item.id))
                                const Icon(
                                  Icons.star_rounded,
                                  size: 15,
                                  color: Color(0xFFFFC53D),
                                ),
                              if (current)
                                Padding(
                                  padding: const EdgeInsets.only(left: 6),
                                  child: Icon(
                                    Icons.equalizer_rounded,
                                    size: 16,
                                    color: accent,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Audio and subtitle pickers, hidden when a stream offers no choice.
class _TrackMenus extends StatelessWidget {
  const _TrackMenus({
    required this.tracks,
    required this.active,
    required this.onAudio,
    required this.onSubtitle,
  });

  final Tracks tracks;
  final Track active;
  final ValueChanged<AudioTrack> onAudio;
  final ValueChanged<SubtitleTrack> onSubtitle;

  @override
  Widget build(BuildContext context) {
    final audio = tracks.audio.where((t) => t.id != 'auto').toList();
    final subtitles = tracks.subtitle;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (audio.length > 1)
          PopupMenuButton<AudioTrack>(
            tooltip: 'Audio track',
            icon: const Icon(
              Icons.multitrack_audio_rounded,
              color: Colors.white,
            ),
            onSelected: onAudio,
            itemBuilder: (context) => [
              for (final track in audio)
                CheckedPopupMenuItem<AudioTrack>(
                  value: track,
                  checked: track.id == active.audio.id,
                  child: Text(_label(track.title, track.language, track.id)),
                ),
            ],
          ),
        if (subtitles.length > 1)
          PopupMenuButton<SubtitleTrack>(
            tooltip: 'Subtitles',
            icon: const Icon(Icons.subtitles_rounded, color: Colors.white),
            onSelected: onSubtitle,
            itemBuilder: (context) => [
              for (final track in subtitles)
                CheckedPopupMenuItem<SubtitleTrack>(
                  value: track,
                  checked: track.id == active.subtitle.id,
                  child: Text(
                    track.id == 'no'
                        ? 'Off'
                        : _label(track.title, track.language, track.id),
                  ),
                ),
            ],
          ),
      ],
    );
  }

  static String _label(String? title, String? language, String id) {
    final parts = [
      if ((title ?? '').trim().isNotEmpty) title!.trim(),
      if ((language ?? '').trim().isNotEmpty) language!.trim().toUpperCase(),
    ];
    return parts.isEmpty ? 'Track $id' : parts.join(' · ');
  }
}

class _BottomBar extends StatelessWidget {
  const _BottomBar({
    required this.isLive,
    required this.playing,
    required this.position,
    required this.duration,
    required this.volume,
    required this.muted,
    required this.fullscreen,
    required this.canZap,
    required this.isEpisode,
    required this.onTogglePlay,
    required this.onSeek,
    required this.onScrub,
    required this.onVolume,
    required this.onToggleMute,
    required this.onToggleFullscreen,
    required this.onPrevious,
    required this.onNext,
  });

  final bool isLive;
  final bool playing;
  final Duration position;
  final Duration duration;
  final double volume;
  final bool muted;
  final bool fullscreen;
  final bool canZap;
  final bool isEpisode;
  final VoidCallback onTogglePlay;
  final ValueChanged<Duration> onSeek;
  final VoidCallback onScrub;
  final ValueChanged<double> onVolume;
  final VoidCallback onToggleMute;
  final VoidCallback onToggleFullscreen;

  /// Null at either end of a series: shown, but with nowhere to go.
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;

  @override
  Widget build(BuildContext context) {
    final isNarrow = MediaQuery.sizeOf(context).width < 560;
    return Container(
      padding: EdgeInsets.only(
        left: 8,
        right: 8,
        top: 26,
        bottom: MediaQuery.paddingOf(context).bottom + 8,
      ),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Colors.black.withValues(alpha: 0.82), Colors.transparent],
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Shown whenever there is something to scrub through, which
          // includes a live stream with a DVR window.
          if (duration > Duration.zero)
            _SeekRow(
              position: position,
              duration: duration,
              onSeek: onSeek,
              onScrub: onScrub,
            ),
          Row(
            children: [
              if (canZap)
                _Btn(
                  icon: Icons.skip_previous_rounded,
                  tooltip: isEpisode ? 'Previous episode (P)' : 'Previous (P)',
                  onPressed: onPrevious,
                ),
              _Btn(
                icon: playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                tooltip: playing ? 'Pause (Space)' : 'Play (Space)',
                onPressed: onTogglePlay,
                size: 34,
              ),
              if (canZap)
                _Btn(
                  icon: Icons.skip_next_rounded,
                  tooltip: isEpisode ? 'Next episode (N)' : 'Next (N)',
                  onPressed: onNext,
                ),
              _Btn(
                icon: muted
                    ? Icons.volume_off_rounded
                    : volume < 50
                    ? Icons.volume_down_rounded
                    : Icons.volume_up_rounded,
                tooltip: 'Mute (M)',
                onPressed: onToggleMute,
              ),
              if (!isNarrow)
                SizedBox(
                  width: 108,
                  child: Slider(
                    value: muted ? 0 : volume,
                    max: 100,
                    onChanged: onVolume,
                  ),
                ),
              const Spacer(),
              if (isLive && duration <= Duration.zero)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Text(formatClock(position), style: _timeStyle),
                ),
              _Btn(
                icon: fullscreen
                    ? Icons.fullscreen_exit_rounded
                    : Icons.fullscreen_rounded,
                tooltip: 'Fullscreen (F)',
                onPressed: onToggleFullscreen,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

const _timeStyle = TextStyle(
  fontSize: 12.5,
  color: Colors.white,
  fontFeatures: [FontFeature.tabularFigures()],
);

/// The seek bar with its two times. While it is being dragged it follows the
/// hand, and seeks once on release: a seek for every pixel would have the
/// player chasing dozens of them over the network.
class _SeekRow extends StatefulWidget {
  const _SeekRow({
    required this.position,
    required this.duration,
    required this.onSeek,
    required this.onScrub,
  });

  final Duration position;
  final Duration duration;
  final ValueChanged<Duration> onSeek;
  final VoidCallback onScrub;

  @override
  State<_SeekRow> createState() => _SeekRowState();
}

class _SeekRowState extends State<_SeekRow> {
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    final max = widget.duration.inMilliseconds.toDouble();
    final value = (_dragging ?? widget.position.inMilliseconds.toDouble())
        .clamp(0.0, max);
    return Row(
      children: [
        const SizedBox(width: 8),
        Text(
          formatClock(Duration(milliseconds: value.round())),
          style: _timeStyle,
        ),
        Expanded(
          child: Slider(
            value: value,
            max: max,
            onChanged: (v) {
              widget.onScrub();
              setState(() => _dragging = v);
            },
            onChangeEnd: (v) {
              setState(() => _dragging = null);
              widget.onSeek(Duration(milliseconds: v.round()));
            },
          ),
        ),
        Text(formatClock(widget.duration), style: _timeStyle),
        const SizedBox(width: 8),
      ],
    );
  }
}

class _Btn extends StatelessWidget {
  const _Btn({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.size = 26,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final double size;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      onPressed: onPressed,
      tooltip: tooltip,
      iconSize: size,
      color: Colors.white,
      disabledColor: Colors.white.withValues(alpha: 0.3),
      icon: Icon(icon),
    );
  }
}
