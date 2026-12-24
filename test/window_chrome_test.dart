import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_tv/ui/widgets/window_chrome.dart';

/// The title bar is drawn by the app, so when it goes wrong the window loses
/// its close, restore and minimise buttons altogether. Both failures pinned
/// here were reported from a real desktop.
void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const plugin = MethodChannel('window_manager');
  const native = MethodChannel('com.mytv.my_tv/window');

  late bool maximized;
  late List<String> calls;

  setUp(() {
    maximized = false;
    calls = [];
    messenger.setMockMethodCallHandler(plugin, (call) async {
      calls.add(call.method);
      return switch (call.method) {
        'isFullScreen' => false,
        _ => true,
      };
    });
    messenger.setMockMethodCallHandler(native, (call) async {
      calls.add(call.method);
      return call.method == 'isMaximized' ? maximized : null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(plugin, null);
    messenger.setMockMethodCallHandler(native, null);
  });

  // The same shape as main.dart: the bar sits above the navigator.
  Widget app() => MaterialApp(
    builder: (context, child) => WindowChrome(child: child!),
    home: const Scaffold(body: Text('content')),
  );

  testWidgets('resting the pointer on a button does not destroy the bar', (
    tester,
  ) async {
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(find.byIcon(Icons.close_rounded)));
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(ErrorWidget), findsNothing);
    expect(find.text('Close'), findsOneWidget, reason: 'the tooltip shows');
    expect(find.byIcon(Icons.remove), findsOneWidget);
    expect(find.byIcon(Icons.close_rounded), findsOneWidget);
  });

  testWidgets('the bar comes back after full screen, with no event to say so', (
    tester,
  ) async {
    // Leaving full screen into a maximised window: window_manager announces
    // nothing at all, which used to leave the bar hidden for good.
    maximized = true;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.close_rounded), findsOneWidget);

    await WindowChrome.setFullScreen(true);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.close_rounded), findsNothing);

    await WindowChrome.setFullScreen(false);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.remove), findsOneWidget);
    expect(find.byIcon(Icons.close_rounded), findsOneWidget);
    expect(
      find.byIcon(Icons.filter_none_rounded),
      findsOneWidget,
      reason: 'the window is still maximised, so the button offers Restore',
    );
  });

  testWidgets('a page transition cannot paint over the bar', (tester) async {
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    final clip = find.ancestor(
      of: find.byType(Navigator),
      matching: find.byType(ClipRect),
    );
    expect(clip, findsOneWidget);
    expect(tester.getTopLeft(clip).dy, 36, reason: 'just below the bar');
  });

  testWidgets('going full screen keeps the page and its keyboard focus', (
    tester,
  ) async {
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => WindowChrome(child: child!),
        home: Focus(
          focusNode: focus,
          autofocus: true,
          child: const Scaffold(body: Text('player')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(focus.hasFocus, isTrue);

    await WindowChrome.setFullScreen(true);
    await tester.pumpAndSettle();
    expect(focus.hasFocus, isTrue, reason: 'or Escape would stop working');

    await WindowChrome.setFullScreen(false);
    await tester.pumpAndSettle();
    expect(focus.hasFocus, isTrue);
  });
}
