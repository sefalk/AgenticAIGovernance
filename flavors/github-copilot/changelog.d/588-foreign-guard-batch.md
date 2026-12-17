### Fixed

- **`SessionStart` no longer times out after many paths became clean (#588).**
  `_foreign_guard.py record` ran one `git log` per path that was dirty at the
  previous baseline and is clean now — about 140 ms each on Windows. After a
  deploy pruned old `.af-backup-*` folders, 131 such paths pushed
  `session-context` past its 15 s timeout; the aborted run wrote no baseline, so
  every later session timed out the same way. The guard now asks git once for
  all paths committed since the baseline, and writes the new baseline before it
  compares, so one slow run cannot repeat itself. `test-foreign-guard.ps1` F16
  counts the `git log` calls for 40 cleaned paths.
