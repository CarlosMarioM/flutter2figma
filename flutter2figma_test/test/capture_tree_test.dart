import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter2figma_test/flutter2figma_test.dart';
import 'package:flutter_test/flutter_test.dart';

class _Dot extends CustomPainter {
  const _Dot();

  @override
  void paint(Canvas canvas, Size size) => canvas.drawCircle(
    size.center(Offset.zero),
    size.shortestSide / 3,
    Paint()..color = const Color(0xFFE53935),
  );

  @override
  bool shouldRepaint(_Dot oldDelegate) => false;
}

Widget _app() => MaterialApp(
  home: Scaffold(
    body: Padding(
      padding: const EdgeInsets.fromLTRB(12, 80.333333, 12, 0),
      child: Column(
        children: [
          Container(
            height: 48,
            color: const Color(0xFF1E88E5),
            child: const Text('Hola'),
          ),
          const SizedBox(
            width: 30,
            height: 30,
            child: CustomPaint(painter: _Dot()),
          ),
        ],
      ),
    ),
  ),
);

void main() {
  testWidgets('two captures of the same UI are the same JSON', (tester) async {
    await tester.pumpWidget(_app());
    final first = jsonEncode(
      await captureTree(tester, find.byType(MaterialApp)),
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(_app());
    final second = jsonEncode(
      await captureTree(tester, find.byType(MaterialApp)),
    );

    expect(second, first);
    expect(first, contains('"Hola"'));
    expect(first, isNot(contains('80.333333')));
    expect(first, isNot(matches(RegExp(r'"img\d+"'))));
  });

  testWidgets('a UI change changes the JSON', (tester) async {
    await tester.pumpWidget(_app());
    final before = jsonEncode(
      await captureTree(tester, find.byType(MaterialApp)),
    );
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('Adiós'))),
    );
    final after = jsonEncode(
      await captureTree(tester, find.byType(MaterialApp)),
    );

    expect(after, isNot(before));
  });

  testWidgets('a capture matches the snapshot it wrote', (tester) async {
    final dir = Directory.systemTemp.createTempSync('capture_tree_test');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/app.json';

    await tester.pumpWidget(_app());
    autoUpdateGoldenFiles = true;
    expect(
      await captureTree(tester, find.byType(MaterialApp)),
      matchesDesignSnapshot(path),
    );
    autoUpdateGoldenFiles = false;

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(_app());
    expect(
      await captureTree(tester, find.byType(MaterialApp)),
      matchesDesignSnapshot(path),
    );
  });

  testWidgets('a network image that fails to load does not fail the test', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Image.network(
            'https://example.invalid/avatar.png',
            errorBuilder: (_, _, _) => const SizedBox(width: 40, height: 40),
          ),
        ),
      ),
    );

    final snapshot = await captureTree(tester, find.byType(MaterialApp));

    expect(snapshot['tree'], isNotEmpty);
  });
}
