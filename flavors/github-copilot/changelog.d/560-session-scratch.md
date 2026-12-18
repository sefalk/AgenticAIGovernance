### Added

- **Session scratch directory with an audited, session-bound delete (#560).**
  `block-dangerous` hard-denies every recursive delete, so throwaway fixtures
  that agents created under the OS temp directory were never cleaned up.
  `SessionStart` now creates `<OS temp>/af-scratch/<key>/` per session (the key
  is a hash of the host session id) and names it in the session context. It
  retires session directories idle longer than `SCRATCH_RETENTION_DAYS` (7) to a
  trash, purges trash older than `SCRATCH_TRASH_HOURS` (24) and warns above
  `SCRATCH_WARN_MB` (1000). The one sanctioned delete is exactly
  `python .github/hooks/scripts/af-scratch.py remove <absolute path>`:
  `block-dangerous` allows it only inside the caller's own session directory.
  It denies another session's path, paths outside the root, links, `..` and
  wildcards, and subagents whose `agent_type` is not implementer, test-writer,
  refactorer or coordinator. The main agent carries no `agent_type` and is
  allowed. A subagent's payload carries its own `agent_id` as `session_id`, so
  `SubagentStart` links it to the spawning session and it uses the parent's
  directory. The delete is a move to the trash; a tree holding a link or `.git` is
  refused. Every decision is recorded in `.github/logs/scratch-audit.jsonl`.
  Both dialects share one Python core, `af-scratch.py`. Tests:
  `test-session-scratch.ps1` (both dialects).
