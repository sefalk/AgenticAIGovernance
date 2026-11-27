### Fixed

- **Coordinator command gates recognize Copilot shell tools (#582).** The
  shell-tool name set is centralized in `_common.ps1` / `_common.sh` and used
  by `block-dangerous` plus both coordinator hooks. The PreToolUse hook now
  applies its pytest, worktree, commit-message and Python-bootstrap checks to
  `powershell` and `Bash` as well as terminal tools. The PostToolUse hook now
  reports source-file changes after `bash` / `Bash` calls too.
