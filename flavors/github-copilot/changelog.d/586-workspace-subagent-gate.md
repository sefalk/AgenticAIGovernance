### Added

- **Inactive native worker exit-gate dispatcher (#586).** `subagent-gate.py`
  routes exact producer identities to their existing role gates, normalizes
  mixed identity aliases, lifts blocking verdicts, and replays per-child
  duplicate receipts without rerunning checks. Invalid input, missing gates
  and execution errors never become silent passes. The native registration
  remains a template pending fresh role-policy live acceptance; directly
  selected agents retain their frontmatter. CLI duplication, subagent
  PreToolUse delivery and Copilot transcript readers are not covered.
