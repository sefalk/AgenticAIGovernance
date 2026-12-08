### Added

- **Inactive native worker exit-gate dispatcher (#586).** `subagent-gate.py`
  routes exact producer identities to their existing role gates, normalizes
  mixed identity aliases, lifts blocking verdicts, and replays per-child
  duplicate receipts without rerunning checks. Invalid input, missing gates
  and execution errors never become silent passes. The native registration
  remains a template pending fresh role-policy live acceptance; directly
  selected agents retain their frontmatter. CLI duplication, subagent
  PreToolUse delivery and Copilot transcript readers are not covered.
- **Dispatcher timeout safety (#586).** The internal 290-second gate limit is
  regression-pinned to remain at least 10 seconds below the template's
  `timeoutSec: 300`; an internal timeout is verified to return a blocking
  verdict before the host's outer timeout can silently pass it.
