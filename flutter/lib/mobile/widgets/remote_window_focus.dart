import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../common.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../../models/window_focus_geometry.dart';
import 'mobile_video_quality.dart';

const _fitOption = 'mobile-window-focus-fit';

class RemoteAppWindow {
  const RemoteAppWindow(this.id, this.title, this.app, this.rect,
      {this.minimized = false, this.iconPng, this.flashSeq = 0});

  final String id, title, app;
  final Rect rect;
  final bool minimized;
  final Uint8List? iconPng;
  final int flashSeq;

  RemoteAppWindow withIcon(Uint8List? iconPng) => RemoteAppWindow(
        id,
        title,
        app,
        rect,
        minimized: minimized,
        iconPng: iconPng,
        flashSeq: flashSeq,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'app': app,
        'x': rect.left.round(),
        'y': rect.top.round(),
        'width': minimized ? 0 : rect.width.round(),
        'height': minimized ? 0 : rect.height.round(),
        'minimized': minimized,
        if (iconPng != null && iconPng!.isNotEmpty)
          'icon': base64Encode(iconPng!),
        if (flashSeq > 0) 'flash_seq': flashSeq,
      };

  static RemoteAppWindow? parse(Object? value) {
    if (value is! Map) return null;
    final id = value['id'], title = value['title'], app = value['app'];
    final x = value['x'], y = value['y'];
    final width = value['width'], height = value['height'];
    final minimized = value['minimized'] == true;
    if (id is! String ||
        title is! String ||
        app is! String ||
        x is! int ||
        y is! int ||
        width is! int ||
        height is! int ||
        (!minimized && (width <= 0 || height <= 0))) {
      return null;
    }
    Uint8List? iconPng;
    final rawIcon = value['icon'];
    if (rawIcon is String && rawIcon.isNotEmpty && rawIcon.length <= 65536) {
      try {
        final decoded = base64Decode(rawIcon);
        if (decoded.isNotEmpty && decoded.length <= 32768) {
          iconPng = decoded;
        }
      } catch (_) {}
    }
    final rawFlash = value['flash_seq'];
    final flashSeq = rawFlash is int && rawFlash > 0 ? rawFlash : 0;
    return RemoteAppWindow(
        id,
        title,
        app,
        minimized
            ? Rect.zero
            : Rect.fromLTWH(x.toDouble(), y.toDouble(), width.toDouble(),
                height.toDouble()),
        minimized: minimized,
        iconPng: iconPng,
        flashSeq: flashSeq);
  }
}

class RemoteWindowFocus extends ChangeNotifier {
  RemoteWindowFocus(this.ffi,
      {required this.onCrop, String fitOption = _fitOption})
      : _fitOptionKey = fitOption;

  final FFI ffi;
  final ValueChanged<Rect?> onCrop;
  final String _fitOptionKey;
  final Map<String, Uint8List> _iconCache = {};
  List<RemoteAppWindow>? _windows;
  RemoteAppWindow? selected;
  String? _pendingSelectId;
  Completer<List<RemoteAppWindow>>? _pendingFetch;
  WindowFocusFit fit = WindowFocusFit.contain;
  bool _picking = false;
  bool _disposed = false;
  Timer? _poll;
  Rect? _crop;

  bool get _peerSupportsWindowFocus =>
      ffi.ffiModel.pi.platformAdditions['remote_window_focus'] == true;

  bool get supported =>
      ffi.ffiModel.isPeerWindows &&
      ffi.ffiModel.keyboard &&
      _peerSupportsWindowFocus;

  Future<void> activateSelected() async {
    final chosen = selected;
    if (_disposed || chosen == null || !supported) return;
    await _activate(chosen.id);
  }

  void selectWindow(String id, {RemoteAppWindow? initial}) {
    if (_disposed || !supported) return;
    fit = WindowFocusFit.values.firstWhere(
      (fit) => fit.name == bind.getLocalFlutterOption(k: _fitOptionKey),
      orElse: () => WindowFocusFit.contain,
    );
    unawaited(_activate(id));
    if (initial != null) {
      if (initial.iconPng != null && initial.iconPng!.isNotEmpty) {
        _iconCache[initial.id] = initial.iconPng!;
      }
      _pendingSelectId = null;
      _select(initial);
    } else {
      _pendingSelectId = id;
    }
    _updatePolling();
  }

  Future<List<RemoteAppWindow>?> fetchWindowsOnce(
      {Duration timeout = const Duration(seconds: 5)}) async {
    if (_disposed || !supported) return null;
    final completer = Completer<List<RemoteAppWindow>>();
    _pendingFetch = completer;
    final hadListener = _poll != null;
    if (!hadListener) {
      ffi.ffiModel.onRemoteWindows = _receive;
    }
    unawaited(_request());
    try {
      return await completer.future.timeout(timeout);
    } catch (_) {
      return _windows;
    } finally {
      if (identical(_pendingFetch, completer)) {
        _pendingFetch = null;
      }
      if (!hadListener && _poll == null && !_disposed) {
        ffi.ffiModel.onRemoteWindows = null;
      }
    }
  }

  Future<void> tileWindows(List<String> ids, Rect displayRect) async {
    if (_disposed || !supported || ids.length < 2) return;
    try {
      await bind.sessionSendPointer(
        sessionId: ffi.sessionId,
        msg: jsonEncode({
          'k': 'tile-remote-windows',
          'v': {
            'ids': ids,
            'x': displayRect.left.round(),
            'y': displayRect.top.round(),
            'width': displayRect.width.round(),
            'height': displayRect.height.round(),
          },
        }),
      );
    } catch (error) {
      debugPrint('Remote window tiling request failed: $error');
    }
  }

  Future<void> pick(BuildContext context,
      {ValueChanged<RemoteAppWindow>? onOpenInNewWindow}) async {
    if (_disposed || _picking || !ffi.ffiModel.isPeerWindows) return;
    if (!supported) {
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(translate('Focus a remote window')),
          content: Text(translate(_peerSupportsWindowFocus
              ? 'window_focus_keyboard_permission_tip'
              : 'window_focus_peer_upgrade_tip')),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(translate('OK')),
            ),
          ],
        ),
      );
      return;
    }
    fit = WindowFocusFit.values.firstWhere(
      (fit) => fit.name == bind.getLocalFlutterOption(k: _fitOptionKey),
      orElse: () => WindowFocusFit.contain,
    );
    _picking = true;
    _windows = null;
    _updatePolling();
    final chosen = await showDialog<RemoteAppWindow>(
      context: context,
      builder: (dialogContext) => AnimatedBuilder(
          animation: this,
          builder: (_, __) {
            final windows = _windows;
            return AlertDialog(
              title: Text(translate('Focus a remote window')),
              content: SizedBox(
                  width: 420,
                  height: 290,
                  child: windows == null
                      ? const Center(child: CircularProgressIndicator())
                      : windows.isEmpty
                          ? Center(
                              child:
                                  Text(translate('No visible remote windows')))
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
                                  selected: selected?.id == window.id,
                                  trailing: onOpenInNewWindow == null
                                      ? null
                                      : IconButton(
                                          icon: const Icon(Icons.open_in_new,
                                              size: 18),
                                          tooltip:
                                              translate('Open in new window'),
                                          onPressed: () {
                                            Navigator.pop(dialogContext);
                                            onOpenInNewWindow(window);
                                          },
                                        ),
                                  onTap: () =>
                                      Navigator.pop(dialogContext, window),
                                );
                              })),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(dialogContext),
                    child: Text(translate('Cancel')))
              ],
            );
          }),
    );
    if (_disposed) return;
    _picking = false;
    if (chosen != null && supported) {
      unawaited(_activate(chosen.id));
      _select(chosen);
    }
    _updatePolling();
  }

  void _updatePolling() {
    if (_picking || selected != null || _pendingSelectId != null) {
      if (_poll == null) {
        ffi.ffiModel.onRemoteWindows = _receive;
        ffi.ffiModel.addListener(_displayChanged);
        unawaited(_request());
        _poll = Timer.periodic(
            const Duration(seconds: 1), (_) => unawaited(_request()));
      }
    } else if (_poll != null) {
      _poll?.cancel();
      _poll = null;
      ffi.ffiModel.onRemoteWindows = null;
      ffi.ffiModel.removeListener(_displayChanged);
    }
  }

  Future<void> _request() async {
    if (!supported) {
      if (selected != null) clear();
      return;
    }
    try {
      await bind.sessionSendPointer(
          sessionId: ffi.sessionId, msg: '{"k":"remote-windows","v":{}}');
    } catch (error) {
      debugPrint('Remote window list request failed: $error');
    }
  }

  Future<void> _activate(String id) async {
    try {
      await bind.sessionSendPointer(
          sessionId: ffi.sessionId,
          msg: jsonEncode({'k': 'activate-remote-window', 'v': id}));
    } catch (error) {
      debugPrint('Remote window activation request failed: $error');
    }
  }

  void _receive(String data) {
    try {
      final snapshot = jsonDecode(data);
      if (snapshot is! List) return;
      final parsed = snapshot
          .map(RemoteAppWindow.parse)
          .whereType<RemoteAppWindow>()
          .toList();
      final activeIds = <String>{};
      final hydrated = <RemoteAppWindow>[];
      for (final window in parsed) {
        activeIds.add(window.id);
        final icon = window.iconPng;
        if (icon != null && icon.isNotEmpty) {
          _iconCache[window.id] = icon;
          hydrated.add(window);
        } else {
          final cached = _iconCache[window.id];
          hydrated.add(cached != null ? window.withIcon(cached) : window);
        }
      }
      _iconCache.removeWhere((id, _) => !activeIds.contains(id));
      _windows = hydrated;
    } on FormatException catch (error) {
      debugPrint('Invalid remote window list: ${error.message}');
      return;
    }
    final pendingFetch = _pendingFetch;
    if (pendingFetch != null && !pendingFetch.isCompleted) {
      pendingFetch.complete(List<RemoteAppWindow>.of(_windows!));
    }
    final pendingId = _pendingSelectId;
    if (pendingId != null && selected == null) {
      for (final window in _windows!) {
        if (window.id == pendingId) {
          _pendingSelectId = null;
          _select(window);
          return;
        }
      }
    }
    final selection = selected;
    if (selection != null) {
      final windows = _windows!;
      for (final window in windows) {
        if (window.id != selection.id) continue;
        if (window.minimized && !selection.minimized) {
          clear();
          return;
        }
        final pi = ffi.ffiModel.pi;
        final display = pi.getDisplayRect(pi.currentDisplay);
        if (!window.minimized &&
            (selection.minimized ||
                window.rect != selection.rect ||
                display == null ||
                window.rect.intersect(display).isEmpty)) {
          _select(window);
        } else if (window.title != selection.title ||
            window.app != selection.app ||
            window.flashSeq != selection.flashSeq ||
            !identical(window.iconPng, selection.iconPng)) {
          selected = window;
          notifyListeners();
        } else if (_picking) {
          notifyListeners();
        }
        return;
      }
      clear();
    } else if (_picking) {
      notifyListeners();
    }
  }

  void _select(RemoteAppWindow window) {
    if (window.minimized) {
      selected = window;
      ffi.canvasModel.windowFocus = null;
      _displayChanged();
      notifyListeners();
      return;
    }
    final pi = ffi.ffiModel.pi;
    var index = -1;
    var largest = 0.0;
    for (var i = 0; i < pi.displays.length; i++) {
      final display = pi.getDisplayRect(i);
      if (display == null) continue;
      final area = window.rect.intersect(display);
      if (area.isEmpty) continue;
      final pixels = area.width * area.height;
      if (pixels > largest || (pixels == largest && i == pi.currentDisplay)) {
        index = i;
        largest = pixels;
      }
    }
    if (index < 0) {
      clear();
      return;
    }
    selected = window;
    if (index != pi.currentDisplay) {
      ffi.canvasModel.windowFocus = null;
      openMonitorInTheSameTab(index, ffi, pi,
          updateCursorPos: false, recordSelection: false);
    }
    _displayChanged();
    notifyListeners();
  }

  void _displayChanged() {
    final pi = ffi.ffiModel.pi;
    final rect = pi.getDisplayRect(pi.currentDisplay);
    final window = selected;
    Rect? crop;
    if (rect != null && window != null) {
      final clip = rect.intersect(window.rect);
      if (!clip.isEmpty) crop = clip.shift(-rect.topLeft);
    }
    if (_crop != crop) {
      _crop = crop;
      onCrop(crop);
    }
  }

  void setFit(WindowFocusFit value) {
    fit = value;
    unawaited(bind.setLocalFlutterOption(k: _fitOptionKey, v: value.name));
    notifyListeners();
  }

  void clear() {
    selected = null;
    _pendingSelectId = null;
    ffi.canvasModel.windowFocus = null;
    _displayChanged();
    _updatePolling();
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _picking = false;
    selected = null;
    _pendingSelectId = null;
    _pendingFetch = null;
    ffi.canvasModel.windowFocus = null;
    _updatePolling();
    super.dispose();
  }
}

class RemoteWindowFocusButton extends StatelessWidget {
  const RemoteWindowFocusButton(
      {super.key, required this.focus, this.color, this.onInteraction});

  final RemoteWindowFocus focus;
  final Color? color;
  final VoidCallback? onInteraction;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: focus,
        builder: (context, _) {
          final active = focus.selected != null;
          return IconButton(
            color: color,
            icon: Icon(
                active ? Icons.center_focus_strong : Icons.center_focus_weak),
            tooltip: translate(
                active ? 'Exit window focus' : 'Focus a remote window'),
            onPressed: () {
              onInteraction?.call();
              if (active) {
                focus.clear();
              } else {
                unawaited(focus.pick(context));
              }
            },
          );
        },
      );
}

class RemoteWindowFocusView extends StatelessWidget {
  const RemoteWindowFocusView(
      {super.key,
      required this.focus,
      required this.cursor,
      this.enhancement,
      required this.desktop});

  final RemoteWindowFocus focus;
  final bool cursor;
  final Widget desktop;
  final MobileVideoQuality? enhancement;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
      animation: Listenable.merge([focus, enhancement]),
      builder: (context, _) {
        final chosen = focus.selected;
        if (chosen == null || chosen.minimized) return desktop;
        final imageModel = context.watch<ImageModel>();
        final cursorModel = context.watch<CursorModel>();
        final ffiModel = context.watch<FfiModel>();
        final image = imageModel.image;
        final display = ffiModel.rect;
        return LayoutBuilder(builder: (_, bounds) {
          final geometry = display == null ||
                  image == null ||
                  imageModel.mobileImageDisplay != ffiModel.pi.currentDisplay
              ? null
              : WindowFocusGeometry.create(
                  chosen.rect, display, bounds.biggest, focus.fit);
          focus.ffi.canvasModel.windowFocus = geometry;
          if (geometry == null || image == null) return desktop;
          final cursorImage =
              cursor ? cursorModel.image ?? preDefaultCursor.image : null;
          final hotspot = cursorModel.image == null && cursorImage != null
              ? Offset(cursorImage.width / 2, cursorImage.height / 2)
              : Offset(cursorModel.hotx, cursorModel.hoty);
          final quality = enhancement;
          final frame = quality?.sample(image, geometry.source) ??
              (image: image, region: geometry.source);
          return SizedBox.expand(
              child: CustomPaint(
                  painter: _FocusPainter(
                      geometry,
                      frame,
                      quality?.filterQuality ?? FilterQuality.none,
                      cursorImage,
                      cursorModel.offset,
                      hotspot)));
        });
      });
}

class _FocusPainter extends CustomPainter {
  _FocusPainter(this.geometry, this.frame, this.filterQuality, this.cursor,
      this.position, this.hotspot);

  final WindowFocusGeometry geometry;
  final MobileVideoFrame frame;
  final FilterQuality filterQuality;
  final ui.Image? cursor;
  final Offset position, hotspot;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.clipRect(geometry.viewport);
    canvas.drawImageRect(frame.image, frame.region, geometry.destination,
        Paint()..filterQuality = filterQuality);
    final shape = cursor;
    if (shape != null && geometry.desktopRect.contains(position)) {
      canvas.clipRect(geometry.destination);
      final origin = geometry.desktopToLocal(position - hotspot);
      canvas.drawImageRect(
          shape,
          Rect.fromLTWH(0, 0, shape.width.toDouble(), shape.height.toDouble()),
          Rect.fromLTWH(origin.dx, origin.dy, shape.width * geometry.scaleX,
              shape.height * geometry.scaleY),
          Paint());
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_FocusPainter old) =>
      frame != old.frame ||
      filterQuality != old.filterQuality ||
      cursor != old.cursor ||
      position != old.position ||
      hotspot != old.hotspot ||
      geometry != old.geometry;
}
