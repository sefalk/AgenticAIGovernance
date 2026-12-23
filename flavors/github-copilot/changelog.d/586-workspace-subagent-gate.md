### Added

- **Inactive native worker exit-gate dispatcher (#586).** `subagent-gate.py`
  routes exact producer identities to their existing role gates, normalizes
  mixed identity aliases, lifts blocking verdicts, and replays per-child
  duplicate receipts without rerunning checks. Invalid input, missing gates
  and execution errors never become silent passes. The native registration
  remains a template pending fresh role-policy live acceptance; directly
  selected agents retain their frontmatter. CLI duplication, subagent
  PreToolUse delivery and Copilot transcript readers are not covered.
- **Dispatcher timeout safety (#586).** The measured 60-second internal gate
  deadline leaves room for process-tree cleanup and one retry before the
  template's unchanged `timeoutSec: 300`. Timed-out gates are terminated as a
  process tree with the system `taskkill.exe` on Windows; unverified cleanup
  remains fail-closed. A gate that finishes normally is no longer held open by
  a background child that inherited its output handles. The inactive template
  uses the command fields exercised by the disposable VS Code Agent Host
  control; production registration remains inactive. The POSIX
  process-group termination path is not covered by any test run yet.
