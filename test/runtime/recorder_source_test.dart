import 'dart:io';

import 'package:test/test.dart';

import '../../tool/embed_recorder.dart';

void main() {
  test('the embedded recorder matches flutter2figma_test', () {
    expect(
      File(generatedPath).readAsStringSync(),
      generated(File(recorderPath).readAsStringSync()),
      reason: 'Run: dart run tool/embed_recorder.dart',
    );
  });
}
