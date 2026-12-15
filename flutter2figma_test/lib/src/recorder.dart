// The render-tree recorder shared by the CLI's runtime capture and by
// [captureTree]. The code between the embed markers is copied verbatim
// into the CLI's generated test (see tool/embed_recorder.dart), so it uses
// the same import prefixes as that test and no package-relative imports.
// ignore_for_file: unused_element, deprecated_member_use
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart' as f;
import 'package:flutter/rendering.dart' as r;
import 'package:flutter/services.dart' as s;
import 'package:flutter_test/flutter_test.dart' as t;

// BEGIN embedded
const _scale = 2.0;

final String _flutterRoot =
    const String.fromEnvironment('F2F_FLUTTER_ROOT').isNotEmpty
    ? const String.fromEnvironment('F2F_FLUTTER_ROOT')
    : Platform.environment['FLUTTER_ROOT'] ?? '';

// ---------------------------------------------------------------------------
// Fonts: real ones, so text measures as on a device.
// ---------------------------------------------------------------------------

final _loadedFamilies = <String>{};
final _robotoFiles = <Uint8List>[];

Future<void> _loadFamily(
  String family,
  Iterable<Future<ByteData>> fonts,
) async {
  final loader = s.FontLoader(family);
  for (final font in fonts) {
    loader.addFont(font);
  }
  await loader.load();
  _loadedFamilies.add(family);
}

Future<void> _loadFonts() async {
  final dir = Directory('$_flutterRoot/bin/cache/artifacts/material_fonts');
  if (dir.existsSync()) {
    for (final file in dir.listSync().whereType<File>()) {
      final name = file.uri.pathSegments.last;
      if (name.startsWith('Roboto-') && name.endsWith('.ttf')) {
        _robotoFiles.add(file.readAsBytesSync());
      }
    }
  }
  await _loadFamily(
    'Roboto',
    _robotoFiles.map((b) => Future.value(ByteData.sublistView(b))),
  );
  try {
    final manifest =
        jsonDecode(await s.rootBundle.loadString('FontManifest.json')) as List;
    for (final family in manifest.cast<Map>()) {
      await _loadFamily(family['family'] as String, [
        for (final font in (family['fonts'] as List).cast<Map>())
          s.rootBundle.load(font['asset'] as String),
      ]);
    }
  } catch (_) {
    // No bundled fonts.
  }
}

/// A device falls back to its system font for families the app doesn't
/// bundle (e.g. a theme naming a font that isn't installed). The test
/// environment would fall back to a box font instead, so Roboto is
/// registered under those names.
Future<bool> _loadMissingFamilies(r.RenderObject root) async {
  final families = <String>{};
  void visit(r.RenderObject o) {
    if (o is r.RenderParagraph) {
      o.text.visitChildren((span) {
        final family = span.style?.fontFamily;
        if (family != null) families.add(family);
        return true;
      });
      final family = o.text.style?.fontFamily;
      if (family != null) families.add(family);
    }
    o.visitChildren(visit);
  }

  visit(root);
  final missing = families.difference(_loadedFamilies);
  final systemFont = _systemFont(root);
  for (final family in missing) {
    await _loadFamily(
      family,
      _robotoFiles.map((b) => Future.value(ByteData.sublistView(b))),
    );
  }
  return missing.isNotEmpty || systemFont;
}

/// Text with no family at all (a DefaultTextStyle that replaces the
/// theme's) is drawn in the device's system font, but tests draw it in
/// FlutterTest's boxes, and no font loaded later replaces those: give it
/// Roboto, Android's system font, as a parent style.
bool _systemFont(r.RenderObject root) {
  var changed = false;
  void visit(r.RenderObject o) {
    if (o is r.RenderParagraph && o.text.style?.fontFamily == null) {
      o.text = f.TextSpan(
        style: const f.TextStyle(fontFamily: 'Roboto'),
        children: [o.text],
      );
      changed = true;
    }
    o.visitChildren(visit);
  }

  visit(root);
  return changed;
}

// ---------------------------------------------------------------------------
// Recording the render tree.
// ---------------------------------------------------------------------------

String? _hex(ui.Color? c) =>
    c == null ? null : '#${c.toARGB32().toRadixString(16).padLeft(8, '0')}';

List<double> _rect(ui.Rect r) => [r.left, r.top, r.width, r.height];

/// Paints one render object without its children, recording the children
/// it would have painted, in paint order. Layer contexts it opens (clips,
/// opacity, transforms) are recording contexts too, so no child ever paints.
class _AloneContext extends r.PaintingContext {
  _AloneContext(
    super.containerLayer,
    super.estimatedBounds,
    this.painted, [
    this.root,
  ]);

  final List<r.RenderObject> painted;

  /// The top-level layer of the replay, and how many of its children were
  /// painted before the first child: what comes after is painted on top of
  /// the children (outlines, borders).
  final r.ContainerLayer? root;
  int? layersBeforeChildren;

  @override
  void paintChild(r.RenderObject child, ui.Offset offset) {
    if (painted.isEmpty) {
      stopRecordingIfNeeded();
      var count = 0;
      for (var l = root?.firstChild; l != null; l = l.nextSibling) {
        count++;
      }
      layersBeforeChildren = count;
    }
    painted.add(child);
  }

  @override
  r.PaintingContext createChildContext(
    r.ContainerLayer childLayer,
    ui.Rect bounds,
  ) => _AloneContext(childLayer, bounds, painted, root);

  void finish() => stopRecordingIfNeeded();
}

class _Recorder {
  _Recorder(this.screenshot);

  final ui.Image screenshot;
  final images = <String, Uint8List>{};
  final _pending = <String, Future<ui.Image?>>{};

  /// Ids whose images may be fully transparent (painted by code we don't
  /// know): those are dropped.
  final _maybeEmpty = <String>{};
  final _imageIds = <ui.Image, String>{};

  String _id() => 'img${_pending.length}';

  String _encode(ui.Image image) => _imageIds.putIfAbsent(image, () {
    final id = _id();
    const limit = 4096; // Figma's largest image side.
    final scale =
        limit / (image.width > image.height ? image.width : image.height);
    if (scale >= 1) {
      _pending[id] = Future.value(image);
    } else {
      final w = (image.width * scale).floor(),
          h = (image.height * scale).floor();
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawImageRect(
        image,
        ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
        ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
        ui.Paint()..filterQuality = ui.FilterQuality.medium,
      );
      _pending[id] = recorder.endRecording().toImage(w, h);
    }
    return id;
  });

  /// Runs [painter] alone into an image of [size].
  String? _paint(f.CustomPainter painter, ui.Size size) {
    if (size.isEmpty) return null;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder)..scale(_scale);
    try {
      painter.paint(canvas, size);
    } catch (_) {
      return null;
    }
    final picture = recorder.endRecording();
    final id = _id();
    _maybeEmpty.add(id);
    _pending[id] = picture.toImage(
      (size.width * _scale).ceil(),
      (size.height * _scale).ceil(),
    );
    return id;
  }

  /// What [painter] draws, in its own coordinates (`local` nodes): vectors
  /// where they show it (see `_VectorCanvas`), else one image of it all.
  List<Map<String, Object?>> _painted(f.CustomPainter painter, ui.Size size) {
    if (size.isEmpty) return const [];
    final name = painter.runtimeType.toString();
    final canvas = _VectorCanvas(this, size, name);
    try {
      painter.paint(canvas, size);
    } catch (_) {
      canvas.whole = true;
    }
    if (!canvas.whole) return canvas.nodes;
    for (final n in canvas.nodes) {
      _pending.remove(n['image']);
    }
    final id = _paint(painter, size);
    if (id == null) return const [];
    return [
      {
        'type': 'image',
        'name': name,
        'local': true,
        'rect': [0.0, 0.0, size.width, size.height],
        'image': id,
        'fit': 'fill',
      },
    ];
  }

  /// What [o] paints itself, without its children: the part painted
  /// before its children, and the part painted after (on top of them).
  (String?, String?) _paintAlone(r.RenderBox o) {
    if (o.size.isEmpty) return (null, null);
    final layer = r.OffsetLayer();
    final bounds = ui.Offset.zero & o.size;
    final _AloneContext context;
    try {
      context = _AloneContext(layer, bounds, [], layer);
      o.paint(context, ui.Offset.zero);
      context.finish();
    } catch (_) {
      return (null, null);
    }
    final split = context.layersBeforeChildren;
    final front = r.OffsetLayer();
    if (split != null) {
      // Move the layers painted after the first child to their own image.
      final after = <r.Layer>[];
      var i = 0;
      for (var l = layer.firstChild; l != null; l = l.nextSibling) {
        if (i++ >= split) after.add(l);
      }
      for (final l in after) {
        // A handle keeps the layer alive while it has no parent.
        final handle = r.LayerHandle<r.Layer>(l);
        l.remove();
        front.append(l);
        handle.layer = null;
      }
    }
    String? image(r.OffsetLayer l) {
      if (l.firstChild == null) return null;
      final id = _id();
      _maybeEmpty.add(id);
      _pending[id] = l.toImage(bounds, pixelRatio: _scale);
      return id;
    }

    return (image(layer), image(front));
  }

  /// How [o] is turned on screen (a `Transform.rotate` above it), as its
  /// angle (radians, clockwise), where its own top-left corner lands, and
  /// its size there; null when it is upright. `rect` stays its upright
  /// bounding box.
  Map<String, Object?>? _rotation(r.RenderBox o) {
    final m = o.getTransformTo(null).storage;
    final angle = math.atan2(m[1], m[0]);
    if (angle.abs() < 1e-3) return null;
    return {
      'angle': angle,
      'origin': [m[12], m[13]],
      'size': [
        o.size.width * math.sqrt(m[0] * m[0] + m[1] * m[1]),
        o.size.height * math.sqrt(m[4] * m[4] + m[5] * m[5]),
      ],
    };
  }

  /// Pixels cut from the screenshot are already turned.
  Map<String, Object?> _upright(Map<String, Object?> n) => n
    ..remove('angle')
    ..remove('origin')
    ..remove('size');

  /// A region of the screenshot.
  String? _crop(ui.Rect rect) {
    final area = rect.intersect(
      ui.Offset.zero &
          ui.Size(screenshot.width / _scale, screenshot.height / _scale),
    );
    if (area.isEmpty) return null;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImageRect(
      screenshot,
      ui.Rect.fromLTWH(
        area.left * _scale,
        area.top * _scale,
        area.width * _scale,
        area.height * _scale,
      ),
      ui.Rect.fromLTWH(0, 0, area.width * _scale, area.height * _scale),
      ui.Paint(),
    );
    final id = _id();
    _pending[id] = recorder.endRecording().toImage(
      (area.width * _scale).ceil(),
      (area.height * _scale).ceil(),
    );
    return id;
  }

  /// Decoration images come from an ImageProvider, resolved again here.
  String? _provider(f.ImageProvider provider) {
    final id = _id();
    final completer = Completer<ui.Image?>();
    final stream = provider.resolve(f.ImageConfiguration.empty);
    late final f.ImageStreamListener listener;
    listener = f.ImageStreamListener(
      (info, _) {
        stream.removeListener(listener);
        if (!completer.isCompleted) completer.complete(info.image);
      },
      onError: (_, _) {
        stream.removeListener(listener);
        if (!completer.isCompleted) completer.complete(null);
      },
    );
    stream.addListener(listener);
    _pending[id] = completer.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => null,
    );
    return id;
  }

  Future<void> finish() async {
    for (final MapEntry(:key, :value) in _pending.entries) {
      final image = await value;
      if (image == null) continue;
      if (_maybeEmpty.contains(key)) {
        final rgba = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        if (rgba == null) continue;
        var visible = false;
        final bytes = rgba.buffer.asUint8List();
        for (var i = 3; i < bytes.length; i += 4) {
          if (bytes[i] != 0) {
            visible = true;
            break;
          }
        }
        if (!visible) continue;
      }
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      if (png != null) images[key] = png.buffer.asUint8List();
    }
    _pending.clear();
  }

  /// Drops nodes whose image turned out empty, and groups left empty.
  List<Map<String, Object?>> prune(List<Map<String, Object?>> nodes) => [
    for (final n in nodes)
      if (n['type'] == 'image' && !images.containsKey(n['image']))
        ...const <Map<String, Object?>>[]
      else if (n['children'] case final List<Map<String, Object?>> kids)
        ...(() {
          final kept = prune(kids);
          if (kept.isEmpty && n['type'] == 'group') {
            return const <Map<String, Object?>>[];
          }
          return [
            {...n, 'children': kept},
          ];
        })()
      else if ((n['type'] == 'box' || n['type'] == 'vector') &&
          n['image'] != null &&
          !images.containsKey(n['image']))
        {...n, 'image': null}
      else
        n,
  ];

  /// The `Ink` widget that [o] is the topmost render object of: its
  /// decoration is painted on the Material below, not by [o].
  f.Ink? _ink(r.RenderObject o) {
    final creator = o.debugCreator;
    if (creator is! f.DebugCreator) return null;
    f.Ink? ink;
    var depth = 0;
    creator.element.visitAncestorElements((e) {
      if (e.widget is f.Ink && identical(e.renderObject, o)) {
        ink = e.widget as f.Ink;
      }
      return ink == null && ++depth < 6;
    });
    return ink;
  }

  String _creator(r.RenderObject o) {
    final creator = o.debugCreator;
    if (creator is f.DebugCreator) {
      return creator.element.widget.runtimeType.toString().split('<').first;
    }
    return o.runtimeType.toString();
  }

  bool _createdBy<T>(r.RenderObject o) {
    final creator = o.debugCreator;
    if (creator is! f.DebugCreator) return false;
    var found = false;
    var depth = 0;
    creator.element.visitAncestorElements((e) {
      if (e.widget is T) found = true;
      return !found && ++depth < 4;
    });
    return found || creator.element.widget is T;
  }

  ui.Rect _bounds(r.RenderBox box) => r.MatrixUtils.transformRect(
    box.getTransformTo(null),
    ui.Offset.zero & box.size,
  );

  final _paintOrder = <r.RenderObject, List<r.RenderObject>>{};

  /// The children [o] paints, in the order it paints them: offstage routes
  /// and widgets, and hidden IndexedStack children, are left out, and a
  /// text field's background comes before its text even though it is its
  /// last child. Found by replaying [o]'s paint into a recording context.
  List<r.RenderObject> _paintedChildren(r.RenderObject o) =>
      _paintOrder.putIfAbsent(o, () {
        final painted = <r.RenderObject>[];
        final layer = r.OffsetLayer();
        try {
          final context = _AloneContext(layer, o.paintBounds, painted, layer);
          o.paint(context, ui.Offset.zero);
          context.finish();
        } catch (_) {
          painted.clear();
          if (!(o is r.RenderOffstage && o.offstage)) {
            o.visitChildren(painted.add);
          }
        }
        final seen = <r.RenderObject>{};
        return [
          for (final c in painted)
            if (seen.add(c)) c,
        ];
      });

  List<Map<String, Object?>> children(r.RenderObject o) => [
    for (final c in _paintedChildren(o)) ...record(c),
  ];

  static const _silent = {
    'RenderConstrainedBox',
    'RenderLimitedBox',
    'RenderPadding',
    'RenderPositionedBox',
    'RenderAspectRatio',
    'RenderFlex',
    'RenderStack',
    'RenderIndexedStack',
    'RenderSizedOverflowBox',
    'RenderFractionallySizedOverflowBox',
    'RenderConstrainedOverflowBox',
    'RenderPointerListener',
    'RenderMouseRegion',
    'RenderIgnorePointer',
    'RenderAbsorbPointer',
    'RenderSemanticsAnnotations',
    'RenderMergeSemantics',
    'RenderExcludeSemantics',
    'RenderBlockSemantics',
    'RenderIndexedSemantics',
    'RenderSemanticsGestureHandler',
    'RenderRepaintBoundary',
    'RenderOffstage',
    'RenderMetaData',
    'RenderErrorBox',
    'RenderFractionalTranslation',
    'RenderTransform',
    'RenderCustomMultiChildLayoutBox',
    'RenderCustomSingleChildLayoutBox',
    'RenderWrap',
    'RenderListBody',
    'RenderTable',
    'RenderIntrinsicWidth',
    'RenderIntrinsicHeight',
    'RenderBaseline',
    'RenderFlow',
    'RenderAnimatedSize',
    'RenderAnimatedOpacity',
    'RenderOpacity',
    'RenderSliverToBoxAdapter',
    '_RenderInkFeatures',
    '_RenderColoredBox',
    'RenderDecoratedBox',
    'RenderPhysicalModel',
    'RenderPhysicalShape',
    'RenderClipRect',
    'RenderClipRRect',
    'RenderClipOval',
    'RenderClipPath',
    'RenderParagraph',
    'RenderImage',
    'RenderCustomPaint',
    'RenderEditable',
  };

  /// Containers known to paint nothing themselves (or only ink splashes).
  static const _noPaint = {
    '_RenderInkFeatures',
    '_RenderTheater',
    'RenderView',
    '_ReusableRenderView',
    'RenderAnnotatedRegion<SystemUiOverlayStyle>',
    '_RenderLayoutSurrogateProxyBox',
    '_RenderExclusiveMouseRegion',
    'RenderTapRegionSurface',
    'RenderTapRegion',
    '_RenderInputPadding',
    '_RenderChipRedirectingHitDetection',
    'RenderProxyBox',
    'RenderFocusTrap',
    '_RenderFocusTrap',
    'RenderSliverPadding',
  };

  List<Map<String, Object?>> record(r.RenderObject o) {
    if (o is! r.RenderBox) {
      // Slivers and views: record their box descendants.
      return children(o);
    }
    if (!o.hasSize || o.size.isEmpty && o is! r.RenderParagraph) {
      return o.hasSize ? const [] : children(o);
    }
    final rect = _bounds(o);
    final name = _creator(o);
    final turned = _rotation(o);
    Map<String, Object?> node(
      String type, [
      Map<String, Object?> props = const {},
    ]) => {
      'type': type,
      'name': name,
      'rect': _rect(rect),
      ...?turned,
      ...props,
    };

    // Opacity and clips wrap their content.
    if (o is r.RenderOpacity || o is r.RenderAnimatedOpacity) {
      final opacity = o is r.RenderOpacity
          ? o.opacity
          : (o as r.RenderAnimatedOpacity).opacity.value;
      if (opacity == 0) return const [];
      if (opacity == 1) return children(o);
      return [
        node('group', {'opacity': opacity, 'children': children(o)}),
      ];
    }
    if (o is r.RenderClipRect ||
        o is r.RenderClipRRect ||
        o is r.RenderClipOval ||
        o is r.RenderClipPath) {
      double? radius;
      if (o is r.RenderClipRRect) {
        final br = o.borderRadius.resolve(ui.TextDirection.ltr);
        radius = br.topLeft.x;
      } else if (o is r.RenderClipOval) {
        radius = o.size.shortestSide / 2;
      }
      return [
        node('group', {
          'clip': true,
          'radius': radius,
          'children': children(o),
        }),
      ];
    }

    if (o is r.RenderBackdropFilter && o.enabled) {
      // Only the sigma of a blur is readable (from its description).
      final sigma = RegExp(
        r'blur\(([\d.]+)',
      ).firstMatch(o.filter.toString())?.group(1);
      if (sigma != null) {
        return [
          node('group', {'blur': double.parse(sigma), 'children': children(o)}),
        ];
      }
    }
    if (o is r.RenderParagraph) return [_text(o, node)];
    if (o is r.RenderEditable) {
      return [
        node(
          'text',
          _textProps(o.text ?? const f.TextSpan(), o.textAlign, o.maxLines),
        ),
      ];
    }
    if (o is r.RenderImage) {
      final image = o.image;
      if (image == null) return const [];
      return [
        node('image', {
          'image': _encode(image),
          'fit': o.fit?.name ?? 'scaleDown',
        }),
      ];
    }
    if (o is r.RenderCustomPaint) {
      final back = o.painter == null
          ? const <Map<String, Object?>>[]
          : _painted(o.painter!, o.size);
      final front =
          o.foregroundPainter == null ||
              o.foregroundPainter.runtimeType.toString().contains('Scrollbar')
          ? const <Map<String, Object?>>[]
          : _painted(o.foregroundPainter!, o.size);
      final inner = children(o);
      if (back.isEmpty && front.isEmpty) return inner;
      return [
        node('group', {
          'children': [...back, ...inner, ...front],
        }),
      ];
    }
    if (o is r.RenderDecoratedBox) {
      final props = _decoration(o.decoration, o.size);
      if (props == null) return children(o);
      return [
        node('box', {...props, 'children': children(o)}),
      ];
    }
    if (o is r.RenderPhysicalModel) {
      return [
        node('box', {
          'fill': _hex(o.color),
          'elevation': o.elevation,
          'shadowColor': _hex(o.shadowColor),
          'radius': o.shape == f.BoxShape.circle
              ? o.size.shortestSide / 2
              : o.borderRadius?.resolve(ui.TextDirection.ltr).topLeft.x,
          'clip': o.clipBehavior != ui.Clip.none,
          'children': children(o),
        }),
      ];
    }
    if (o is r.RenderPhysicalShape) {
      final clipper = o.clipper;
      final shape = clipper is f.ShapeBorderClipper
          ? _shape(clipper.shape, o.size)
          : const <String, Object?>{};
      return [
        node('box', {
          'fill': _hex(o.color),
          'elevation': o.elevation,
          'shadowColor': _hex(o.shadowColor),
          ...shape,
          'clip': o.clipBehavior != ui.Clip.none,
          'children': children(o),
        }),
      ];
    }
    if (o.runtimeType.toString() == '_RenderColoredBox') {
      final creator = o.debugCreator;
      final widget = creator is f.DebugCreator ? creator.element.widget : null;
      if (widget is f.ColoredBox) {
        return [
          node('box', {'fill': _hex(widget.color), 'children': children(o)}),
        ];
      }
    }

    if (o is r.RenderPositionedBox) {
      // Align / Center around a smaller child: the alignment box is layout
      // (a chat bubble aligned in a full-width row), so keep it.
      final inner = children(o);
      final child = o.child;
      if (child != null &&
          child.hasSize &&
          (child.size.width < o.size.width - 0.5 ||
              child.size.height < o.size.height - 0.5) &&
          inner.isNotEmpty) {
        return [
          node('group', {'align': true, 'children': inner}),
        ];
      }
      return inner;
    }
    if (o is r.RenderFlex) {
      // Rows and columns: their children carry their flex factor, so the
      // converter can make `Expanded` children fill in Figma auto layout.
      final kids = <Map<String, Object?>>[];
      for (final c in _paintedChildren(o)) {
        final nodes = record(c);
        final data = c.parentData;
        if (data is r.FlexParentData && (data.flex ?? 0) > 0) {
          for (final n in nodes) {
            n['flexFactor'] = data.flex;
          }
        }
        kids.addAll(nodes);
      }
      if (kids.isEmpty) return const [];
      return [
        node('group', {'flex': o.direction.name, 'children': kids}),
      ];
    }

    final ink = _ink(o);
    final inkDecoration = ink?.decoration;
    if (inkDecoration != null) {
      final props = _decoration(inkDecoration, o.size);
      if (props != null) {
        return [
          node('box', {...props, 'children': children(o)}),
        ];
      }
    }

    final inner = children(o);
    final type = o.runtimeType.toString();
    final isLeaf = inner.isEmpty && _paintedChildren(o).isEmpty;
    if (!isLeaf && !_silent.contains(type) && !_noPaint.contains(type)) {
      // A container we don't model may paint too (a chip's checkmark):
      // keep what it paints itself, under its children.
      final (back, front) = _paintAlone(o);
      if (back != null || front != null) {
        return [
          node('group', {
            'children': [
              if (back != null)
                node('image', {'image': back, 'fit': 'fill', 'crop': type}),
              ...inner,
              if (front != null)
                node('image', {'image': front, 'fit': 'fill', 'crop': type}),
            ],
          }),
        ];
      }
    }
    if (isLeaf && !_silent.contains(type)) {
      // Something we don't model paints here: keep its pixels.
      final id = _crop(rect);
      if (id != null) {
        return [
          _upright(node('image', {'image': id, 'fit': 'fill', 'crop': type})),
        ];
      }
    }
    return inner;
  }

  Map<String, Object?> _text(
    r.RenderParagraph o,
    Map<String, Object?> Function(String, [Map<String, Object?>]) node,
  ) {
    final style = _style(o.text);
    final family = style?.fontFamily ?? '';
    final plain = o.text.toPlainText();
    final isIcon =
        family == 'MaterialIcons' || family.endsWith('CupertinoIcons');
    if (isIcon && plain.runes.length == 1) {
      return node('icon', {
        'family': family.endsWith('CupertinoIcons') ? 'CupertinoIcons' : family,
        'codePoint': plain.runes.first,
        'size': style?.fontSize,
        'color': _hex(style?.color),
      });
    }
    if (_createdBy<f.Icon>(o)) {
      // An icon from a font Figma won't have: keep its pixels.
      final id = _crop(_bounds(o));
      if (id != null) {
        return _upright(node('image', {'image': id, 'fit': 'fill'}));
      }
    }
    return node('text', _textProps(o.text, o.textAlign, o.maxLines));
  }

  f.TextStyle? _style(f.InlineSpan span) {
    var style = span.style;
    f.TextStyle? first;
    span.visitChildren((child) {
      if (identical(child, span)) return true;
      first ??= child.style;
      return first == null;
    });
    if (first != null) style = style?.merge(first) ?? first;
    return style;
  }

  Map<String, Object?> _textProps(
    f.InlineSpan span,
    ui.TextAlign align,
    int? maxLines,
  ) {
    final style = _style(span);
    return {
      'text': span.toPlainText(),
      'style': {
        'family': style?.fontFamily,
        'size': style?.fontSize,
        'weight': style?.fontWeight?.value,
        'italic': style?.fontStyle == ui.FontStyle.italic,
        'color': _hex(style?.color ?? style?.foreground?.color),
        'height': style?.height,
        'letterSpacing': style?.letterSpacing,
        'decoration': style?.decoration?.toString(),
      },
      'align': align.name,
      'maxLines': maxLines,
    };
  }

  Map<String, Object?>? _decoration(f.Decoration decoration, ui.Size size) {
    if (decoration is f.BoxDecoration) {
      final border = decoration.border;
      Map<String, Object?>? stroke;
      if (border is f.Border &&
          border.isUniform &&
          border.top.style != f.BorderStyle.none) {
        stroke = {'color': _hex(border.top.color), 'width': border.top.width};
      } else if (border is f.Border &&
          border.bottom.style != f.BorderStyle.none &&
          border.bottom.width > 0) {
        // A divider-like bottom border.
        stroke = {
          'color': _hex(border.bottom.color),
          'width': border.bottom.width,
          'side': 'bottom',
        };
      } else if (border is f.Border &&
          border.top.style != f.BorderStyle.none &&
          border.top.width > 0) {
        stroke = {
          'color': _hex(border.top.color),
          'width': border.top.width,
          'side': 'top',
        };
      }
      final gradient = decoration.gradient;
      final image = decoration.image;
      final radius = decoration.shape == f.BoxShape.circle
          ? size.shortestSide / 2
          : decoration.borderRadius?.resolve(ui.TextDirection.ltr).topLeft.x;
      return {
        'fill': _hex(decoration.color),
        if (gradient != null) 'gradient': _gradient(gradient),
        'radius': radius,
        'stroke': stroke,
        'shadows': [
          for (final b in decoration.boxShadow ?? const <f.BoxShadow>[])
            {
              'color': _hex(b.color),
              'x': b.offset.dx,
              'y': b.offset.dy,
              'blur': b.blurRadius,
              'spread': b.spreadRadius,
            },
        ],
        if (image != null) 'image': _provider(image.image),
        if (image != null) 'fit': image.fit?.name ?? 'scaleDown',
      };
    }
    if (decoration is f.ShapeDecoration) {
      return {
        'fill': _hex(decoration.color),
        ..._shape(decoration.shape, size),
        'shadows': [
          for (final b in decoration.shadows ?? const <f.BoxShadow>[])
            {
              'color': _hex(b.color),
              'x': b.offset.dx,
              'y': b.offset.dy,
              'blur': b.blurRadius,
              'spread': b.spreadRadius,
            },
        ],
      };
    }
    return null;
  }

  Map<String, Object?> _gradient(f.Gradient g) {
    List<double> point(f.AlignmentGeometry a) {
      final r = a.resolve(ui.TextDirection.ltr);
      return [(r.x + 1) / 2, (r.y + 1) / 2];
    }

    if (g is f.SweepGradient) {
      // Stops as fractions of the full turn, starting at [rotation].
      final span = (g.endAngle - g.startAngle) / (2 * math.pi);
      final count = g.colors.length;
      final stops =
          g.stops ??
          [for (var i = 0; i < count; i++) count == 1 ? 0.0 : i / (count - 1)];
      final transform = g.transform;
      return {
        'type': 'sweep',
        'colors': [for (final c in g.colors) _hex(c)],
        // A sweep past a full turn: Figma's stops end at 1.
        'stops': [for (final s in stops) (s * span).clamp(0.0, 1.0)],
        'center': point(g.center),
        'rotation':
            g.startAngle +
            (transform is f.GradientRotation ? transform.radians : 0),
      };
    }
    return {
      'type': g is f.RadialGradient ? 'radial' : 'linear',
      'colors': [for (final c in g.colors) _hex(c)],
      'stops': g.stops,
      if (g is f.LinearGradient) 'begin': point(g.begin),
      if (g is f.LinearGradient) 'end': point(g.end),
      if (g is f.RadialGradient) 'center': point(g.center),
      if (g is f.RadialGradient) 'radius': g.radius,
    };
  }

  Map<String, Object?> _shape(f.ShapeBorder shape, ui.Size size) {
    double? radius;
    f.BorderSide? side;
    if (shape is f.RoundedRectangleBorder) {
      radius = shape.borderRadius.resolve(ui.TextDirection.ltr).topLeft.x;
      side = shape.side;
    } else if (shape is f.StadiumBorder) {
      radius = size.shortestSide / 2;
      side = shape.side;
    } else if (shape is f.CircleBorder) {
      radius = size.shortestSide / 2;
      side = shape.side;
    } else if (shape is f.ContinuousRectangleBorder) {
      radius = shape.borderRadius.resolve(ui.TextDirection.ltr).topLeft.x / 2;
      side = shape.side;
    } else if (shape is f.OutlinedBorder) {
      side = shape.side;
    }
    return {
      'radius': radius,
      if (side != null && side.style != f.BorderStyle.none && side.width > 0)
        'stroke': {'color': _hex(side.color), 'width': side.width},
    };
  }
}

Map<String, Object?> _theme(f.ThemeData d) {
  final s = d.colorScheme;
  final t = d.textTheme;
  f.TextStyle? style(f.TextStyle? x) => x;
  Map<String, Object?> text(f.TextStyle? x) => {
    'family': x?.fontFamily,
    'size': x?.fontSize,
    'weight': x?.fontWeight?.value,
    'height': x?.height,
    'letterSpacing': x?.letterSpacing,
  };
  return {
    'brightness': s.brightness.name,
    'colorScheme': {
      'primary': _hex(s.primary),
      'onPrimary': _hex(s.onPrimary),
      'primaryContainer': _hex(s.primaryContainer),
      'onPrimaryContainer': _hex(s.onPrimaryContainer),
      'secondary': _hex(s.secondary),
      'onSecondary': _hex(s.onSecondary),
      'secondaryContainer': _hex(s.secondaryContainer),
      'onSecondaryContainer': _hex(s.onSecondaryContainer),
      'tertiary': _hex(s.tertiary),
      'onTertiary': _hex(s.onTertiary),
      'tertiaryContainer': _hex(s.tertiaryContainer),
      'onTertiaryContainer': _hex(s.onTertiaryContainer),
      'error': _hex(s.error),
      'onError': _hex(s.onError),
      'errorContainer': _hex(s.errorContainer),
      'onErrorContainer': _hex(s.onErrorContainer),
      'surface': _hex(s.surface),
      'onSurface': _hex(s.onSurface),
      'surfaceDim': _hex(s.surfaceDim),
      'surfaceBright': _hex(s.surfaceBright),
      'surfaceContainerLowest': _hex(s.surfaceContainerLowest),
      'surfaceContainerLow': _hex(s.surfaceContainerLow),
      'surfaceContainer': _hex(s.surfaceContainer),
      'surfaceContainerHigh': _hex(s.surfaceContainerHigh),
      'surfaceContainerHighest': _hex(s.surfaceContainerHighest),
      'onSurfaceVariant': _hex(s.onSurfaceVariant),
      'outline': _hex(s.outline),
      'outlineVariant': _hex(s.outlineVariant),
      'shadow': _hex(s.shadow),
      'scrim': _hex(s.scrim),
      'inverseSurface': _hex(s.inverseSurface),
      'onInverseSurface': _hex(s.onInverseSurface),
      'inversePrimary': _hex(s.inversePrimary),
      'surfaceTint': _hex(s.surfaceTint),
    },
    'textTheme': {
      'displayLarge': text(style(t.displayLarge)),
      'displayMedium': text(t.displayMedium),
      'displaySmall': text(t.displaySmall),
      'headlineLarge': text(t.headlineLarge),
      'headlineMedium': text(t.headlineMedium),
      'headlineSmall': text(t.headlineSmall),
      'titleLarge': text(t.titleLarge),
      'titleMedium': text(t.titleMedium),
      'titleSmall': text(t.titleSmall),
      'bodyLarge': text(t.bodyLarge),
      'bodyMedium': text(t.bodyMedium),
      'bodySmall': text(t.bodySmall),
      'labelLarge': text(t.labelLarge),
      'labelMedium': text(t.labelMedium),
      'labelSmall': text(t.labelSmall),
    },
  };
}

// ---------------------------------------------------------------------------
// The capture.
// ---------------------------------------------------------------------------

Future<void> _settle(t.WidgetTester tester) async {
  // Not pumpAndSettle: progress indicators animate forever.
  await tester.pump();
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// Images decode asynchronously, which the test's fake clock never
/// finishes: decode them in real time, then rebuild.
Future<void> _decodeImages(t.WidgetTester tester) async {
  final images = t.find.byType(f.Image).evaluate().toList();
  if (images.isEmpty) return;
  await tester.runAsync(() async {
    for (final element in images) {
      final widget = element.widget as f.Image;
      try {
        await f
            .precacheImage(widget.image, element, onError: (_, _) {})
            .timeout(const Duration(seconds: 5));
      } catch (_) {
        // Network images fail in tests; they stay empty.
      }
    }
  });
  await _settle(tester);
}

// ---------------------------------------------------------------------------
// Custom painters as vectors.
// ---------------------------------------------------------------------------

/// A clip in force, as the painter set it.
class _Clip {
  _Clip(this.matrix, this.apply, this.bounds, {required this.rect});

  final Float64List matrix;
  final void Function(ui.Canvas) apply;

  /// Where it lets paint through, in the painter's coordinates.
  final ui.Rect bounds;

  /// Exactly [bounds] (an axis-aligned rect), so shapes inside it are
  /// untouched.
  final bool rect;
}

/// One draw call: how to replay it, and what it becomes.
class _Op {
  _Op(this.draw, this.matrix, this.clips, this.alpha);

  final void Function(ui.Canvas) draw;
  final Float64List matrix;
  final List<_Clip> clips;
  final double alpha;
}

class _VectorCanvas implements ui.Canvas {
  _VectorCanvas(this.recorder, this.size, this.name);

  final _Recorder recorder;
  final ui.Size size;
  final String name;

  /// Recorded nodes, in paint order (painter coordinates, `local`).
  final nodes = <Map<String, Object?>>[];

  /// Set when only an image of the whole painter shows what it drew.
  bool whole = false;

  r.Matrix4 _matrix = r.Matrix4.identity();
  List<_Clip> _clips = const [];
  double _alpha = 1;
  final _saves = <(r.Matrix4, List<_Clip>, double)>[];

  static const _maxNodes = 300;

  // --- State ---

  @override
  void save() => _saves.add((_matrix.clone(), _clips, _alpha));

  @override
  void saveLayer(ui.Rect? bounds, ui.Paint paint) {
    save();
    // A layer that only fades its content: its opacity. Anything else
    // (filters, blend modes) changes how everything in it combines.
    if (_plain(paint) && paint.shader == null) {
      _alpha *= paint.color.a;
    } else {
      whole = true;
    }
  }

  @override
  void restore() {
    if (_saves.isEmpty) return;
    final (m, c, a) = _saves.removeLast();
    _matrix = m;
    _clips = c;
    _alpha = a;
  }

  @override
  void restoreToCount(int count) {
    while (_saves.length >= count && _saves.isNotEmpty) {
      restore();
    }
  }

  @override
  int getSaveCount() => _saves.length + 1;

  @override
  void translate(double dx, double dy) => _matrix.translate(dx, dy);

  @override
  void scale(double sx, [double? sy]) => _matrix.scale(sx, sy ?? sx, 1);

  @override
  void rotate(double radians) => _matrix.rotateZ(radians);

  @override
  void skew(double sx, double sy) =>
      _matrix.multiply(r.Matrix4.skew(math.atan(sx), math.atan(sy)));

  @override
  void transform(Float64List matrix4) =>
      _matrix.multiply(r.Matrix4.fromFloat64List(matrix4));

  @override
  Float64List getTransform() => Float64List.fromList(_matrix.storage);

  // --- Clips ---

  void _clip(
    void Function(ui.Canvas) apply,
    ui.Rect local, {
    required bool rect,
  }) {
    final bounds = r.MatrixUtils.transformRect(_matrix, local);
    _clips = [
      ..._clips,
      _Clip(
        Float64List.fromList(_matrix.storage),
        apply,
        bounds,
        rect: rect && _axisAligned,
      ),
    ];
  }

  @override
  void clipRect(
    ui.Rect rect, {
    ui.ClipOp clipOp = ui.ClipOp.intersect,
    bool doAntiAlias = true,
  }) {
    if (clipOp == ui.ClipOp.difference) {
      // Cuts a hole: shapes can't show it.
      _clip(
        (c) => c.clipRect(rect, clipOp: clipOp, doAntiAlias: doAntiAlias),
        _everywhere,
        rect: false,
      );
      return;
    }
    _clip((c) => c.clipRect(rect, doAntiAlias: doAntiAlias), rect, rect: true);
  }

  @override
  void clipRRect(ui.RRect rrect, {bool doAntiAlias = true}) => _clip(
    (c) => c.clipRRect(rrect, doAntiAlias: doAntiAlias),
    rrect.outerRect,
    rect: false,
  );

  @override
  void clipRSuperellipse(
    ui.RSuperellipse rsuperellipse, {
    bool doAntiAlias = true,
  }) => _clip(
    (c) => c.clipRSuperellipse(rsuperellipse, doAntiAlias: doAntiAlias),
    rsuperellipse.outerRect,
    rect: false,
  );

  @override
  void clipPath(ui.Path path, {bool doAntiAlias = true}) {
    final copy = ui.Path.from(path);
    _clip(
      (c) => c.clipPath(copy, doAntiAlias: doAntiAlias),
      copy.getBounds(),
      rect: false,
    );
  }

  ui.Rect get _clipBounds {
    var bounds = _everywhere;
    for (final c in _clips) {
      bounds = bounds.intersect(c.bounds);
    }
    return bounds;
  }

  @override
  ui.Rect getLocalClipBounds() {
    final inverse = r.Matrix4.tryInvert(_matrix);
    return inverse == null
        ? ui.Rect.zero
        : r.MatrixUtils.transformRect(inverse, _clipBounds);
  }

  @override
  ui.Rect getDestinationClipBounds() => _clipBounds;

  /// What `drawPaint` and `drawColor` cover: the painter, within the clips
  /// (current coordinates).
  ui.Rect get _paintArea {
    final inverse = r.Matrix4.tryInvert(_matrix);
    final area = (ui.Offset.zero & size).intersect(_clipBounds);
    return inverse == null || area.isEmpty
        ? ui.Rect.zero
        : r.MatrixUtils.transformRect(inverse, area);
  }

  /// Far beyond the painter, for paint that covers everything.
  ui.Rect get _everywhere =>
      (ui.Offset.zero & size).inflate(size.longestSide + 100);

  // --- Shapes ---

  @override
  void drawColor(ui.Color color, ui.BlendMode blendMode) {
    final paint = ui.Paint()
      ..color = color
      ..blendMode = blendMode;
    _shape(
      'Color',
      [_Contour.rect(_paintArea)],
      paint,
      (c) => c.drawColor(color, blendMode),
      fillOnly: true,
    );
  }

  @override
  void drawPaint(ui.Paint paint) {
    final p = _copy(paint);
    _shape(
      'Paint',
      [_Contour.rect(_paintArea)],
      p,
      (c) => c.drawPaint(p),
      fillOnly: true,
    );
  }

  @override
  void drawRect(ui.Rect rect, ui.Paint paint) {
    final p = _copy(paint);
    _shape('Rect', [_Contour.rect(rect)], p, (c) => c.drawRect(rect, p));
  }

  @override
  void drawRRect(ui.RRect rrect, ui.Paint paint) {
    final p = _copy(paint);
    _shape(
      'Rounded rect',
      [_Contour.rrect(rrect)],
      p,
      (c) => c.drawRRect(rrect, p),
    );
  }

  @override
  void drawDRRect(ui.RRect outer, ui.RRect inner, ui.Paint paint) {
    final p = _copy(paint);
    _shape(
      'Ring',
      [_Contour.rrect(outer), _Contour.rrect(inner)],
      p,
      (c) => c.drawDRRect(outer, inner, p),
      evenOdd: true,
    );
  }

  @override
  void drawRSuperellipse(ui.RSuperellipse rsuperellipse, ui.Paint paint) {
    final p = _copy(paint);
    _pixels(
      'Superellipse',
      rsuperellipse.outerRect.inflate(p.strokeWidth / 2 + 2),
      (c) => c.drawRSuperellipse(rsuperellipse, p),
    );
  }

  @override
  void drawOval(ui.Rect rect, ui.Paint paint) {
    final p = _copy(paint);
    _shape(
      'Oval',
      [_Contour.arc(rect, 0, 2 * math.pi, center: false)],
      p,
      (c) => c.drawOval(rect, p),
    );
  }

  @override
  void drawCircle(ui.Offset c, double radius, ui.Paint paint) {
    final p = _copy(paint);
    final rect = ui.Rect.fromCircle(center: c, radius: radius);
    _shape(
      'Circle',
      [_Contour.arc(rect, 0, 2 * math.pi, center: false)],
      p,
      (cv) => cv.drawCircle(c, radius, p),
    );
  }

  @override
  void drawArc(
    ui.Rect rect,
    double startAngle,
    double sweepAngle,
    bool useCenter,
    ui.Paint paint,
  ) {
    final p = _copy(paint);
    _shape(
      'Arc',
      [_Contour.arc(rect, startAngle, sweepAngle, center: useCenter)],
      p,
      (c) => c.drawArc(rect, startAngle, sweepAngle, useCenter, p),
    );
  }

  @override
  void drawLine(ui.Offset p1, ui.Offset p2, ui.Paint paint) {
    final p = _copy(paint)..style = ui.PaintingStyle.stroke;
    _shape('Line', [_Contour.line(p1, p2)], p, (c) => c.drawLine(p1, p2, p));
  }

  @override
  void drawPath(ui.Path path, ui.Paint paint) {
    final p = _copy(paint);
    final copy = ui.Path.from(path);
    _shape(
      'Path',
      _Contour.path(copy),
      p,
      (c) => c.drawPath(copy, p),
      evenOdd: copy.fillType == ui.PathFillType.evenOdd,
    );
  }

  // --- What only pixels show ---

  @override
  void drawShadow(
    ui.Path path,
    ui.Color color,
    double elevation,
    bool transparentOccluder,
  ) {
    final copy = ui.Path.from(path);
    _pixels(
      'Shadow',
      copy.getBounds().inflate(elevation * 3 + 4),
      (c) => c.drawShadow(copy, color, elevation, transparentOccluder),
    );
  }

  @override
  void drawImage(ui.Image image, ui.Offset offset, ui.Paint paint) {
    final p = _copy(paint);
    _pixels(
      'Image',
      offset & ui.Size(image.width.toDouble(), image.height.toDouble()),
      (c) => c.drawImage(image, offset, p),
    );
  }

  @override
  void drawImageRect(ui.Image image, ui.Rect src, ui.Rect dst, ui.Paint paint) {
    final p = _copy(paint);
    _pixels('Image', dst, (c) => c.drawImageRect(image, src, dst, p));
  }

  @override
  void drawImageNine(
    ui.Image image,
    ui.Rect center,
    ui.Rect dst,
    ui.Paint paint,
  ) {
    final p = _copy(paint);
    _pixels('Image', dst, (c) => c.drawImageNine(image, center, dst, p));
  }

  @override
  void drawPoints(
    ui.PointMode pointMode,
    List<ui.Offset> points,
    ui.Paint paint,
  ) {
    if (points.isEmpty) return;
    final p = _copy(paint);
    final copy = List<ui.Offset>.of(points);
    var bounds = ui.Rect.fromPoints(copy.first, copy.first);
    for (final o in copy) {
      bounds = bounds.expandToInclude(ui.Rect.fromPoints(o, o));
    }
    _pixels(
      'Points',
      bounds.inflate(p.strokeWidth + 2),
      (c) => c.drawPoints(pointMode, copy, p),
    );
  }

  @override
  void drawRawPoints(
    ui.PointMode pointMode,
    Float32List points,
    ui.Paint paint,
  ) => drawPoints(pointMode, [
    for (var i = 0; i + 1 < points.length; i += 2)
      ui.Offset(points[i], points[i + 1]),
  ], paint);

  @override
  void drawParagraph(ui.Paragraph paragraph, ui.Offset offset) {
    const pad = 4.0; // shadows and glyphs that overhang their box
    // Laid out without a max width (TextPainter.layout()), a paragraph is
    // infinitely wide; its text starts at the left and is the longest line.
    final width = paragraph.width.isFinite
        ? paragraph.width
        : paragraph.longestLine;
    if (!width.isFinite || !paragraph.height.isFinite) return;
    final box = ui.Rect.fromLTWH(
      offset.dx - pad,
      offset.dy - pad,
      width + 2 * pad,
      paragraph.height + 2 * pad,
    );
    final m = _matrix.storage;
    final scale = math.sqrt(m[0] * m[0] + m[1] * m[1]);
    final similar =
        _affine &&
        (m[0] - m[5]).abs() < 1e-6 &&
        (m[1] + m[4]).abs() < 1e-6 &&
        scale > 0;
    final turned = r.MatrixUtils.transformRect(_matrix, box);
    if (!similar || !_inside(turned)) {
      _pixels('Text', box, (c) => c.drawParagraph(paragraph, offset));
      return;
    }
    // Upright, at its own size, then turned in Figma: crisp and rotatable.
    final w = box.width * scale, h = box.height * scale;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder)
      ..scale(_scale * scale)
      ..translate(-box.left, -box.top);
    _fade(canvas, () => canvas.drawParagraph(paragraph, offset));
    final id = _finish(recorder, w, h);
    final corner = r.MatrixUtils.transformPoint(_matrix, box.topLeft);
    _add({
      'type': 'image',
      'name': 'Text',
      'local': true,
      'rect': [corner.dx, corner.dy, w, h],
      'turn': math.atan2(m[1], m[0]),
      'image': id,
      'fit': 'fill',
    });
  }

  @override
  void drawPicture(ui.Picture picture) => whole = true;

  @override
  void drawVertices(
    ui.Vertices vertices,
    ui.BlendMode blendMode,
    ui.Paint paint,
  ) => whole = true;

  @override
  void drawAtlas(
    ui.Image atlas,
    List<ui.RSTransform> transforms,
    List<ui.Rect> rects,
    List<ui.Color>? colors,
    ui.BlendMode? blendMode,
    ui.Rect? cullRect,
    ui.Paint paint,
  ) => whole = true;

  @override
  void drawRawAtlas(
    ui.Image atlas,
    Float32List rstTransforms,
    Float32List rects,
    Int32List? colors,
    ui.BlendMode? blendMode,
    ui.Rect? cullRect,
    ui.Paint paint,
  ) => whole = true;

  /// Canvas methods newer than this harness.
  @override
  dynamic noSuchMethod(Invocation invocation) {
    whole = true;
    return null;
  }

  // --- Recording ---

  bool get _affine {
    final m = _matrix.storage;
    return m[3] == 0 && m[7] == 0 && m[11] == 0 && m[15] == 1;
  }

  bool get _axisAligned {
    final m = _matrix.storage;
    return _affine && m[1] == 0 && m[4] == 0;
  }

  /// Whether [bounds] (painter coordinates) is untouched by the clips.
  bool _inside(ui.Rect bounds) {
    for (final c in _clips) {
      if (!c.rect) return false;
      final b = c.bounds;
      if (bounds.left < b.left - 0.01 ||
          bounds.top < b.top - 0.01 ||
          bounds.right > b.right + 0.01 ||
          bounds.bottom > b.bottom + 0.01) {
        return false;
      }
    }
    return true;
  }

  /// Paint that a vector shows as is: no blur, filter or blend.
  static bool _plain(ui.Paint p) =>
      p.blendMode == ui.BlendMode.srcOver &&
      p.maskFilter == null &&
      p.imageFilter == null &&
      p.colorFilter == null &&
      !p.invertColors;

  static ui.Paint _copy(ui.Paint p) => ui.Paint()
    ..color = p.color
    ..blendMode = p.blendMode
    ..style = p.style
    ..strokeWidth = p.strokeWidth
    ..strokeCap = p.strokeCap
    ..strokeJoin = p.strokeJoin
    ..strokeMiterLimit = p.strokeMiterLimit
    ..isAntiAlias = p.isAntiAlias
    ..shader = p.shader
    ..maskFilter = p.maskFilter
    ..filterQuality = p.filterQuality
    ..colorFilter = p.colorFilter
    ..imageFilter = p.imageFilter
    ..invertColors = p.invertColors;

  void _add(Map<String, Object?> node) {
    nodes.add(node);
    if (nodes.length > _maxNodes) whole = true;
  }

  /// Draws [draw] under this layer's opacity.
  void _fade(ui.Canvas canvas, void Function() draw) {
    if (_alpha >= 1) return draw();
    canvas.saveLayer(
      null,
      ui.Paint()..color = ui.Color.fromRGBO(0, 0, 0, _alpha),
    );
    draw();
    canvas.restore();
  }

  /// [draw] replayed alone, as the painter drew it, cropped to [area]
  /// (painter coordinates).
  String _replay(ui.Rect area, void Function(ui.Canvas) draw) {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder)
      ..scale(_scale)
      ..translate(-area.left, -area.top);
    for (final c in _clips) {
      canvas.save();
      canvas.transform(c.matrix);
      c.apply(canvas);
      // Back to painter coordinates, keeping the clip.
      final inverse = r.Matrix4.tryInvert(r.Matrix4.fromFloat64List(c.matrix));
      if (inverse != null) canvas.transform(inverse.storage);
    }
    canvas.transform(_matrix.storage);
    _fade(canvas, () => draw(canvas));
    for (var i = 0; i < _clips.length; i++) {
      canvas.restore();
    }
    return _finish(recorder, area.width, area.height);
  }

  /// Ends [recorder] ([w] × [h] painter units) as one of the recorder's
  /// images, dropped later if nothing in it shows.
  String _finish(ui.PictureRecorder recorder, double w, double h) {
    final id = this.recorder._id();
    this.recorder._maybeEmpty.add(id);
    this.recorder._pending[id] = recorder.endRecording().toImage(
      math.max(1, (w * _scale).ceil()),
      math.max(1, (h * _scale).ceil()),
    );
    return id;
  }

  /// What only pixels show, drawn alone where it may paint ([local], in
  /// the canvas's current coordinates).
  void _pixels(String kind, ui.Rect local, void Function(ui.Canvas) draw) {
    var area = r.MatrixUtils.transformRect(
      _matrix,
      local,
    ).intersect(_clipBounds);
    area = area.intersect(_everywhere);
    if (area.isEmpty || area.width < 0.01 || area.height < 0.01) return;
    _add({
      'type': 'image',
      'name': kind,
      'local': true,
      'rect': [area.left, area.top, area.width, area.height],
      'image': _replay(area, draw),
      'fit': 'fill',
    });
  }

  void _shape(
    String kind,
    List<_Contour> contours,
    ui.Paint paint,
    void Function(ui.Canvas) draw, {
    bool evenOdd = false,
    bool fillOnly = false,
  }) {
    final stroke = paint.style == ui.PaintingStyle.stroke && !fillOnly;
    final m = _matrix.storage;
    final scale = math.sqrt(m[0] * m[0] + m[1] * m[1]);
    final uniform = (scale - math.sqrt(m[4] * m[4] + m[5] * m[5])).abs() < 1e-6;
    final width = paint.strokeWidth == 0 ? 1.0 : paint.strokeWidth * scale;
    final turned = [for (final c in contours) c.transform(m)];
    final bounds = _Contour.bounds(turned);
    final vector =
        _affine &&
        _plain(paint) &&
        !(stroke && (paint.shader != null || !uniform)) &&
        bounds != null &&
        _inside(stroke ? bounds.inflate(width / 2) : bounds);
    if (!vector) {
      final local = _Contour.bounds(contours) ?? ui.Rect.zero;
      final sigma =
          double.tryParse(
            RegExp(
                  r'([\d.]+)\)$',
                ).firstMatch(paint.maskFilter?.toString() ?? '')?.group(1) ??
                '',
          ) ??
          0;
      final spread =
          (stroke || paint.strokeWidth > 0 ? paint.strokeWidth / 2 : 0) +
          sigma * 3 +
          2;
      _pixels(kind, fillOnly ? local : local.inflate(spread), draw);
      return;
    }
    final color = paint.color.withValues(alpha: paint.color.a * _alpha);
    if (!stroke && paint.shader == null && color.a == 0) return;
    final node = <String, Object?>{
      'type': 'vector',
      'name': kind,
      'local': true,
      'rect': [bounds.left, bounds.top, bounds.width, bounds.height],
      'path': _Contour.svg(turned, bounds.topLeft),
      if (evenOdd) 'evenOdd': true,
    };
    if (stroke) {
      node['stroke'] = {'color': _hex(color), 'width': width};
      if (paint.strokeCap != ui.StrokeCap.butt) {
        node['cap'] = paint.strokeCap.name;
      }
    } else if (paint.shader != null) {
      // The shape stays a vector; the shader fills it as an image.
      node['image'] = _replay(bounds, draw);
    } else {
      node['fill'] = _hex(color);
    }
    _add(node);
  }
}

/// A run of path segments: `M`, then `L` and `C` (points are flat
/// `[x, y, ...]`), maybe closed.
class _Contour {
  _Contour(this.start, this.segments, {this.closed = false});

  final ui.Offset start;

  /// `L`: one point; `C`: three.
  final List<List<ui.Offset>> segments;
  final bool closed;

  factory _Contour.rect(ui.Rect r) => _Contour(r.topLeft, [
    [r.topRight],
    [r.bottomRight],
    [r.bottomLeft],
  ], closed: true);

  factory _Contour.line(ui.Offset a, ui.Offset b) => _Contour(a, [
    [b],
  ]);

  /// An elliptical arc of [rect] from [start] for [sweep] radians, as
  /// cubics of at most a quarter turn; through the center when [center].
  factory _Contour.arc(
    ui.Rect rect,
    double start,
    double sweep, {
    required bool center,
  }) {
    final full = sweep.abs() >= 2 * math.pi - 1e-9;
    if (full) sweep = 2 * math.pi * sweep.sign;
    final c = rect.center;
    final rx = rect.width / 2, ry = rect.height / 2;
    ui.Offset at(double a) =>
        ui.Offset(c.dx + rx * math.cos(a), c.dy + ry * math.sin(a));
    final segments = <List<ui.Offset>>[];
    final count = math.max(1, (sweep.abs() / (math.pi / 2) - 1e-9).ceil());
    final step = sweep / count;
    final k = 4 / 3 * math.tan(step / 4);
    var a = start;
    for (var i = 0; i < count; i++) {
      final b = a + step;
      final p0 = at(a), p3 = at(b);
      segments.add([
        p0 + ui.Offset(-rx * math.sin(a), ry * math.cos(a)) * k,
        p3 - ui.Offset(-rx * math.sin(b), ry * math.cos(b)) * k,
        p3,
      ]);
      a = b;
    }
    if (center && !full) {
      return _Contour(c, [
        [at(start)],
        ...segments,
      ], closed: true);
    }
    return _Contour(at(start), segments, closed: full);
  }

  factory _Contour.rrect(ui.RRect r) {
    if (r.isRect) return _Contour.rect(r.outerRect);
    final segments = <List<ui.Offset>>[];
    void corner(double cx, double cy, double rx, double ry, double from) {
      if (rx <= 0 || ry <= 0) return;
      final arc = _Contour.arc(
        ui.Rect.fromCenter(
          center: ui.Offset(cx, cy),
          width: rx * 2,
          height: ry * 2,
        ),
        from,
        math.pi / 2,
        center: false,
      );
      segments
        ..add([arc.start])
        ..addAll(arc.segments);
    }

    corner(
      r.right - r.trRadiusX,
      r.top + r.trRadiusY,
      r.trRadiusX,
      r.trRadiusY,
      -math.pi / 2,
    );
    if (r.trRadiusX <= 0 || r.trRadiusY <= 0) {
      segments.add([r.outerRect.topRight]);
    }
    corner(
      r.right - r.brRadiusX,
      r.bottom - r.brRadiusY,
      r.brRadiusX,
      r.brRadiusY,
      0,
    );
    if (r.brRadiusX <= 0 || r.brRadiusY <= 0) {
      segments.add([r.outerRect.bottomRight]);
    }
    corner(
      r.left + r.blRadiusX,
      r.bottom - r.blRadiusY,
      r.blRadiusX,
      r.blRadiusY,
      math.pi / 2,
    );
    if (r.blRadiusX <= 0 || r.blRadiusY <= 0) {
      segments.add([r.outerRect.bottomLeft]);
    }
    corner(
      r.left + r.tlRadiusX,
      r.top + r.tlRadiusY,
      r.tlRadiusX,
      r.tlRadiusY,
      math.pi,
    );
    if (r.tlRadiusX <= 0 || r.tlRadiusY <= 0) {
      segments.add([r.outerRect.topLeft]);
    }
    return _Contour(
      ui.Offset(r.left + r.tlRadiusX, r.top),
      segments,
      closed: true,
    );
  }

  /// A path's contours, traced: every pixel along them, corners found
  /// exactly, then simplified to within 0.05 px.
  static List<_Contour> path(ui.Path path) => [
    for (final metric in path.computeMetrics())
      if (metric.length > 0) _traced(metric),
  ];

  static _Contour _traced(ui.PathMetric metric) {
    final length = metric.length;
    final count = math.max(4, length.ceil());
    final points = <ui.Offset>[];
    ui.Tangent? previous;
    double previousAt = 0;
    for (var i = 0; i <= count; i++) {
      final at = length * i / count;
      final t = metric.getTangentForOffset(at);
      if (t == null) continue;
      if (previous != null && _turn(previous, t) > 0.3) {
        // A corner between the two samples: find where the direction jumps.
        var lo = previousAt, hi = at;
        for (var j = 0; j < 20; j++) {
          final mid = (lo + hi) / 2;
          final m = metric.getTangentForOffset(mid);
          if (m == null) break;
          if (_turn(previous, m) < _turn(m, t)) {
            lo = mid;
          } else {
            hi = mid;
          }
        }
        final corner = metric.getTangentForOffset((lo + hi) / 2);
        if (corner != null) points.add(corner.position);
      }
      points.add(t.position);
      previous = t;
      previousAt = at;
    }
    if (metric.isClosed &&
        points.length > 1 &&
        (points.last - points.first).distance < 0.01) {
      points.removeLast();
    }
    // A closed contour's last edge leads back to its start: simplify along
    // it too.
    var kept = _simplify([...points, if (metric.isClosed) points.first], 0.05);
    if (metric.isClosed && kept.length > 1) {
      kept = kept.sublist(0, kept.length - 1);
    }
    return _Contour(kept.first, [
      for (final p in kept.skip(1)) [p],
    ], closed: metric.isClosed);
  }

  static double _turn(ui.Tangent a, ui.Tangent b) {
    var d = (b.angle - a.angle).abs() % (2 * math.pi);
    if (d > math.pi) d = 2 * math.pi - d;
    return d;
  }

  /// Douglas–Peucker.
  static List<ui.Offset> _simplify(List<ui.Offset> points, double tolerance) {
    if (points.length < 3) return points;
    final keep = List<bool>.filled(points.length, false);
    keep[0] = keep[points.length - 1] = true;
    final stack = <(int, int)>[(0, points.length - 1)];
    while (stack.isNotEmpty) {
      final (a, b) = stack.removeLast();
      var worst = 0.0;
      var index = -1;
      final pa = points[a], pb = points[b];
      final d = pb - pa;
      final len = d.distance;
      for (var i = a + 1; i < b; i++) {
        final p = points[i] - pa;
        final dist = len < 1e-9
            ? p.distance
            : (p.dx * d.dy - p.dy * d.dx).abs() / len;
        if (dist > worst) {
          worst = dist;
          index = i;
        }
      }
      if (worst > tolerance && index > 0) {
        keep[index] = true;
        stack
          ..add((a, index))
          ..add((index, b));
      }
    }
    return [
      for (var i = 0; i < points.length; i++)
        if (keep[i]) points[i],
    ];
  }

  /// Through a 2D affine [m] (Matrix4 storage): Béziers stay exact.
  _Contour transform(Float64List m) {
    ui.Offset t(ui.Offset p) => ui.Offset(
      m[0] * p.dx + m[4] * p.dy + m[12],
      m[1] * p.dx + m[5] * p.dy + m[13],
    );
    return _Contour(t(start), [
      for (final s in segments) [for (final p in s) t(p)],
    ], closed: closed);
  }

  /// Tight bounds (curves sampled, not their control points).
  static ui.Rect? bounds(List<_Contour> contours) {
    double? l, t, r2, b;
    void add(ui.Offset p) {
      l = l == null ? p.dx : math.min(l!, p.dx);
      t = t == null ? p.dy : math.min(t!, p.dy);
      r2 = r2 == null ? p.dx : math.max(r2!, p.dx);
      b = b == null ? p.dy : math.max(b!, p.dy);
    }

    for (final c in contours) {
      var from = c.start;
      add(from);
      for (final s in c.segments) {
        if (s.length == 3) {
          for (var i = 1; i <= 16; i++) {
            final u = i / 16, v = 1 - u;
            add(
              from * (v * v * v) +
                  s[0] * (3 * v * v * u) +
                  s[1] * (3 * v * u * u) +
                  s[2] * (u * u * u),
            );
          }
        } else {
          add(s[0]);
        }
        from = s.last;
      }
    }
    if (l == null) return null;
    return ui.Rect.fromLTRB(l!, t!, r2!, b!);
  }

  /// SVG path data, relative to [origin].
  static String svg(List<_Contour> contours, ui.Offset origin) {
    String n(double v) {
      var s = v.toStringAsFixed(2);
      if (s.contains('.')) s = s.replaceFirst(RegExp(r'\.?0+$'), '');
      return s == '-0' ? '0' : s;
    }

    String p(ui.Offset o) => '${n(o.dx - origin.dx)} ${n(o.dy - origin.dy)}';
    final out = StringBuffer();
    for (final c in contours) {
      out.write('M ${p(c.start)} ');
      for (final s in c.segments) {
        out.write(
          s.length == 3
              ? 'C ${p(s[0])} ${p(s[1])} ${p(s[2])} '
              : 'L ${p(s[0])} ',
        );
      }
      if (c.closed) out.write('Z ');
    }
    return out.toString().trim();
  }
}
// END embedded

/// Records the render tree under [finder] as flutter2figma's runtime
/// capture does: frames, text, vectors and images with their positions in
/// the view, in a form that only changes when the UI does.
Future<Map<String, Object?>> captureTree(
  t.WidgetTester tester,
  t.Finder finder,
) async {
  final box = tester.renderObject<r.RenderBox>(finder);
  final view = tester.binding.renderViews.first;
  if (_loadedFamilies.isEmpty) {
    await tester.runAsync(_loadFonts);
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      s.SystemChannels.system.name,
      s.SystemChannels.system.codec.encodeMessage({'type': 'fontsChange'}),
      (_) {},
    );
    await _settle(tester);
  }
  if (await tester.runAsync(() => _loadMissingFamilies(view)) ?? false) {
    await _settle(tester);
  }
  await _decodeImages(tester);
  final captured = await tester.runAsync(() async {
    final layer = view.debugLayer! as r.OffsetLayer;
    final screenshot = await layer.toImage(
      view.paintBounds,
      pixelRatio: _scale,
    );
    final recorder = _Recorder(screenshot);
    final tree = recorder.record(box);
    await recorder.finish();
    return (recorder.prune(tree), recorder.images);
  });
  final (tree, images) = captured!;
  return _snapshot(tree, images);
}

/// The stable form of a recorded [tree]: keys sorted, numbers rounded to
/// 0.01 logical pixels, and image ids (which follow paint order) replaced
/// by the image's pixel size. Pixels themselves are left out: they differ
/// between hosts, and a structural golden must not.
Map<String, Object?> _snapshot(
  List<Map<String, Object?>> tree,
  Map<String, Uint8List> images,
) {
  Object? stable(Object? value, [String? key]) => switch (value) {
    String id when key == 'image' => _pngSize(images[id]),
    double v => _round(v),
    Map<String, Object?> m => {
      for (final k in m.keys.toList()..sort()) k: stable(m[k], k),
    },
    List<Object?> l => [for (final v in l) stable(v)],
    _ => value,
  };
  return {
    'format': 'flutter2figma/snapshot',
    'version': 1,
    'tree': stable(tree),
  };
}

num _round(double v) {
  final rounded = (v * 100).roundToDouble() / 100;
  if (rounded == 0) return 0;
  return rounded == rounded.truncateToDouble() ? rounded.toInt() : rounded;
}

/// `[width, height]` from a PNG's IHDR chunk.
List<int>? _pngSize(Uint8List? png) {
  if (png == null || png.length < 24) return null;
  final data = ByteData.sublistView(png);
  return [data.getUint32(16), data.getUint32(20)];
}
