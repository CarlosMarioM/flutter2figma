# flutter2figma_test

Structural golden tests for Flutter. `captureTree` records a mounted widget
tree the way `flutter2figma export --runtime` does: frames, text, vectors
and images with their positions, text styles and colors. `matchesDesignSnapshot`
compares that record with a JSON golden.

A JSON golden is text: a pull request shows what changed (`rect[2]: 57 → 29.98`),
and git stores a few kilobytes instead of a new PNG on every change. It
compares structure, not pixels, so the same golden passes on macOS and Linux.

```dart
import 'package:flutter2figma_test/flutter2figma_test.dart';

testWidgets('login', (tester) async {
  await tester.pumpWidget(const MyApp());
  expect(
    await captureTree(tester, find.byType(MaterialApp)),
    matchesDesignSnapshot('goldens/login.json'),
  );
});
```

Write or refresh the goldens with `flutter test --update-goldens`.

## What a snapshot contains

- Keys sorted and numbers rounded to 0.01 logical pixels, so two runs of the
  same UI write the same file.
- Images (including what a `CustomPainter` draws that can't be a vector) as
  their size in pixels, `[width, height]`. Their pixels are not compared:
  they differ between hosts. Keep a screenshot of a failing test for that.

## What it does not catch

A change that only shows in pixels: a painter that draws a different
picture at the same size, or an image asset swapped for another of the same
size.

## Status

Beta, in this repository only (not on pub.dev yet). Depend on it by git:

```yaml
dev_dependencies:
  flutter2figma_test:
    git:
      url: https://github.com/CarlosMarioM/flutter2figma.git
      path: flutter2figma_test
```
