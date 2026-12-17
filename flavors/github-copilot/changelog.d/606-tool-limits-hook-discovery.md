### Fixed

- **`tool-limits.json` no longer fails Copilot hook discovery (#606).** The
  Copilot agent host discovers every `*.json` below `.github/hooks`, including
  `hooks/scripts/`, and logged `hooks must be an object` for the guard's limit
  record at every discovery. The record now carries an empty version-1 `hooks`
  map, which registers nothing; its path and its `limits` are unchanged, so
  upgraded projects keep no stale copy. `test-long-line-guard.ps1` L13 checks
  that every JSON file below `.github/hooks` has a `hooks` object.
