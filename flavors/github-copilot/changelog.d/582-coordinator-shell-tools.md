### Fixed

- **Coordinator command gates recognize Copilot shell tools (#582).** The
  shell-tool name set is centralized in `_common.ps1` / `_common.sh` and used
  by `block-dangerous` plus both coordinator hooks. The PreToolUse hook now
  applies its pytest, worktree, commit-message and Python-bootstrap checks to
  `powershell` and `Bash` as well as terminal tools. The PowerShell
  PostToolUse hook loads the shared helper, and both variants expose source-change
  warnings at the top level for Copilot and nested for Local. The Bash variant
  also JSON-encodes Git-quoted paths in those warnings. The PreToolUse baseline
  and the PostToolUse check list untracked files individually
  (`--untracked-files=all`), so a file added to an already untracked source
  directory is no longer hidden behind an unchanged `?? src/` entry.
