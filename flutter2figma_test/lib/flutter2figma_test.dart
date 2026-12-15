/// Structural golden tests: [captureTree] records a mounted widget tree the
/// way flutter2figma's runtime capture does, and [matchesDesignSnapshot]
/// compares it with a JSON golden.
library;

export 'src/recorder.dart' show captureTree;
export 'src/snapshot_matcher.dart' show matchesDesignSnapshot;
