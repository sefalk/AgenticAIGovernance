### Added

- **Active native worker exit-gate dispatcher (#586).** The workspace
  registration `hooks/subagent-gate.json` runs `subagent-gate.py`, which
  routes the four worker roles (implementer, test-writer, refactorer,
  documenter) to their existing role gates, normalizes mixed identity
  aliases, lifts blocking verdicts, and replays per-child duplicate receipts
  without rerunning checks. The compliance checker stays on its own
  registration, `hooks/compliance-checker.json`; every other subagent gets
  `{}`. Invalid input, missing gates and execution errors never become silent
  passes. Worker frontmatter hooks are kept for the Local path. CLI
  duplication, subagent PreToolUse delivery and Copilot transcript readers
  are not covered. Upgrading from a release that shipped
  `hooks/subagent-gate.json.template`: that leftover file may be deleted; it
  is not loaded, as the host discovers `*.json` only.
- **Dispatcher timeout safety (#586).** The measured 60-second internal gate
  deadline leaves room for process-tree cleanup and one retry before the
  registration's unchanged `timeoutSec: 300`. Timed-out gates are terminated
  as a process tree with the system `taskkill.exe` on Windows; unverified
  cleanup remains fail-closed. A gate that finishes normally is no longer
  held open by a background child that inherited its output handles. The
  registration uses the command fields exercised by the disposable VS Code
  Agent Host control. The POSIX process-group termination path is not
  covered by any test run yet.
