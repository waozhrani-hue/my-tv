import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../../app_info.dart';
import '../theme.dart';

/// A title bar drawn by the app itself.
///
/// The native Windows caption comes up blank under window_manager — no title,
/// no minimise or maximise buttons — so the app supplies its own. It also
/// looks right against a dark media UI, which the stock light caption does
/// not. On every other platform this is a pass-through.
class WindowChrome extends StatefulWidget {
  const WindowChrome({super.key, required this.child});

  final Widget child;

  static bool get isSupported => !kIsWeb && Platform.isWindows;

  /// Whether the window covers the whole screen, bar and all.
  ///
  /// Tracked here rather than read from window_manager's events, which miss
  /// half the cases: it announces leaving full screen only when the window
  /// goes back to its normal size. Leave full screen into a *maximised*
  /// window and nothing is sent, so a bar that waited for the event stayed
  /// hidden - and with it every way to close or restore the window.
  static final ValueNotifier<bool> fullScreen = ValueNotifier(false);

  /// The one way in and out of full screen on Windows.
  static Future<void> setFullScreen(bool value) async {
    fullScreen.value = value;
    await windowManager.setFullScreen(value);
  }

  @override
  State<WindowChrome> createState() => _WindowChromeState();
}

class _WindowChromeState extends State<WindowChrome>
    with WindowListener, WidgetsBindingObserver {
  static const _barHeight = 36.0;

  /// Implemented in windows/runner/flutter_window.cpp.
  ///
  /// window_manager's `minimize()` does nothing on this window — verified
  /// against a build where the same button wiring worked for maximise and
  /// close — and its `isMaximized()` misreports once the native caption is
  /// hidden, so restoring never fired. Win32 handles both correctly, so these
  /// two go straight there.
  static const _native = MethodChannel('com.mytv.my_tv/window');

  var _maximized = false;

  /// Keeps the app's own tree in place while the bar comes and goes. Without
  /// it, entering full screen rebuilt everything below and dropped keyboard
  /// focus with it.
  final _contentKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    if (!WindowChrome.isSupported) return;
    windowManager.addListener(this);
    WidgetsBinding.instance.addObserver(this);
    _sync();
    // Done after the first frame, by which point window_manager has applied
    // the hidden title bar; this is what clears the stale caption strip it
    // leaves behind.
    WidgetsBinding.instance.addPostFrameCallback((_) => _refreshFrame());
  }

  Future<void> _refreshFrame() async {
    try {
      await _native.invokeMethod<void>('refreshFrame');
    } on PlatformException {
      // Cosmetic only; the window works either way.
    } on MissingPluginException {
      // Running against a build without the native channel.
    }
  }

  @override
  void dispose() {
    if (WindowChrome.isSupported) {
      windowManager.removeListener(this);
      WidgetsBinding.instance.removeObserver(this);
    }
    super.dispose();
  }

  /// Any size change may be a maximise or a restore the plugin did not
  /// report - Win+Up, a snap, or the return from full screen.
  @override
  void didChangeMetrics() => _sync();

  Future<void> _sync() async {
    final maximized = await _isMaximized();
    if (!mounted || maximized == _maximized) return;
    setState(() => _maximized = maximized);
  }

  Future<bool> _isMaximized() async {
    try {
      return await _native.invokeMethod<bool>('isMaximized') ?? false;
    } on PlatformException {
      return windowManager.isMaximized();
    } on MissingPluginException {
      return windowManager.isMaximized();
    }
  }

  Future<void> _minimize() async {
    try {
      await _native.invokeMethod<void>('minimize');
    } on PlatformException {
      await windowManager.minimize();
    } on MissingPluginException {
      await windowManager.minimize();
    }
  }

  @override
  void onWindowMaximize() => setState(() => _maximized = true);

  @override
  void onWindowUnmaximize() => setState(() => _maximized = false);

  Future<void> _toggleMaximize() async {
    try {
      final nowMaximized = await _native.invokeMethod<bool>('toggleMaximize');
      if (nowMaximized != null && mounted) {
        setState(() => _maximized = nowMaximized);
      }
      return;
    } on PlatformException {
      // Fall through to the plugin.
    } on MissingPluginException {
      // Fall through to the plugin.
    }
    if (await windowManager.isMaximized()) {
      await windowManager.unmaximize();
    } else {
      await windowManager.maximize();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!WindowChrome.isSupported) return widget.child;

    // The bar sits above the navigator, so there is no overlay for its
    // tooltips to appear in. Without one the first tooltip to open failed,
    // and in a release build that replaced the entire bar - buttons included
    // - with a blank grey strip.
    return Overlay.wrap(
      child: ValueListenableBuilder<bool>(
        valueListenable: WindowChrome.fullScreen,
        builder: (context, fullScreen, _) => Column(
          children: [
            // Fullscreen playback should be exactly that.
            if (!fullScreen) _bar(context),
            // Clipped, because the page transition enlarges the outgoing
            // page, which otherwise paints over the bar on every open and
            // every Back.
            Expanded(
              key: _contentKey,
              child: ClipRect(child: widget.child),
            ),
          ],
        ),
      ),
    );
  }

  Widget _bar(BuildContext context) {
    return SizedBox(
      height: _barHeight,
      // Above the navigator there is no Material to inherit text from, and the
      // framework's stand-in style underlines everything in yellow.
      child: Material(
        type: MaterialType.transparency,
        child: DecoratedBox(
          decoration: const BoxDecoration(
            color: AppTheme.background,
            border: Border(
              bottom: BorderSide(color: AppTheme.outline, width: 1),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: DragToMoveArea(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onDoubleTap: _toggleMaximize,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 12),
                      child: Row(
                        children: [
                          Icon(
                            Icons.live_tv_rounded,
                            size: 15,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            AppInfo.name,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              letterSpacing: 0.1,
                              color: Colors.white.withValues(alpha: 0.72),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              _CaptionButton(
                icon: Icons.remove,
                tooltip: 'Minimise',
                onPressed: _minimize,
              ),
              _CaptionButton(
                icon: _maximized
                    ? Icons.filter_none_rounded
                    : Icons.crop_square_rounded,
                iconSize: _maximized ? 12 : 15,
                tooltip: _maximized ? 'Restore' : 'Maximise',
                onPressed: _toggleMaximize,
              ),
              _CaptionButton(
                icon: Icons.close_rounded,
                tooltip: 'Close',
                danger: true,
                onPressed: windowManager.close,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CaptionButton extends StatefulWidget {
  const _CaptionButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.iconSize = 15,
    this.danger = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final double iconSize;
  final bool danger;

  @override
  State<_CaptionButton> createState() => _CaptionButtonState();
}

class _CaptionButtonState extends State<_CaptionButton> {
  var _hovered = false;

  @override
  Widget build(BuildContext context) {
    final background = !_hovered
        ? Colors.transparent
        : widget.danger
        ? const Color(0xFFC42B1C)
        : Colors.white.withValues(alpha: 0.09);

    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 700),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          onTap: widget.onPressed,
          child: Container(
            width: 46,
            height: double.infinity,
            color: background,
            alignment: Alignment.center,
            child: Icon(
              widget.icon,
              size: widget.iconSize,
              color: Colors.white.withValues(
                alpha: _hovered && widget.danger ? 1 : 0.8,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
