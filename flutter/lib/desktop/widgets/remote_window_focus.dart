import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';
import 'package:window_size/window_size.dart' as window_size;

import '../../common.dart';
import '../../common/widgets/dialog.dart';
import '../../consts.dart';
import '../../generated_bridge.dart'
    if (dart.library.html) '../../web/bridge.dart';
import '../../mobile/widgets/mobile_video_quality.dart';
import '../../mobile/widgets/remote_window_focus.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../../models/state_model.dart';
import '../../models/window_focus_geometry.dart';
import '../../utils/multi_window_manager.dart';
import 'tabbar_widget.dart' show toggleMaximize;

const desktopVideoQualityOption = 'desktop-video-quality';
const desktopWindowFocusFitOption = 'desktop-window-focus-fit';
const desktopSuperResolutionMaxInputPixels = 1920 * 1080;

bool get desktopSupportsWindowFocusAndEnhancement =>
    !isWeb && (isWindows || isMacOS);

MobileVideoQuality? createDesktopVideoQuality() =>
    desktopSupportsWindowFocusAndEnhancement
        ? MobileVideoQuality(
            optionKey: desktopVideoQualityOption,
            inputPixelLimit: desktopSuperResolutionMaxInputPixels,
          )
        : null;

RemoteWindowFocus? createDesktopWindowFocus(FFI ffi) =>
    desktopSupportsWindowFocusAndEnhancement
        ? RemoteWindowFocus(
            ffi,
            onCrop: (_) {},
            fitOption: desktopWindowFocusFitOption,
          )
        : null;

FilterQuality desktopTextureFilterQuality({
  required bool isViewOriginal,
  MobileVideoQuality? enhancement,
}) {
  if (enhancement != null && enhancement.mode != MobileVideoQualityMode.off) {
    return FilterQuality.high;
  }
  return isViewOriginal ? FilterQuality.none : FilterQuality.low;
}

FilterQuality desktopWindowFocusFilterQuality({
  required WindowFocusGeometry geometry,
  MobileVideoQuality? enhancement,
}) {
  if (enhancement != null && enhancement.mode != MobileVideoQualityMode.off) {
    return FilterQuality.high;
  }
  final isOriginalScale = (geometry.scaleX - 1.0).abs() < 0.001 &&
      (geometry.scaleY - 1.0).abs() < 0.001;
  return isOriginalScale ? FilterQuality.none : FilterQuality.low;
}

Widget? buildDesktopEnhancedNonTexturePaint({
  required ui.Image? image,
  required Size size,
  required double offsetX,
  required double offsetY,
  required double scale,
  required MobileVideoQuality? enhancement,
}) {
  if (enhancement == null ||
      enhancement.mode == MobileVideoQualityMode.off ||
      image == null ||
      !scale.isFinite ||
      scale <= 0) {
    return null;
  }
  final region =
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble());
  final frame = enhancement.sample(image, region);
  final destination = Rect.fromLTWH(
    (offsetX / scale).truncateToDouble() * scale,
    (offsetY / scale).truncateToDouble() * scale,
    region.width * scale,
    region.height * scale,
  );
  return CustomPaint(
    size: size,
    painter: MobileEnhancedFramePainter(
      frame,
      destination,
      enhancement.filterQuality,
    ),
  );
}

({Rect clipRect, Rect textureRect}) computeDesktopFocusTextureLayout(
  WindowFocusGeometry geometry,
  Rect display,
) {
  final clipRect = geometry.destination.intersect(geometry.viewport);
  final textureRect = Rect.fromLTWH(
    geometry.destination.left -
        clipRect.left -
        geometry.source.left * geometry.scaleX,
    geometry.destination.top -
        clipRect.top -
        geometry.source.top * geometry.scaleY,
    display.width * geometry.scaleX,
    display.height * geometry.scaleY,
  );
  return (clipRect: clipRect, textureRect: textureRect);
}

class DesktopWindowFocusView extends StatelessWidget {
  const DesktopWindowFocusView({
    super.key,
    required this.focus,
    required this.useTextureRender,
    required this.enhancement,
    required this.wrapSurface,
    required this.fallback,
  });

  final RemoteWindowFocus focus;
  final bool useTextureRender;
  final MobileVideoQuality? enhancement;
  final Widget Function(Widget child) wrapSurface;
  final Widget Function() fallback;

  @override
  Widget build(BuildContext context) {
    final chosen = focus.selected;
    if (chosen == null || chosen.minimized) {
      focus.ffi.canvasModel.windowFocus = null;
      return fallback();
    }
    final ffiModel = context.watch<FfiModel>();
    final imageModel = context.watch<ImageModel>();
    final curDisplay = ffiModel.pi.currentDisplay;
    final display = ffiModel.rect;
    final validSingleDisplay = curDisplay != kAllDisplayValue &&
        curDisplay >= 0 &&
        curDisplay < ffiModel.pi.displays.length;
    if (!validSingleDisplay || display == null) {
      focus.ffi.canvasModel.windowFocus = null;
      return fallback();
    }
    return LayoutBuilder(builder: (_, bounds) {
      final image = imageModel.image;
      final frameReady = useTextureRender ||
          (image != null && imageModel.mobileImageDisplay == curDisplay);
      final rawGeometry = !frameReady
          ? null
          : WindowFocusGeometry.create(
              chosen.rect, display, bounds.biggest, focus.fit);
      final geometry = rawGeometry != null &&
              focus.fit == WindowFocusFit.contain &&
              (rawGeometry.viewport.width - rawGeometry.destination.width)
                      .abs() <=
                  2.0 &&
              (rawGeometry.viewport.height - rawGeometry.destination.height)
                      .abs() <=
                  2.0
          ? WindowFocusGeometry.create(
              chosen.rect, display, bounds.biggest, WindowFocusFit.cover)
          : rawGeometry;
      focus.ffi.canvasModel.windowFocus = geometry;
      if (geometry == null) {
        return fallback();
      }
      final filterQuality = desktopWindowFocusFilterQuality(
        geometry: geometry,
        enhancement: enhancement,
      );
      if (useTextureRender) {
        final layout = computeDesktopFocusTextureLayout(geometry, display);
        if (layout.clipRect.isEmpty) {
          return fallback();
        }
        final textureId = focus.ffi.textureModel.getTextureId(curDisplay);
        return wrapSurface(
          SizedBox.expand(
            child: Stack(
              children: [
                Positioned.fromRect(
                  rect: layout.clipRect,
                  child: ClipRect(
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned.fromRect(
                          rect: layout.textureRect,
                          child: Obx(() => Texture(
                                textureId: textureId.value,
                                filterQuality: filterQuality,
                              )),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      }
      final frame = enhancement?.sample(image!, geometry.source) ??
          (image: image!, region: geometry.source);
      return wrapSurface(
        SizedBox.expand(
          child: CustomPaint(
            painter: _DesktopFocusImagePainter(geometry, frame, filterQuality),
          ),
        ),
      );
    });
  }
}

class _DesktopFocusImagePainter extends CustomPainter {
  _DesktopFocusImagePainter(this.geometry, this.frame, this.filterQuality);

  final WindowFocusGeometry geometry;
  final MobileVideoFrame frame;
  final FilterQuality filterQuality;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.clipRect(geometry.viewport);
    canvas.drawImageRect(
      frame.image,
      frame.region,
      geometry.destination,
      Paint()..filterQuality = filterQuality,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_DesktopFocusImagePainter old) =>
      frame != old.frame ||
      filterQuality != old.filterQuality ||
      geometry != old.geometry;
}

class DesktopFocusedCursorPainter extends CustomPainter {
  DesktopFocusedCursorPainter({
    required this.geometry,
    required this.cursor,
    required this.position,
    required this.hotspot,
    required this.zoomCursor,
  });

  final WindowFocusGeometry geometry;
  final ui.Image? cursor;
  final Offset position;
  final Offset hotspot;
  final bool zoomCursor;

  @override
  void paint(Canvas canvas, Size size) {
    final shape = cursor;
    if (shape == null || !geometry.desktopRect.contains(position)) return;
    final clip = geometry.destination.intersect(geometry.viewport);
    if (clip.isEmpty) return;
    final scaleX = zoomCursor ? geometry.scaleX : 1.0;
    final scaleY = zoomCursor ? geometry.scaleY : 1.0;
    final origin = geometry.desktopToLocal(position) -
        Offset(hotspot.dx * scaleX, hotspot.dy * scaleY);
    canvas.save();
    canvas.clipRect(clip);
    canvas.drawImageRect(
      shape,
      Rect.fromLTWH(0, 0, shape.width.toDouble(), shape.height.toDouble()),
      Rect.fromLTWH(
        origin.dx,
        origin.dy,
        shape.width * scaleX,
        shape.height * scaleY,
      ),
      Paint(),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(DesktopFocusedCursorPainter old) =>
      cursor != old.cursor ||
      position != old.position ||
      hotspot != old.hotspot ||
      zoomCursor != old.zoomCursor ||
      geometry != old.geometry;
}

enum DesktopTitlebarHit { none, drag, minimize, maximize, close }

class DesktopFocusTitlebarDrag {
  DesktopFocusTitlebarDrag({
    required this.ffi,
    required this.focus,
    required bool Function() isEnabled,
    VoidCallback? startLocalDrag,
    VoidCallback? endLocalDrag,
    VoidCallback? minimizeLocalWindow,
    VoidCallback? toggleLocalMaximize,
    VoidCallback? closeLocalWindow,
    void Function(PointerDownEvent)? replayPointerDown,
  })  : _isEnabled = isEnabled,
        _startLocalDrag = startLocalDrag ?? _defaultStartLocalDrag,
        _endLocalDrag = endLocalDrag ?? _defaultEndLocalDrag,
        _minimizeLocalWindow =
            minimizeLocalWindow ?? _defaultMinimizeLocalWindow,
        _toggleLocalMaximize =
            toggleLocalMaximize ?? _defaultToggleLocalMaximize,
        _closeLocalWindow =
            closeLocalWindow ?? (() => unawaited(_defaultCloseLocalWindow(ffi))),
        _replayPointerDown =
            replayPointerDown ?? ffi.inputModel.onPointDownImage;

  static const double titlebarHeightPx = 40.0;
  static const double captionButtonsWidthPx = 138.0;
  static const double dragThresholdPx = 4.0;

  final FFI ffi;
  final RemoteWindowFocus focus;
  final bool Function() _isEnabled;
  final VoidCallback _startLocalDrag;
  final VoidCallback _endLocalDrag;
  final VoidCallback _minimizeLocalWindow;
  final VoidCallback _toggleLocalMaximize;
  final VoidCallback _closeLocalWindow;
  final void Function(PointerDownEvent) _replayPointerDown;

  PointerDownEvent? _pendingDown;
  DesktopTitlebarHit _pendingCaptionButton = DesktopTitlebarHit.none;
  int? _pendingCaptionPointer;
  bool _draggingLocalWindow = false;

  static void _defaultStartLocalDrag() {
    WindowController.fromWindowId(stateGlobal.windowId).startDragging();
  }

  static void _defaultEndLocalDrag() {
    if (isMacOS) {
      WindowController.fromWindowId(stateGlobal.windowId).setMovable(false);
    }
  }

  static void _defaultMinimizeLocalWindow() {
    WindowController.fromWindowId(stateGlobal.windowId).minimize();
  }

  static void _defaultToggleLocalMaximize() {
    toggleMaximize(false).then((maximize) {
      stateGlobal.setMaximized(maximize);
    });
  }

  static Future<void> _defaultCloseLocalWindow(FFI ffi) async {
    if (await showConnEndAuditDialogCloseCanceled(ffi: ffi)) {
      return;
    }
    closeConnection(id: ffi.id);
  }

  static DesktopTitlebarHit hitTestTitlebar(
    Offset remotePoint,
    Rect windowRect, {
    double displayScale = 1.0,
  }) {
    if (windowRect.isEmpty) return DesktopTitlebarHit.none;
    final scale = displayScale >= 1.0 ? displayScale : 1.0;
    final titlebarHeight =
        math.min(titlebarHeightPx * scale, windowRect.height * 0.25);
    final buttonsWidth =
        math.min(captionButtonsWidthPx * scale, windowRect.width * 0.35);
    final relX = remotePoint.dx - windowRect.left;
    final relY = remotePoint.dy - windowRect.top;
    if (relY < 0 || relY > titlebarHeight || relX < 0 || relX > windowRect.width) {
      return DesktopTitlebarHit.none;
    }
    final buttonsStart = windowRect.width - buttonsWidth;
    if (relX < buttonsStart) {
      return DesktopTitlebarHit.drag;
    }
    final slotWidth = buttonsWidth / 3.0;
    final offsetInButtons = relX - buttonsStart;
    if (offsetInButtons < slotWidth) {
      return DesktopTitlebarHit.minimize;
    }
    if (offsetInButtons < slotWidth * 2.0) {
      return DesktopTitlebarHit.maximize;
    }
    return DesktopTitlebarHit.close;
  }

  DesktopTitlebarHit _hitTestEvent(PointerEvent event) {
    final chosen = focus.selected;
    final geometry = ffi.canvasModel.windowFocus;
    if (chosen == null || chosen.minimized || geometry == null) {
      return DesktopTitlebarHit.none;
    }
    final local = Offset(
      event.position.dx - CanvasModel.leftToEdge,
      event.position.dy - CanvasModel.topToEdge,
    );
    final remote = geometry.localToDesktop(local);
    if (remote == null) return DesktopTitlebarHit.none;
    final pi = ffi.ffiModel.pi;
    return hitTestTitlebar(
      remote,
      chosen.rect,
      displayScale: pi.scaleOfDisplay(pi.currentDisplay),
    );
  }

  bool handlePointer(PointerEvent event) {
    if (!_isEnabled()) {
      reset();
      return false;
    }
    if (event is PointerDownEvent) {
      return _handleDown(event);
    }
    if (event is PointerMoveEvent) {
      return _handleMove(event);
    }
    if (event is PointerUpEvent) {
      return _handleUp(event);
    }
    if (event is PointerCancelEvent) {
      return _handleCancel(event);
    }
    return false;
  }

  bool _handleDown(PointerDownEvent event) {
    reset();
    final input = ffi.inputModel;
    if (input.relativeMouseMode.value ||
        input.ctrl ||
        input.alt ||
        input.shift ||
        input.command) {
      return false;
    }
    if (event.kind != PointerDeviceKind.mouse ||
        event.buttons != kPrimaryMouseButton) {
      return false;
    }
    final hit = _hitTestEvent(event);
    if (hit == DesktopTitlebarHit.none) return false;
    if (hit == DesktopTitlebarHit.drag) {
      _pendingDown = event;
      return true;
    }
    _pendingCaptionButton = hit;
    _pendingCaptionPointer = event.pointer;
    return true;
  }

  bool _handleMove(PointerMoveEvent event) {
    if (_draggingLocalWindow) return true;
    if (_pendingCaptionButton != DesktopTitlebarHit.none &&
        event.pointer == _pendingCaptionPointer) {
      return true;
    }
    final pending = _pendingDown;
    if (pending == null || event.pointer != pending.pointer) return false;
    if ((event.position - pending.position).distance < dragThresholdPx) {
      return true;
    }
    _pendingDown = null;
    _draggingLocalWindow = true;
    _startLocalDrag();
    return true;
  }

  bool _handleUp(PointerUpEvent event) {
    if (_draggingLocalWindow) {
      _draggingLocalWindow = false;
      _endLocalDrag();
      return true;
    }
    if (_pendingCaptionButton != DesktopTitlebarHit.none &&
        event.pointer == _pendingCaptionPointer) {
      final action = _pendingCaptionButton;
      _pendingCaptionButton = DesktopTitlebarHit.none;
      _pendingCaptionPointer = null;
      if (_hitTestEvent(event) == action) {
        switch (action) {
          case DesktopTitlebarHit.minimize:
            _minimizeLocalWindow();
            break;
          case DesktopTitlebarHit.maximize:
            _toggleLocalMaximize();
            break;
          case DesktopTitlebarHit.close:
            _closeLocalWindow();
            break;
          case DesktopTitlebarHit.none:
          case DesktopTitlebarHit.drag:
            break;
        }
      }
      return true;
    }
    final pending = _pendingDown;
    if (pending == null || event.pointer != pending.pointer) return false;
    _pendingDown = null;
    _replayPointerDown(pending);
    return false;
  }

  bool _handleCancel(PointerCancelEvent event) {
    if (_draggingLocalWindow) {
      _draggingLocalWindow = false;
      _endLocalDrag();
      return true;
    }
    if (_pendingCaptionButton != DesktopTitlebarHit.none &&
        event.pointer == _pendingCaptionPointer) {
      _pendingCaptionButton = DesktopTitlebarHit.none;
      _pendingCaptionPointer = null;
      return true;
    }
    if (_pendingDown != null && event.pointer == _pendingDown!.pointer) {
      _pendingDown = null;
      return true;
    }
    return false;
  }

  void reset() {
    _pendingDown = null;
    _pendingCaptionButton = DesktopTitlebarHit.none;
    _pendingCaptionPointer = null;
    if (_draggingLocalWindow) {
      _draggingLocalWindow = false;
      _endLocalDrag();
    }
  }
}

enum DesktopFocusFitReason { initial, remoteChanged, tabBarToggled, userResize }

class DesktopFocusWindowFitter {
  DesktopFocusWindowFitter({
    required this.ffi,
    required this.focus,
    required bool Function() isSelectedTab,
  }) : _isSelectedTab = isSelectedTab;

  final FFI ffi;
  final RemoteWindowFocus focus;
  final bool Function() _isSelectedTab;

  Rect? _preFocusFrame;
  bool _preFocusMaximized = false;
  Size? _lastRemoteSize;
  Size? _lastFittedCanvasSize;
  bool? _lastHideTabBar;
  Timer? _resizeDebounce;
  bool _applying = false;
  bool _disposed = false;

  static Rect? computeTargetFrame({
    required Size remoteVisibleSize,
    required Rect currentFrame,
    required Size mediaSize,
    required Rect visibleScreenFrame,
    required double frameScale,
    required double horizontalEdges,
    required double verticalEdges,
    required DesktopFocusFitReason reason,
    Size? previousCanvasSize,
    double remoteDisplayScale = 1.0,
  }) {
    if (remoteVisibleSize.width <= 0 ||
        remoteVisibleSize.height <= 0 ||
        mediaSize.width <= 0 ||
        mediaSize.height <= 0 ||
        visibleScreenFrame.width <= 0 ||
        visibleScreenFrame.height <= 0) {
      return null;
    }
    final magicWidth = currentFrame.width - mediaSize.width * frameScale;
    final magicHeight = currentFrame.height - mediaSize.height * frameScale;
    if (magicWidth < -0.5 || magicHeight < -0.5) return null;

    final overheadW = horizontalEdges * frameScale + magicWidth;
    final overheadH = verticalEdges * frameScale + magicHeight;
    final maxCanvasW = visibleScreenFrame.width - overheadW;
    final maxCanvasH = visibleScreenFrame.height - overheadH;
    if (maxCanvasW < 100 || maxCanvasH < 100) return null;

    final aspect = remoteVisibleSize.width / remoteVisibleSize.height;
    final curCanvasW = math.max(1.0, currentFrame.width - overheadW);
    final curCanvasH = math.max(1.0, currentFrame.height - overheadH);

    double canvasW;
    double canvasH;
    if (reason == DesktopFocusFitReason.initial ||
        reason == DesktopFocusFitReason.remoteChanged) {
      final remoteScale =
          frameScale > 1.0 ? 1.0 : math.max(1.0, remoteDisplayScale);
      final baseW = remoteVisibleSize.width / remoteScale;
      final baseH = remoteVisibleSize.height / remoteScale;
      final fit =
          math.min(1.0, math.min(maxCanvasW / baseW, maxCanvasH / baseH));
      canvasW = baseW * fit;
      canvasH = baseH * fit;
    } else if (reason == DesktopFocusFitReason.tabBarToggled) {
      canvasW = math.min(curCanvasW, maxCanvasW);
      canvasH = canvasW / aspect;
      if (canvasH > maxCanvasH) {
        canvasH = maxCanvasH;
        canvasW = canvasH * aspect;
      }
    } else {
      final prev = previousCanvasSize;
      final widthDelta = prev == null ? 0.0 : (curCanvasW - prev.width).abs();
      final heightDelta =
          prev == null ? 0.0 : (curCanvasH - prev.height).abs();
      if (heightDelta > widthDelta + 1.0) {
        canvasH = math.min(curCanvasH, maxCanvasH);
        canvasW = canvasH * aspect;
        if (canvasW > maxCanvasW) {
          canvasW = maxCanvasW;
          canvasH = canvasW / aspect;
        }
      } else {
        canvasW = math.min(curCanvasW, maxCanvasW);
        canvasH = canvasW / aspect;
        if (canvasH > maxCanvasH) {
          canvasH = maxCanvasH;
          canvasW = canvasH * aspect;
        }
      }
    }

    final minW = math.min(240.0 * frameScale, maxCanvasW);
    final minH = math.min(160.0 * frameScale, maxCanvasH);
    if (canvasW < minW || canvasH < minH) {
      final up = math.max(minW / canvasW, minH / canvasH);
      final maxUp = math.min(maxCanvasW / canvasW, maxCanvasH / canvasH);
      final factor = math.min(up, maxUp);
      if (factor > 1.0) {
        canvasW *= factor;
        canvasH *= factor;
      }
    }

    final width = (canvasW + overheadW).roundToDouble();
    final height = (canvasH + overheadH).roundToDouble();
    if ((width - currentFrame.width).abs() <= 2.0 &&
        (height - currentFrame.height).abs() <= 2.0) {
      return null;
    }

    var left = currentFrame.left;
    var top = currentFrame.top;
    if (left + width > visibleScreenFrame.right) {
      left = visibleScreenFrame.right - width;
    }
    if (top + height > visibleScreenFrame.bottom) {
      top = visibleScreenFrame.bottom - height;
    }
    if (left < visibleScreenFrame.left) left = visibleScreenFrame.left;
    if (top < visibleScreenFrame.top) top = visibleScreenFrame.top;
    return Rect.fromLTWH(
        left.roundToDouble(), top.roundToDouble(), width, height);
  }

  void onFocusOrChromeChanged() {
    if (_disposed || !_isSelectedTab()) return;
    final chosen = focus.selected;
    if (chosen == null) {
      _resizeDebounce?.cancel();
      _lastRemoteSize = null;
      _lastFittedCanvasSize = null;
      _lastHideTabBar = null;
      unawaited(_restorePreFocusFrame());
      return;
    }
    if (chosen.minimized || focus.fit != WindowFocusFit.contain) return;
    final display = ffi.ffiModel.rect;
    if (display == null) return;
    final visible = chosen.rect.intersect(display);
    if (visible.isEmpty) return;

    final remoteSize = visible.size;
    final hideTabBar = stateGlobal.windowFocusHideTabBar.value;
    final DesktopFocusFitReason? reason;
    if (_lastRemoteSize == null) {
      reason = DesktopFocusFitReason.initial;
    } else if (_lastRemoteSize != remoteSize) {
      reason = DesktopFocusFitReason.remoteChanged;
    } else if (_lastHideTabBar != hideTabBar) {
      reason = DesktopFocusFitReason.tabBarToggled;
    } else {
      reason = null;
    }
    _lastRemoteSize = remoteSize;
    _lastHideTabBar = hideTabBar;
    if (reason != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_disposed) unawaited(_applyFit(reason!));
      });
    }
  }

  void scheduleUserResizeSnap() {
    if (_disposed || _applying || !_isSelectedTab()) return;
    final chosen = focus.selected;
    if (chosen == null ||
        chosen.minimized ||
        focus.fit != WindowFocusFit.contain ||
        stateGlobal.fullscreen.isTrue ||
        stateGlobal.isMaximized.isTrue) {
      return;
    }
    _resizeDebounce?.cancel();
    _resizeDebounce = Timer(const Duration(milliseconds: 180), () {
      if (!_disposed) {
        unawaited(_applyFit(DesktopFocusFitReason.userResize));
      }
    });
  }

  Future<void> _applyFit(DesktopFocusFitReason reason) async {
    if (_disposed || _applying || !_isSelectedTab()) return;
    final chosen = focus.selected;
    if (chosen == null ||
        chosen.minimized ||
        focus.fit != WindowFocusFit.contain ||
        stateGlobal.fullscreen.isTrue) {
      return;
    }
    final display = ffi.ffiModel.rect;
    if (display == null) return;
    final visible = chosen.rect.intersect(display);
    if (visible.isEmpty) return;

    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (views.isEmpty) return;
    final view = views.first;
    final wc = WindowController.fromWindowId(stateGlobal.windowId);

    _applying = true;
    try {
      final isMaximized = await wc.isMaximized();
      if (_disposed) return;
      if (isMaximized) {
        if (reason != DesktopFocusFitReason.initial) return;
        if (_preFocusFrame == null) {
          _preFocusMaximized = true;
        }
        await wc.unmaximize();
        stateGlobal.setMaximized(false);
        await Future.delayed(const Duration(milliseconds: 120));
        if (_disposed || focus.selected == null) return;
      }

      final screen = (await window_size.getWindowInfo()).screen;
      if (_disposed || screen == null) return;
      final currentFrame = await wc.getFrame();
      if (_disposed || focus.selected == null) return;

      if (_preFocusFrame == null && !_preFocusMaximized) {
        _preFocusFrame = currentFrame;
      }

      final frameScale = isWindows ? screen.scaleFactor : 1.0;
      final mediaSize = MediaQueryData.fromView(view).size;
      final horizontalEdges = CanvasModel.leftToEdge + CanvasModel.rightToEdge;
      final verticalEdges = CanvasModel.topToEdge + CanvasModel.bottomToEdge;
      final pi = ffi.ffiModel.pi;
      final target = computeTargetFrame(
        remoteVisibleSize: visible.size,
        currentFrame: currentFrame,
        mediaSize: mediaSize,
        visibleScreenFrame: screen.visibleFrame,
        frameScale: frameScale,
        horizontalEdges: horizontalEdges,
        verticalEdges: verticalEdges,
        reason: reason,
        previousCanvasSize: _lastFittedCanvasSize,
        remoteDisplayScale: pi.scaleOfDisplay(pi.currentDisplay),
      );
      final magicW = currentFrame.width - mediaSize.width * frameScale;
      final magicH = currentFrame.height - mediaSize.height * frameScale;
      final overheadW = horizontalEdges * frameScale + magicW;
      final overheadH = verticalEdges * frameScale + magicH;
      if (target != null) {
        await wc.setFrame(target);
        _lastFittedCanvasSize = Size(
          math.max(1.0, target.width - overheadW),
          math.max(1.0, target.height - overheadH),
        );
      } else {
        _lastFittedCanvasSize = Size(
          math.max(1.0, currentFrame.width - overheadW),
          math.max(1.0, currentFrame.height - overheadH),
        );
      }
    } catch (e) {
      debugPrint('Desktop focus window auto-fit failed: $e');
    } finally {
      _applying = false;
    }
  }

  Future<void> _restorePreFocusFrame() async {
    final savedFrame = _preFocusFrame;
    final wasMaximized = _preFocusMaximized;
    _preFocusFrame = null;
    _preFocusMaximized = false;
    if (_disposed ||
        stateGlobal.fullscreen.isTrue ||
        (savedFrame == null && !wasMaximized)) {
      return;
    }
    try {
      final wc = WindowController.fromWindowId(stateGlobal.windowId);
      if (wasMaximized) {
        await wc.maximize();
        stateGlobal.setMaximized(true);
      } else if (savedFrame != null) {
        await wc.setFrame(savedFrame);
      }
    } catch (e) {
      debugPrint('Desktop focus window restore failed: $e');
    }
  }

  void dispose() {
    _disposed = true;
    _resizeDebounce?.cancel();
    _preFocusFrame = null;
    _preFocusMaximized = false;
  }
}

const _kWindowTaskbarChannel =
    MethodChannel('org.rustdesk.rustdesk/window_taskbar');

String _shortStableHash(String value) {
  var hash = 0x811c9dc5;
  for (final unit in value.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

String buildFocusTaskbarTitle(
  RemoteAppWindow window, {
  required String fallbackTitle,
}) {
  final title = window.title.trim();
  if (title.isNotEmpty) return title;
  final app = window.app.trim();
  if (app.isNotEmpty) return app;
  return fallbackTitle;
}

String buildFocusAppUserModelId({
  required String peerId,
  required RemoteAppWindow window,
}) {
  String sanitize(String input) => input
      .trim()
      .replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_')
      .replaceAll(RegExp(r'_+'), '_')
      .replaceAll(RegExp(r'^[._]+|[._]+$'), '');

  final safePeer = sanitize(peerId);
  final rawApp = window.app.trim().isNotEmpty ? window.app.trim() : window.id;
  final safeApp = sanitize(rawApp);
  final needsHash = safeApp.isEmpty ||
      rawApp.codeUnits.any((c) => c > 0x7f) ||
      safeApp.length > 64;
  final peerPart = safePeer.isEmpty ? 'peer' : safePeer;
  final appPart = needsHash
      ? '${safeApp.isEmpty ? 'app' : safeApp.substring(0, math.min(24, safeApp.length))}.${_shortStableHash(rawApp)}'
      : safeApp;
  final combined = 'RustDesk.Focus.$peerPart.$appPart';
  return combined.length <= 120 ? combined : combined.substring(0, 120);
}

class DesktopFocusTaskbarSync {
  static bool _overridden = false;
  static String? _activeTitleKey;
  static String? _activeAppId;
  static Uint8List? _activeIconPng;
  static int _generation = 0;
  static String? _lastFlashWindowKey;
  static int _lastFlashSeq = 0;
  static bool _flashingActive = false;

  static Uint8List? _decodedSourcePng;
  static int _decodedWidth = 0;
  static int _decodedHeight = 0;
  static Uint8List? _decodedRgba;

  static void sync({
    required String peerId,
    required RemoteAppWindow? selected,
    required bool isSelectedTab,
  }) {
    if (!(isWindows || isMacOS) ||
        isWeb ||
        !isSelectedTab ||
        stateGlobal.windowId == kMainWindowId) {
      return;
    }
    if (selected == null || selected.minimized) {
      _clear(peerId: peerId, restoreTitle: true);
      return;
    }

    final fallbackTitle = getWindowNameWithId(peerId);
    final title = buildFocusTaskbarTitle(selected, fallbackTitle: fallbackTitle);
    final titleKey = '$peerId\x00$title';
    if (_activeTitleKey != titleKey) {
      _activeTitleKey = titleKey;
      unawaited(WindowController.fromWindowId(stateGlobal.windowId)
          .setTitle(title)
          .catchError((_) {}));
    }

    _syncFlash(peerId: peerId, selected: selected);

    final appId = buildFocusAppUserModelId(peerId: peerId, window: selected);
    final iconPng = selected.iconPng;
    final iconUnchanged = _bytesEqual(_activeIconPng, iconPng);
    if (_overridden && _activeAppId == appId && iconUnchanged) {
      return;
    }

    _overridden = true;
    _activeAppId = appId;
    _activeIconPng = iconPng;
    final gen = ++_generation;
    unawaited(_applyPresentation(gen: gen, appId: appId, iconPng: iconPng));
  }

  static void clearIfActive({
    required String peerId,
    required bool isSelectedTab,
  }) {
    if (!(isWindows || isMacOS) ||
        isWeb ||
        !isSelectedTab ||
        stateGlobal.windowId == kMainWindowId) {
      return;
    }
    _clear(peerId: peerId, restoreTitle: true);
  }

  static void _syncFlash({
    required String peerId,
    required RemoteAppWindow selected,
  }) {
    final windowKey = '$peerId\x00${selected.id}';
    if (_lastFlashWindowKey != windowKey) {
      if (_flashingActive) {
        _flashingActive = false;
        unawaited(_kWindowTaskbarChannel
            .invokeMethod<void>('flashFocusWindow', const {'active': false})
            .catchError((_) {}));
      }
      _lastFlashWindowKey = windowKey;
      _lastFlashSeq = selected.flashSeq;
      return;
    }
    final seq = selected.flashSeq;
    if (seq > 0 && seq != _lastFlashSeq) {
      _lastFlashSeq = seq;
      _flashingActive = true;
      unawaited(_kWindowTaskbarChannel
          .invokeMethod<void>('flashFocusWindow', const {'active': true})
          .catchError((_) {}));
    } else if (seq == 0 && _flashingActive) {
      _lastFlashSeq = 0;
      _flashingActive = false;
      unawaited(_kWindowTaskbarChannel
          .invokeMethod<void>('flashFocusWindow', const {'active': false})
          .catchError((_) {}));
    }
  }

  static void _clear({required String peerId, required bool restoreTitle}) {
    if (!_overridden && _activeTitleKey == null && !_flashingActive) return;
    _overridden = false;
    _activeTitleKey = null;
    _activeAppId = null;
    _activeIconPng = null;
    _lastFlashWindowKey = null;
    _lastFlashSeq = 0;
    _flashingActive = false;
    _generation++;
    if (restoreTitle) {
      unawaited(WindowController.fromWindowId(stateGlobal.windowId)
          .setTitle(getWindowNameWithId(peerId))
          .catchError((_) {}));
    }
    unawaited(_kWindowTaskbarChannel
        .invokeMethod<void>('clearFocusPresentation')
        .catchError((_) {}));
  }

  static bool _bytesEqual(Uint8List? a, Uint8List? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static Future<void> _applyPresentation({
    required int gen,
    required String appId,
    required Uint8List? iconPng,
  }) async {
    if (isMacOS) {
      if (gen != _generation) return;
      try {
        await _kWindowTaskbarChannel.invokeMethod<void>(
          'setFocusPresentation',
          <String, dynamic>{
            if (iconPng != null && iconPng.isNotEmpty) 'png': iconPng,
          },
        );
      } catch (e) {
        debugPrint('Failed to update macOS focus Dock presentation: $e');
      }
      return;
    }
    int width = 0;
    int height = 0;
    Uint8List? rgba;
    if (iconPng != null && iconPng.isNotEmpty) {
      if (_bytesEqual(_decodedSourcePng, iconPng) && _decodedRgba != null) {
        width = _decodedWidth;
        height = _decodedHeight;
        rgba = _decodedRgba;
      } else {
        final decoded = await _decodePngToRgba(iconPng);
        if (gen != _generation) return;
        if (decoded != null) {
          _decodedSourcePng = iconPng;
          _decodedWidth = decoded.width;
          _decodedHeight = decoded.height;
          _decodedRgba = decoded.rgba;
          width = decoded.width;
          height = decoded.height;
          rgba = decoded.rgba;
        }
      }
    }
    if (gen != _generation) return;
    try {
      await _kWindowTaskbarChannel.invokeMethod<void>(
        'setFocusPresentation',
        <String, dynamic>{
          'appId': appId,
          if (rgba != null && width > 0 && height > 0) ...{
            'width': width,
            'height': height,
            'rgba': rgba,
          },
        },
      );
    } catch (e) {
      debugPrint('Failed to update Windows focus taskbar presentation: $e');
    }
  }

  static Future<({int width, int height, Uint8List rgba})?> _decodePngToRgba(
    Uint8List png,
  ) async {
    ui.Codec? codec;
    ui.Image? image;
    try {
      codec = await ui.instantiateImageCodec(png);
      final frame = await codec.getNextFrame();
      image = frame.image;
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null || image.width <= 0 || image.height <= 0) {
        return null;
      }
      return (
        width: image.width,
        height: image.height,
        rgba: data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      );
    } catch (e) {
      debugPrint('Failed to decode remote window icon PNG: $e');
      return null;
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }
}

int findDisplayIndexForRemoteWindow(
  RemoteAppWindow window,
  List<Rect> displayRects, {
  int fallbackDisplay = 0,
}) {
  if (window.minimized || displayRects.isEmpty) {
    return fallbackDisplay == kAllDisplayValue ? 0 : fallbackDisplay;
  }
  var bestIndex = fallbackDisplay == kAllDisplayValue ? 0 : fallbackDisplay;
  var largest = 0.0;
  for (var i = 0; i < displayRects.length; i++) {
    final area = window.rect.intersect(displayRects[i]);
    if (area.isEmpty) continue;
    final px = area.width * area.height;
    if (px > largest) {
      largest = px;
      bestIndex = i;
    }
  }
  return bestIndex;
}

Future<void> showPreSessionWindowFocusPicker(
  BuildContext context, {
  required String peerId,
  String password = '',
  bool isSharedPassword = false,
  bool? forceRelay,
}) async {
  if (!desktopSupportsWindowFocusAndEnhancement) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (dialogContext) => _PreSessionWindowFocusDialog(
      peerId: peerId,
      password: password,
      isSharedPassword: isSharedPassword,
      forceRelay: forceRelay,
    ),
  );
}

class _PreSessionWindowFocusDialog extends StatefulWidget {
  const _PreSessionWindowFocusDialog({
    required this.peerId,
    required this.password,
    required this.isSharedPassword,
    this.forceRelay,
  });

  final String peerId;
  final String password;
  final bool isSharedPassword;
  final bool? forceRelay;

  @override
  State<_PreSessionWindowFocusDialog> createState() =>
      _PreSessionWindowFocusDialogState();
}

class _PreSessionWindowFocusDialogState
    extends State<_PreSessionWindowFocusDialog> {
  List<RemoteAppWindow>? _windows;
  String? _statusMessage;
  bool _needsPassword = false;
  String? _passwordError;
  bool _rememberPassword = true;
  final _passwordController = TextEditingController();
  String _effectivePassword = '';
  bool _effectiveIsSharedPassword = false;

  int? _existingWindowId;
  int _existingDisplay = 0;
  List<Rect> _existingDisplays = const [];

  SessionID? _probeSessionId;
  StreamSubscription<EventToUI>? _probeSub;
  Timer? _retryTimer;
  bool _probePeerWindows = false;
  bool _probePeerSupportsFocus = false;
  bool _probeKeyboardPerm = true;
  bool _probePeerReady = false;
  Future<void>? _closeFuture;
  bool get _closingProbe => _closeFuture != null;

  @override
  void initState() {
    super.initState();
    _effectivePassword = widget.password;
    _effectiveIsSharedPassword = widget.isSharedPassword;
    unawaited(_loadWindows());
  }

  Future<void> _loadWindows() async {
    final activeWindowId =
        await rustDeskWinManager.findActiveRemoteDesktopWindow(widget.peerId);
    if (!mounted) return;
    if (activeWindowId != null) {
      await _loadFromExistingWindow(activeWindowId);
      return;
    }
    await _loadViaProbeSession();
  }

  Future<void> _loadFromExistingWindow(int activeWindowId) async {
    try {
      final raw = await DesktopMultiWindow.invokeMethod(
        activeWindowId,
        kWindowEventQueryRemoteWindows,
        widget.peerId,
      );
      if (!mounted) return;
      if (raw is! String) {
        await _loadViaProbeSession();
        return;
      }
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final supported = data['supported'] == true;
      final peerSupports = data['peerSupportsFocus'] == true;
      if (!supported) {
        setState(() {
          _statusMessage = translate(peerSupports
              ? 'window_focus_keyboard_permission_tip'
              : 'window_focus_peer_upgrade_tip');
        });
        return;
      }
      final displayList = (data['displays'] as List? ?? const [])
          .whereType<Map>()
          .map((d) => Rect.fromLTWH(
                (d['x'] as num? ?? 0).toDouble(),
                (d['y'] as num? ?? 0).toDouble(),
                (d['width'] as num? ?? 0).toDouble(),
                (d['height'] as num? ?? 0).toDouble(),
              ))
          .toList();
      final windows = (data['windows'] as List? ?? const [])
          .map(RemoteAppWindow.parse)
          .whereType<RemoteAppWindow>()
          .toList();
      setState(() {
        _existingWindowId = activeWindowId;
        _existingDisplay = (data['display'] as int?) ?? 0;
        _existingDisplays = displayList;
        _windows = windows;
      });
    } catch (e) {
      debugPrint('Failed to query remote windows from existing session: $e');
      if (mounted) {
        await _loadViaProbeSession();
      }
    }
  }

  Future<void> _loadViaProbeSession() async {
    final sessionId = const Uuid().v4obj();
    final addRes = bind.sessionAddSync(
      sessionId: sessionId,
      id: widget.peerId,
      isFileTransfer: false,
      isViewCamera: false,
      isPortForward: false,
      isRdp: false,
      isTerminal: false,
      switchUuid: '',
      forceRelay: widget.forceRelay ?? false,
      password: _effectivePassword,
      isSharedPassword: _effectiveIsSharedPassword,
      connToken: null,
      loginMethod: '',
    );
    if (addRes.isNotEmpty) {
      if (mounted) {
        setState(() {
          _statusMessage = translate(addRes);
        });
      }
      return;
    }
    _probeSessionId = sessionId;
    final stream = bind.sessionStart(sessionId: sessionId, id: widget.peerId);
    _probeSub = stream.listen(
      (message) => _onProbeMessage(sessionId, message),
      onError: (Object error) {
        debugPrint('Pre-session remote window probe error: $error');
        if (mounted && _windows == null && _statusMessage == null) {
          setState(() {
            _statusMessage = error.toString();
          });
        }
      },
    );
  }

  void _onProbeMessage(SessionID sessionId, EventToUI message) {
    if (!mounted || _closingProbe || _probeSessionId != sessionId) return;
    if (message is EventToUI_Rgba) {
      platformFFI.nextRgba(sessionId, message.field0);
      return;
    }
    if (message is! EventToUI_Event) return;
    if (message.field0 == 'close') {
      _retryTimer?.cancel();
      if (_windows == null && _statusMessage == null && !_needsPassword) {
        setState(() {
          _statusMessage = translate('Connection Error');
        });
      }
      return;
    }
    Map<String, dynamic>? evt;
    try {
      final decoded = jsonDecode(message.field0);
      if (decoded is Map<String, dynamic>) evt = decoded;
    } catch (_) {
      return;
    }
    if (evt == null) return;
    final name = evt['name'];
    if (name == 'permission') {
      if (evt.containsKey('keyboard')) {
        _probeKeyboardPerm = evt['keyboard'] == 'true';
        if (_probePeerReady && !_probeKeyboardPerm && _windows == null) {
          setState(() {
            _statusMessage = translate('window_focus_keyboard_permission_tip');
          });
          unawaited(_closeProbeSession());
        }
      }
    } else if (name == 'sync_platform_additions') {
      _parsePlatformAdditions(evt['data'] ?? evt['platform_additions']);
    } else if (name == 'peer_info') {
      _probePeerWindows = evt['platform'] == kPeerPlatformWindows;
      _parsePlatformAdditions(evt['platform_additions']);
      _probePeerReady = true;
      if (_needsPassword) {
        setState(() {
          _needsPassword = false;
          _passwordError = null;
        });
      }
      if (!_probePeerWindows || !_probePeerSupportsFocus || !_probeKeyboardPerm) {
        setState(() {
          _statusMessage = translate(_probePeerSupportsFocus
              ? 'window_focus_keyboard_permission_tip'
              : 'window_focus_peer_upgrade_tip');
        });
        unawaited(_closeProbeSession());
        return;
      }
      unawaited(_requestProbeWindows(sessionId));
      _retryTimer?.cancel();
      _retryTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!mounted ||
            _closingProbe ||
            _windows != null ||
            _probeSessionId != sessionId) {
          timer.cancel();
          return;
        }
        unawaited(_requestProbeWindows(sessionId));
      });
    } else if (name == 'remote_windows') {
      final raw = evt['windows'];
      if (raw is! String) return;
      try {
        final snapshot = jsonDecode(raw);
        if (snapshot is! List) return;
        final parsed = snapshot
            .map(RemoteAppWindow.parse)
            .whereType<RemoteAppWindow>()
            .toList();
        _retryTimer?.cancel();
        setState(() {
          _needsPassword = false;
          _windows = parsed;
        });
      } on FormatException catch (error) {
        debugPrint('Invalid pre-session remote window list: ${error.message}');
      }
    } else if (name == 'msgbox') {
      _handleProbeMsgBox(evt);
    }
  }

  void _parsePlatformAdditions(Object? raw) {
    if (raw is! String || raw.isEmpty) return;
    try {
      final map = jsonDecode(raw);
      if (map is Map && map['remote_window_focus'] == true) {
        _probePeerSupportsFocus = true;
      }
    } catch (_) {}
  }

  void _handleProbeMsgBox(Map<String, dynamic> evt) {
    final type = evt['type']?.toString() ?? '';
    final title = evt['title']?.toString() ?? '';
    final text = evt['text']?.toString() ?? '';
    if (type == 'input-password' || type == 're-input-password') {
      final errText = title.isNotEmpty ? title : text;
      setState(() {
        _needsPassword = true;
        _passwordError = type == 're-input-password' && errText.isNotEmpty
            ? translate(errText)
            : null;
      });
      return;
    }
    if (type == 'success' ||
        type == 'wait-remote-accept-nook' ||
        type == 'restarting' ||
        type == 'restarting-show') {
      return;
    }
    final displayText = text.isNotEmpty
        ? translate(text)
        : (title.isNotEmpty ? translate(title) : translate('Connection Error'));
    setState(() {
      _needsPassword = false;
      _statusMessage = displayText;
    });
    unawaited(_closeProbeSession());
  }

  Future<void> _submitPassword() async {
    final sessionId = _probeSessionId;
    if (sessionId == null) return;
    final pwd = _passwordController.text;
    _effectivePassword = pwd;
    _effectiveIsSharedPassword = false;
    setState(() {
      _needsPassword = false;
      _passwordError = null;
    });
    try {
      await bind.sessionLogin(
        sessionId: sessionId,
        osUsername: '',
        osPassword: '',
        password: pwd,
        remember: _rememberPassword,
      );
    } catch (error) {
      debugPrint('Pre-session login failed: $error');
    }
  }

  Future<void> _requestProbeWindows(SessionID sessionId) async {
    try {
      await bind.sessionSendPointer(
        sessionId: sessionId,
        msg: '{"k":"remote-windows","v":{}}',
      );
    } catch (error) {
      debugPrint('Pre-session remote window list request failed: $error');
    }
  }

  Future<void> _openWindow(RemoteAppWindow window) async {
    if (_existingWindowId != null) {
      final display = findDisplayIndexForRemoteWindow(
        window,
        _existingDisplays,
        fallbackDisplay: _existingDisplay,
      );
      if (mounted) Navigator.of(context).pop();
      await rustDeskWinManager.openFocusWindow(
        peerId: widget.peerId,
        focusWindowId: window.id,
        focusWindowJson: window.toJson(),
        sourceWindowId: _existingWindowId,
        display: display,
      );
      return;
    }
    if (mounted) Navigator.of(context).pop();
    await _closeProbeSession();
    await rustDeskWinManager.openFocusWindow(
      peerId: widget.peerId,
      focusWindowId: window.id,
      focusWindowJson: window.toJson(),
      password: _effectivePassword,
      isSharedPassword: _effectiveIsSharedPassword,
      forceRelay: widget.forceRelay,
    );
  }

  Future<void> _closeProbeSession() {
    return _closeFuture ??= _doCloseProbeSession();
  }

  Future<void> _doCloseProbeSession() async {
    _retryTimer?.cancel();
    _retryTimer = null;
    final sub = _probeSub;
    _probeSub = null;
    await sub?.cancel();
    final sessionId = _probeSessionId;
    _probeSessionId = null;
    if (sessionId != null) {
      try {
        await bind.sessionClose(sessionId: sessionId);
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _passwordController.dispose();
    unawaited(_closeProbeSession());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final windows = _windows;
    final status = _statusMessage;
    return AlertDialog(
      title: Text(translate('Focus a remote window')),
      content: SizedBox(
        width: 420,
        height: _needsPassword ? 150 : 290,
        child: _needsPassword
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: _passwordController,
                    obscureText: true,
                    autofocus: true,
                    decoration: InputDecoration(
                      labelText: translate('Password'),
                      errorText: _passwordError,
                    ),
                    onSubmitted: (_) => unawaited(_submitPassword()),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Checkbox(
                        value: _rememberPassword,
                        onChanged: (v) =>
                            setState(() => _rememberPassword = v ?? true),
                      ),
                      Text(translate('Remember password')),
                    ],
                  ),
                ],
              )
            : status != null
                ? Center(child: Text(status))
                : windows == null
                    ? const Center(child: CircularProgressIndicator())
                    : windows.isEmpty
                        ? Center(
                            child: Text(translate('No visible remote windows')))
                        : ListView.builder(
                            itemCount: windows.length,
                            itemBuilder: (_, index) {
                              final window = windows[index];
                              return ListTile(
                                title: Text(window.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis),
                                subtitle: window.app.isEmpty
                                    ? null
                                    : Text(window.app),
                                onTap: () => unawaited(_openWindow(window)),
                              );
                            },
                          ),
      ),
      actions: [
        if (_needsPassword)
          TextButton(
            onPressed: () => unawaited(_submitPassword()),
            child: Text(translate('OK')),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(translate(status != null ? 'OK' : 'Cancel')),
        ),
      ],
    );
  }
}
