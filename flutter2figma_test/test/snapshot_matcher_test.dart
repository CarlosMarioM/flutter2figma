import 'dart:io';

import 'package:flutter2figma_test/flutter2figma_test.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> _snapshot(num width, String text) => {
  'format': 'flutter2figma/snapshot',
  'version': 1,
  'tree': [
    {
      'name': 'Column',
      'rect': [12, 80.33, 30, 500],
      'type': 'group',
      'children': [
        {
          'name': 'RichText',
          'rect': [12, 80.33, width, 48],
          'text': text,
          'type': 'text',
        },
      ],
    },
  ],
};

String _mismatch(Matcher matcher, Object? item) {
  final state = <Object?, Object?>{};
  expect(matcher.matches(item, state), isFalse);
  return matcher
      .describeMismatch(item, StringDescription(), state, false)
      .toString();
}

void main() {
  late Directory dir;
  late String path;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('snapshot_matcher_test');
    path = '${dir.path}/goldens/screen.json';
    addTearDown(() => autoUpdateGoldenFiles = false);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('without a golden it says how to make one', () {
    expect(
      _mismatch(matchesDesignSnapshot(path), _snapshot(57, 'Hola')),
      contains('--update-goldens'),
    );
  });

  test('--update-goldens writes indented JSON that then matches', () {
    autoUpdateGoldenFiles = true;
    expect(_snapshot(57, 'Hola'), matchesDesignSnapshot(path));
    autoUpdateGoldenFiles = false;

    expect(File(path).readAsStringSync(), startsWith('{\n  "format"'));
    expect(_snapshot(57, 'Hola'), matchesDesignSnapshot(path));
  });

  test('a difference names the node and the value', () {
    autoUpdateGoldenFiles = true;
    expect(_snapshot(57, 'Hola'), matchesDesignSnapshot(path));
    autoUpdateGoldenFiles = false;

    expect(
      _mismatch(matchesDesignSnapshot(path), _snapshot(29.98, 'Hola')),
      contains('tree > Column > RichText "Hola".rect[2]: 57 → 29.98'),
    );
  });

  test('numbers that differ by up to 0.01 match', () {
    autoUpdateGoldenFiles = true;
    expect(_snapshot(218.25, 'Hola'), matchesDesignSnapshot(path));
    autoUpdateGoldenFiles = false;

    expect(_snapshot(218.24, 'Hola'), matchesDesignSnapshot(path));
    expect(
      _mismatch(matchesDesignSnapshot(path), _snapshot(218.23, 'Hola')),
      contains('rect[2]: 218.25 → 218.23'),
    );
  });
}
