### Fixed

- **Pruned deploy backups are no longer reported as discarded work (#609).**
  Conflict backups (`.af-backup-*`) were untracked and unignored, so `git status`
  listed every file in them and the foreign-work guard recorded them in its
  baseline. When a later deploy pruned an old backup folder, the next
  `SessionStart` warned about 131 "discarded" paths. All three deploy paths
  (`deploy.ps1`, `deploy.sh`, `af-deploy` `apply`) now append `.af-backup-*/` to
  the target's `.gitignore` once, in the file's own line endings, and only when
  the target is a git work tree and no rule already covers backup folders.
  The guard drops paths that `.gitignore` now covers from its report, so the
  first session after the rule lands does not warn about the old baseline
  either; a real loss in the same run is still reported. Tests:
  `test-foreign-guard.ps1` F17, `test-deploy-flags.ps1`,
  `test-deploy-nonrepo.sh` case I, `test_deploy_core.py`.
