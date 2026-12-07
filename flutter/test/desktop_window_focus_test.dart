import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/remote_window_focus.dart';
import 'package:flutter_hbb/generated_bridge.dart' show RustdeskImpl;
import 'package:flutter_hbb/mobile/widgets/mobile_video_quality.dart';
import 'package:flutter_hbb/mobile/widgets/remote_window_focus.dart';
import 'package:flutter_hbb/models/desktop_render_texture.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/models/window_focus_geometry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

class _Binding extends Fake implements RustdeskImpl {
  final options = <String, String>{};
  final sentPointers = <Map<String, dynamic>>[];

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) =>
      options[k] ?? '';

  @override
  Future<void> setLocalFlutterOption(
      {required String k, required String v, dynamic hint}) async {
    options[k] = v;
  }

  @override
  Future<void> sessionSendPointer(
      {required UuidValue sessionId, required String msg, dynamic hint}) async {
    sentPointers.add(jsonDecode(msg) as Map<String, dynamic>);
  }
}

class _Peer extends Fake with ChangeNotifier implements FfiModel {
  _Peer() {
    pi.platformAdditions['remote_window_focus'] = true;
    pi.displays.add(Display()
      ..x = 0
      ..y = 0
      ..width = 1920
      ..height = 1080);
    pi.currentDisplay = 0;
  }

  @override
  final pi = PeerInfo();

  @override
  bool get keyboard => true;

  @override
  bool get isPeerWindows => true;

  @override
  Rect? get rect => pi.getDisplayRect(pi.currentDisplay);

  @override
  ValueChanged<String>? onRemoteWindows;
}

class _Image extends Fake with ChangeNotifier implements ImageModel {
  @override
  ui.Image? get image => null;

  @override
  int? mobileImageDisplay;
}

class _Canvas extends Fake implements CanvasModel {
  @override
  WindowFocusGeometry? windowFocus;
}

class _Texture extends Fake implements TextureModel {
  final id = 42.obs;

  @override
  RxInt getTextureId(int display) => id;
}

class _Input extends Fake implements InputModel {
  @override
  final relativeMouseMode = false.obs;
  @override
  bool ctrl = false;
  @override
  bool alt = false;
  @override
  bool shift = false;
  @override
  bool command = false;
}

class _Session extends Fake implements FFI {
  _Session(this.ffiModel);

  @override
  final FfiModel ffiModel;
  @override
  final CanvasModel canvasModel = _Canvas();
  @override
  final InputModel inputModel = _Input();
  @override
  final TextureModel textureModel = _Texture();
  @override
  final UuidValue sessionId = const Uuid().v4obj();
}

void main() {
  late _Binding binding;
  setUp(() {
    binding = _Binding();
    platformFFI.setBindingForTesting(binding);
  });

  test('desktop video quality defaults to off and upgrades sampling when set',
      () async {
    final quality = MobileVideoQuality(
      optionKey: desktopVideoQualityOption,
      inputPixelLimit: desktopSuperResolutionMaxInputPixels,
    );
    addTearDown(quality.dispose);

    expect(quality.mode, MobileVideoQualityMode.off);
    expect(
      desktopTextureFilterQuality(isViewOriginal: true, enhancement: quality),
      FilterQuality.none,
    );
    expect(
      desktopTextureFilterQuality(isViewOriginal: false, enhancement: quality),
      FilterQuality.low,
    );

    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const Color(0xFF112233), ui.BlendMode.src);
    final picture = recorder.endRecording();
    final image = await picture.toImage(16, 16);
    addTearDown(picture.dispose);
    addTearDown(image.dispose);

    expect(
      buildDesktopEnhancedNonTexturePaint(
        image: image,
        size: const Size(32, 32),
        offsetX: 0,
        offsetY: 0,
        scale: 2,
        enhancement: quality,
      ),
      isNull,
    );

    quality.setMode(MobileVideoQualityMode.standard);
    expect(binding.options[desktopVideoQualityOption], 'standard');
    expect(
      desktopTextureFilterQuality(isViewOriginal: true, enhancement: quality),
      FilterQuality.high,
    );
    expect(
      buildDesktopEnhancedNonTexturePaint(
        image: image,
        size: const Size(32, 32),
        offsetX: 0,
        offsetY: 0,
        scale: 2,
        enhancement: quality,
      ),
      isA<CustomPaint>(),
    );

    quality.setMode(MobileVideoQualityMode.ai);
    expect(binding.options[desktopVideoQualityOption], 'ai');
    expect(
      desktopTextureFilterQuality(isViewOriginal: false, enhancement: quality),
      FilterQuality.high,
    );
  });

  test('computeDesktopFocusTextureLayout aligns source window to destination',
      () {
    const display = Rect.fromLTWH(0, 0, 1920, 1080);
    const window = Rect.fromLTWH(200, 100, 800, 600);
    const viewport = Size(1200, 600);

    for (final fit in WindowFocusFit.values) {
      final geometry =
          WindowFocusGeometry.create(window, display, viewport, fit)!;
      final layout = computeDesktopFocusTextureLayout(geometry, display);

      final mappedTopLeft = Offset(
        layout.clipRect.left +
            layout.textureRect.left +
            geometry.source.left * geometry.scaleX,
        layout.clipRect.top +
            layout.textureRect.top +
            geometry.source.top * geometry.scaleY,
      );
      final mappedBottomRight = Offset(
        layout.clipRect.left +
            layout.textureRect.left +
            geometry.source.right * geometry.scaleX,
        layout.clipRect.top +
            layout.textureRect.top +
            geometry.source.bottom * geometry.scaleY,
      );

      expect(mappedTopLeft.dx, closeTo(geometry.destination.left, 1e-6));
      expect(mappedTopLeft.dy, closeTo(geometry.destination.top, 1e-6));
      expect(mappedBottomRight.dx, closeTo(geometry.destination.right, 1e-6));
      expect(mappedBottomRight.dy, closeTo(geometry.destination.bottom, 1e-6));
    }
  });

  testWidgets('DesktopWindowFocusView crops texture and restores fallback',
      (tester) async {
    final peer = _Peer();
    final image = _Image();
    final session = _Session(peer);
    final focus = RemoteWindowFocus(
      session,
      onCrop: (_) {},
      fitOption: desktopWindowFocusFitOption,
    );
    final quality = MobileVideoQuality(
      optionKey: desktopVideoQualityOption,
      inputPixelLimit: desktopSuperResolutionMaxInputPixels,
    );
    addTearDown(focus.dispose);
    addTearDown(quality.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<FfiModel>.value(value: peer),
          ChangeNotifierProvider<ImageModel>.value(value: image),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 800,
              height: 600,
              child: AnimatedBuilder(
                animation: Listenable.merge([focus, quality]),
                builder: (_, __) => DesktopWindowFocusView(
                  focus: focus,
                  useTextureRender: true,
                  enhancement: quality,
                  wrapSurface: (child) => child,
                  fallback: () => const Text('desktop-fallback'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    expect(find.text('desktop-fallback'), findsOneWidget);
    expect(session.canvasModel.windowFocus, isNull);

    final pickFuture = focus.pick(tester.element(find.byType(Scaffold)));
    await tester.pump();
    peer.onRemoteWindows!.call(jsonEncode([
      {
        'id': '1:2',
        'title': 'Editor',
        'app': 'code.exe',
        'minimized': false,
        'x': 100,
        'y': 50,
        'width': 400,
        'height': 300,
      }
    ]));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Editor'));
    await tester.pumpAndSettle();
    await pickFuture;

    expect(find.text('desktop-fallback'), findsNothing);
    final texture = tester.widget<Texture>(find.byType(Texture));
    expect(texture.textureId, 42);
    expect(texture.filterQuality, FilterQuality.low);
    expect(session.canvasModel.windowFocus?.desktopRect,
        const Rect.fromLTWH(100, 50, 400, 300));

    quality.setMode(MobileVideoQualityMode.ai);
    await tester.pump();
    expect(
      tester.widget<Texture>(find.byType(Texture)).filterQuality,
      FilterQuality.high,
    );

    focus.clear();
    await tester.pump();
    expect(find.text('desktop-fallback'), findsOneWidget);
    expect(session.canvasModel.windowFocus, isNull);
  });

  test('window focus hides and restores desktop tab bar height independently',
      () {
    final state = stateGlobal;
    addTearDown(() {
      state.setWindowFocusHideTabBar(false);
      state.setFullscreen(false, procWnd: false);
    });
    expect(state.showTabBar.value, isTrue);
    expect(state.tabBarHeight, kDesktopRemoteTabBarHeight);

    state.setWindowFocusHideTabBar(true);
    expect(state.showTabBar.value, isFalse);
    expect(state.tabBarHeight, 0);

    state.setFullscreen(true, procWnd: false);
    expect(state.showTabBar.value, isFalse);
    expect(state.tabBarHeight, 0);

    state.setFullscreen(false, procWnd: false);
    expect(state.showTabBar.value, isFalse);
    expect(state.tabBarHeight, 0);

    state.setWindowFocusHideTabBar(false);
    expect(state.showTabBar.value, isTrue);
    expect(state.tabBarHeight, kDesktopRemoteTabBarHeight);
  });

  test(
      'collapsed focus hooks titlebar drag and min/max/close; expanded unhooks',
      () {
    final peer = _Peer();
    final session = _Session(peer);
    final focus = RemoteWindowFocus(session, onCrop: (_) {});
    addTearDown(focus.dispose);

    const windowRect = Rect.fromLTWH(100, 50, 800, 600);
    focus.selected =
        const RemoteAppWindow('1:2', 'Editor', 'code.exe', windowRect);
    session.canvasModel.windowFocus = WindowFocusGeometry.create(
      windowRect,
      const Rect.fromLTWH(0, 0, 1920, 1080),
      const Size(800, 600),
      WindowFocusFit.contain,
    );

    var toolbarCollapsed = true;
    var dragStarts = 0;
    var dragEnds = 0;
    var minimizes = 0;
    var maximizes = 0;
    var closes = 0;
    final replayedDowns = <PointerDownEvent>[];
    final interceptor = DesktopFocusTitlebarDrag(
      ffi: session,
      focus: focus,
      isEnabled: () => toolbarCollapsed,
      startLocalDrag: () => dragStarts++,
      endLocalDrag: () => dragEnds++,
      minimizeLocalWindow: () => minimizes++,
      toggleLocalMaximize: () => maximizes++,
      closeLocalWindow: () => closes++,
      replayPointerDown: replayedDowns.add,
    );

    final edge = Offset(CanvasModel.leftToEdge, CanvasModel.topToEdge);

    // 1. Drag in remote titlebar -> starts local drag, swallows down/move/cancel.
    final dragDown = PointerDownEvent(
      pointer: 1,
      kind: PointerDeviceKind.mouse,
      buttons: kPrimaryMouseButton,
      position: edge + const Offset(200, 20),
    );
    expect(interceptor.handlePointer(dragDown), isTrue);
    expect(dragStarts, 0);
    expect(
      interceptor.handlePointer(PointerMoveEvent(
        pointer: 1,
        kind: PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
        position: edge + const Offset(210, 20),
      )),
      isTrue,
    );
    expect(dragStarts, 1);
    expect(replayedDowns, isEmpty);
    expect(
      interceptor.handlePointer(PointerCancelEvent(
        pointer: 1,
        kind: PointerDeviceKind.mouse,
        position: edge + const Offset(210, 20),
      )),
      isTrue,
    );
    expect(dragEnds, 1);

    // 2. Click in remote titlebar (no drag) -> replays down and passes up.
    final clickDown = PointerDownEvent(
      pointer: 2,
      kind: PointerDeviceKind.mouse,
      buttons: kPrimaryMouseButton,
      position: edge + const Offset(200, 20),
    );
    expect(interceptor.handlePointer(clickDown), isTrue);
    expect(
      interceptor.handlePointer(PointerUpEvent(
        pointer: 2,
        kind: PointerDeviceKind.mouse,
        position: edge + const Offset(201, 20),
      )),
      isFalse,
    );
    expect(replayedDowns, [clickDown]);
    expect(dragStarts, 1);

    // 3. Top-right remote caption buttons map to local minimize / maximize / close.
    // buttonsStart = 800 - 138 = 662; slots: [662, 708), [708, 754), [754, 800].
    for (final (pointer, x) in [(3, 680.0), (4, 730.0), (5, 780.0)]) {
      expect(
        interceptor.handlePointer(PointerDownEvent(
          pointer: pointer,
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryMouseButton,
          position: edge + Offset(x, 20),
        )),
        isTrue,
      );
      expect(
        interceptor.handlePointer(PointerUpEvent(
          pointer: pointer,
          kind: PointerDeviceKind.mouse,
          position: edge + Offset(x, 20),
        )),
        isTrue,
      );
    }
    expect(minimizes, 1);
    expect(maximizes, 1);
    expect(closes, 1);

    // 4. Dragging off a caption button before release cancels cleanly.
    expect(
      interceptor.handlePointer(PointerDownEvent(
        pointer: 6,
        kind: PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
        position: edge + const Offset(780, 20),
      )),
      isTrue,
    );
    expect(
      interceptor.handlePointer(PointerUpEvent(
        pointer: 6,
        kind: PointerDeviceKind.mouse,
        position: edge + const Offset(400, 200),
      )),
      isTrue,
    );
    expect(closes, 1);

    // 5. Client area below titlebar passes through unhooked.
    expect(
      interceptor.handlePointer(PointerDownEvent(
        pointer: 7,
        kind: PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
        position: edge + const Offset(200, 200),
      )),
      isFalse,
    );

    // 6. Expanding toolbar unhooks both titlebar drag and caption buttons.
    toolbarCollapsed = false;
    expect(
      interceptor.handlePointer(PointerDownEvent(
        pointer: 8,
        kind: PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
        position: edge + const Offset(200, 20),
      )),
      isFalse,
    );
    expect(
      interceptor.handlePointer(PointerDownEvent(
        pointer: 9,
        kind: PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
        position: edge + const Offset(780, 20),
      )),
      isFalse,
    );
    expect(closes, 1);
  });

  test('DesktopFocusWindowFitter removes letterbox bars across DPI and toggles',
      () {
    const screen = Rect.fromLTWH(0, 0, 1920, 1040);

    // 1. Initial fit on Windows 1.5x DPI with Win32 magic frame + tab bar.
    const current = Rect.fromLTWH(100, 80, 1516, 909); // media 1000x600 @1.5x
    final initial = DesktopFocusWindowFitter.computeTargetFrame(
      remoteVisibleSize: const Size(800, 600),
      currentFrame: current,
      mediaSize: const Size(1000, 600),
      visibleScreenFrame: screen,
      frameScale: 1.5,
      horizontalEdges: 2,
      verticalEdges: 30, // 28px tab bar + 2px border
      reason: DesktopFocusFitReason.initial,
    )!;
    // overheadW = 2*1.5 + 16 = 19, overheadH = 30*1.5 + 9 = 54
    expect(initial.width, 819);
    expect(initial.height, 654);

    // Already fitted -> returns null (no resize loop).
    expect(
      DesktopFocusWindowFitter.computeTargetFrame(
        remoteVisibleSize: const Size(800, 600),
        currentFrame: initial,
        mediaSize: Size((initial.width - 16) / 1.5, (initial.height - 9) / 1.5),
        visibleScreenFrame: screen,
        frameScale: 1.5,
        horizontalEdges: 2,
        verticalEdges: 30,
        reason: DesktopFocusFitReason.userResize,
      ),
      isNull,
    );

    // 2. Collapsing toolbar removes 28px logical (42px physical) tab bar cleanly.
    final collapsed = DesktopFocusWindowFitter.computeTargetFrame(
      remoteVisibleSize: const Size(800, 600),
      currentFrame: initial,
      mediaSize: Size((initial.width - 16) / 1.5, (initial.height - 9) / 1.5),
      visibleScreenFrame: screen,
      frameScale: 1.5,
      horizontalEdges: 2,
      verticalEdges: 2,
      reason: DesktopFocusFitReason.tabBarToggled,
    )!;
    expect(collapsed.width, 819);
    expect(collapsed.height, 612);

    // 3. Oversized remote window scales down inside screen while keeping aspect.
    final clamped = DesktopFocusWindowFitter.computeTargetFrame(
      remoteVisibleSize: const Size(2400, 1800),
      currentFrame: const Rect.fromLTWH(50, 50, 1000, 700),
      mediaSize: const Size(1000, 700),
      visibleScreenFrame: screen,
      frameScale: 1.0,
      horizontalEdges: 2,
      verticalEdges: 2,
      reason: DesktopFocusFitReason.initial,
    )!;
    expect(clamped.height, lessThanOrEqualTo(screen.height));
    expect((clamped.width - 2) / (clamped.height - 2), closeTo(4 / 3, 0.01));

    // 4. Manual width resize snaps height to match aspect ratio.
    final snapped = DesktopFocusWindowFitter.computeTargetFrame(
      remoteVisibleSize: const Size(800, 600),
      currentFrame: const Rect.fromLTWH(50, 50, 1002, 602),
      mediaSize: const Size(1002, 602),
      visibleScreenFrame: screen,
      frameScale: 1.0,
      horizontalEdges: 2,
      verticalEdges: 2,
      reason: DesktopFocusFitReason.userResize,
      previousCanvasSize: const Size(800, 600),
    )!;
    expect(snapped.width, 1002);
    expect(snapped.height, 752);
  });

  test('focus activation, tiling message, and multi-display matching', () async {
    final peer = _Peer();
    final session = _Session(peer);
    final focus = RemoteWindowFocus(session, onCrop: (_) {});
    addTearDown(focus.dispose);

    const window = RemoteAppWindow(
      '10:20',
      'Browser',
      'chrome.exe',
      Rect.fromLTWH(2000, 100, 800, 600),
    );
    expect(RemoteAppWindow.parse(window.toJson())?.id, '10:20');
    expect(
      findDisplayIndexForRemoteWindow(
        window,
        const [
          Rect.fromLTWH(0, 0, 1920, 1080),
          Rect.fromLTWH(1920, 0, 1920, 1080),
        ],
      ),
      1,
    );

    focus.selectWindow('10:20',
        initial: const RemoteAppWindow(
          '10:20',
          'Browser',
          'chrome.exe',
          Rect.fromLTWH(100, 100, 800, 600),
        ));
    await focus.activateSelected();
    await focus.tileWindows(
      ['10:20', '30:40'],
      const Rect.fromLTWH(0, 0, 1920, 1080),
    );

    expect(
      binding.sentPointers
          .where((e) => e['k'] == 'activate-remote-window' && e['v'] == '10:20')
          .length,
      2,
    );
    final tile = binding.sentPointers
        .firstWhere((e) => e['k'] == 'tile-remote-windows');
    expect(tile['v']['ids'], ['10:20', '30:40']);
    expect(tile['v']['width'], 1920);
    expect(tile['v']['height'], 1080);
  });

  test('RemoteAppWindow preserves icon across deduped polls and title updates',
      () {
    final peer = _Peer();
    final session = _Session(peer);
    final focus = RemoteWindowFocus(session, onCrop: (_) {});
    addTearDown(focus.dispose);

    final pngBytes = Uint8List.fromList([137, 80, 78, 71, 1, 2, 3, 4]);
    final win = RemoteAppWindow(
      '7:8',
      'Tab 1 - Chrome',
      'chrome.exe',
      const Rect.fromLTWH(100, 100, 800, 600),
      iconPng: pngBytes,
    );
    final parsed = RemoteAppWindow.parse(win.toJson());
    expect(parsed?.iconPng, pngBytes);

    var notifications = 0;
    focus.addListener(() => notifications++);
    focus.selectWindow('7:8', initial: win);
    final afterInitial = notifications;

    // Poll with omitted icon and unchanged title: icon stays cached, no extra notify.
    peer.onRemoteWindows!.call(jsonEncode([
      {
        'id': '7:8',
        'title': 'Tab 1 - Chrome',
        'app': 'chrome.exe',
        'minimized': false,
        'x': 100,
        'y': 100,
        'width': 800,
        'height': 600,
      }
    ]));
    expect(focus.selected?.iconPng, pngBytes);
    expect(notifications, afterInitial);

    // Poll with updated remote window title: updates selected title while keeping icon.
    peer.onRemoteWindows!.call(jsonEncode([
      {
        'id': '7:8',
        'title': 'Tab 2 - Chrome',
        'app': 'chrome.exe',
        'minimized': false,
        'x': 100,
        'y': 100,
        'width': 800,
        'height': 600,
      }
    ]));
    expect(focus.selected?.title, 'Tab 2 - Chrome');
    expect(focus.selected?.iconPng, pngBytes);
    expect(notifications, greaterThan(afterInitial));

    // Poll with flash_seq updates selected flashSeq and notifies listeners.
    final beforeFlash = notifications;
    peer.onRemoteWindows!.call(jsonEncode([
      {
        'id': '7:8',
        'title': 'Tab 2 - Chrome',
        'app': 'chrome.exe',
        'minimized': false,
        'x': 100,
        'y': 100,
        'width': 800,
        'height': 600,
        'flash_seq': 3,
      }
    ]));
    expect(focus.selected?.flashSeq, 3);
    expect(notifications, greaterThan(beforeFlash));
  });

  test('focus taskbar title and AppUserModelID formatting', () {
    const chrome = RemoteAppWindow(
      '1:2',
      '  Docs - Chrome  ',
      'chrome.exe',
      Rect.fromLTWH(0, 0, 800, 600),
    );
    expect(
      buildFocusTaskbarTitle(chrome, fallbackTitle: '123456 - RustDesk'),
      'Docs - Chrome',
    );
    const untitled = RemoteAppWindow(
      '1:2',
      '   ',
      'code.exe',
      Rect.fromLTWH(0, 0, 800, 600),
    );
    expect(
      buildFocusTaskbarTitle(untitled, fallbackTitle: '123456 - RustDesk'),
      'code.exe',
    );

    final chromeId =
        buildFocusAppUserModelId(peerId: '123 456', window: chrome);
    expect(chromeId, 'RustDesk.Focus.123_456.chrome.exe');
    expect(chromeId.length, lessThanOrEqualTo(120));

    const wechat = RemoteAppWindow(
      '1:3',
      '微信',
      '微信.exe',
      Rect.fromLTWH(0, 0, 800, 600),
    );
    const dingtalk = RemoteAppWindow(
      '1:4',
      '钉钉',
      '钉钉.exe',
      Rect.fromLTWH(0, 0, 800, 600),
    );
    final wechatId =
        buildFocusAppUserModelId(peerId: '123456', window: wechat);
    final dingtalkId =
        buildFocusAppUserModelId(peerId: '123456', window: dingtalk);
    expect(wechatId, isNot(equals(dingtalkId)));
    expect(RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(wechatId), isTrue);
    expect(wechatId.length, lessThanOrEqualTo(120));
  });
}
