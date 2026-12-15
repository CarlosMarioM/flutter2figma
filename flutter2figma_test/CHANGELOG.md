## 0.1.0

- First release. `captureTree(tester, finder)` records a mounted widget tree
  as `flutter2figma export --runtime` does, and `matchesDesignSnapshot(path)`
  compares it with a JSON golden (`--update-goldens` writes it). A mismatch
  names the node and the value: `tree > Column > RichText "Hola".rect[2]:
  57 → 29.98`.
- Snapshots are stable across runs and hosts: keys sorted, numbers rounded to
  0.01, images kept as their pixel size.
