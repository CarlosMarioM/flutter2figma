import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Matches a snapshot from `captureTree` against the JSON golden at [path].
///
/// [path] is relative to the test file, like `matchesGoldenFile`. With
/// `flutter test --update-goldens` the golden is written instead.
///
/// ```dart
/// expect(
///   await captureTree(tester, find.byType(MaterialApp)),
///   matchesDesignSnapshot('goldens/login.json'),
/// );
/// ```
Matcher matchesDesignSnapshot(String path) => _SnapshotMatcher(path);

const _maxDifferences = 20;

/// Snapshots round to 0.01, and a value near a rounding boundary (218.245)
/// can land on either side on another host. The epsilon absorbs the float
/// error of the subtraction itself (218.25 - 218.24 = 0.010000000000019).
const _tolerance = 0.01 + 1e-9;
final _encoder = const JsonEncoder.withIndent('  ');

class _SnapshotMatcher extends Matcher {
  final String path;

  _SnapshotMatcher(this.path);

  File get _file {
    final comparator = goldenFileComparator;
    final base = comparator is LocalFileComparator
        ? comparator.basedir
        : Directory.current.uri;
    return File.fromUri(base.resolve(path));
  }

  @override
  bool matches(Object? item, Map<Object?, Object?> matchState) {
    final actual = jsonDecode(jsonEncode(item));
    final file = _file;
    if (autoUpdateGoldenFiles) {
      file
        ..createSync(recursive: true)
        ..writeAsStringSync('${_encoder.convert(actual)}\n');
      return true;
    }
    if (!file.existsSync()) {
      matchState['message'] =
          'no snapshot at ${file.path}; run flutter test --update-goldens';
      return false;
    }
    final differences = <String>[];
    _diff(jsonDecode(file.readAsStringSync()), actual, '', differences);
    if (differences.isEmpty) return true;
    matchState['message'] = [
      'differs from ${file.path}:',
      ...differences.take(_maxDifferences),
      if (differences.length > _maxDifferences)
        '… and ${differences.length - _maxDifferences} more',
    ].join('\n  ');
    return false;
  }

  @override
  Description describe(Description description) =>
      description.add('matches the design snapshot $path');

  @override
  Description describeMismatch(
    Object? item,
    Description mismatchDescription,
    Map<Object?, Object?> matchState,
    bool verbose,
  ) => mismatchDescription.add(matchState['message'] as String? ?? '');
}

/// Appends to [out] every place where [expected] and [actual] differ, as
/// `path: expected → actual`.
void _diff(Object? expected, Object? actual, String path, List<String> out) {
  String at(String step) => path.isEmpty ? step : '$path > $step';
  if (expected is Map && actual is Map) {
    final step = _label(actual);
    final here = step == null ? path : at(step);
    for (final key in {...expected.keys, ...actual.keys}) {
      if (key == 'children') continue;
      if (!expected.containsKey(key)) {
        out.add('$here: + $key ${jsonEncode(actual[key])}');
      } else if (!actual.containsKey(key)) {
        out.add('$here: - $key ${jsonEncode(expected[key])}');
      } else {
        _diff(
          expected[key],
          actual[key],
          here.isEmpty ? '$key' : '$here.$key',
          out,
        );
      }
    }
    _diff(expected['children'], actual['children'], here, out);
  } else if (expected is List && actual is List) {
    final nodes =
        expected.every((e) => e is Map) && actual.every((e) => e is Map);
    for (var i = 0; i < expected.length || i < actual.length; i++) {
      final step = nodes ? path : '$path[$i]';
      if (i >= expected.length) {
        out.add(
          '${nodes ? at(_label(actual[i] as Map) ?? '#$i') : step}: added',
        );
      } else if (i >= actual.length) {
        out.add(
          '${nodes ? at(_label(expected[i] as Map) ?? '#$i') : step}: removed',
        );
      } else {
        _diff(expected[i], actual[i], step, out);
      }
    }
  } else if (expected is num && actual is num) {
    if ((expected - actual).abs() > _tolerance) {
      out.add('$path: ${jsonEncode(expected)} → ${jsonEncode(actual)}');
    }
  } else if (expected != actual) {
    out.add('$path: ${jsonEncode(expected)} → ${jsonEncode(actual)}');
  }
}

/// How a recorded node is named in a difference: its widget, and its text.
String? _label(Map<Object?, Object?> node) {
  final name = node['name'];
  if (name is! String) return null;
  final text = node['text'];
  return text is String ? '$name "$text"' : name;
}
