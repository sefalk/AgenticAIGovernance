> copilot:generated | planner | 2026-12-22

**Workflow:** Bug Fix
**Branch:** `agent/586-stop-tree-timeout`
**Status:** APPROVED
**AF Version:** 1.28.6

## Context

The #586 dispatcher uses `subprocess.run(capture_output=True, timeout=...)` on Windows. When a role gate leaves a descendant holding inherited stdout/stderr pipes, CPython kills the direct process and then waits without a timeout to collect those pipes. The block verdict can therefore arrive after Agent Host's outer hook deadline, which is fail-open. Owner chose one native workspace dispatcher (A) and approved deadline shortening subject to measurement. This change first fixes bounded process-tree execution; activation stays separate.

## References

- [Issue #586 decision and Windows host evidence](https://github.com/sefalk/AgenticAIGovernance/issues/586#issuecomment-7949138219)
- Existing timeout contract and role-routing regression: `.github/hooks/scripts/subagent-gate.py`, `.github/scripts/test-subagent-gate.ps1`
- Copilot hook timeout contract: https://docs.github.com/en/copilot/reference/hooks-reference#exit-codes-for-command-hooks

## Scope Assessment

- **Files affected:** 4
- **Layers touched:** framework hook/orchestration and its regression suite
- **Complexity tier:** Standard
- **Estimated size:** small (1 subtask)
- **Not in scope:** production hook activation, changing the shipped template timeout, changing unrelated guards, Bash-host live claims, Local release policy, and editing the shared main checkout.
- **Risks:** platform-specific descendant termination; a failed tree kill must remain a blocking unknown, not be reported as a successful timeout verdict. Validate Windows and POSIX behavior independently.

## Current Baseline

- Windows host: 60 concurrent real-gate results passed at concurrency 1/2/5; burst p95 10.338s, max 10.481s.
- Slow test-writer fixture: 64s child delay; internal 290s deadline returned at 72.914s. A 60s inner candidate returned its block only at 72.921s because descendants kept captured pipes open, missing a 70s outer deadline.
- Isolated process test: a two-second `subprocess.run(capture_output=True)` timeout returned in 6.422s with an inherited six-second grandchild, versus 2.031s when the grandchild did not inherit the pipes.
- Existing dispatcher regression: 63/63 passed, but does not cover descendant cleanup.

## Subtasks

### 1. Bound dispatcher gate termination and output collection

- **Action:** Replace the pipe-draining `subprocess.run` path with bounded process waiting, file-backed standard streams, and explicit process-tree termination on timeout. Retain the original gate verdict on normal completion; if termination cannot be verified, return the existing fail-closed unknown-gate block. Only choose shorter inner/outer deadlines after loaded measurements demonstrate adequate margin.
- **Files:** `.github/hooks/scripts/subagent-gate.py`, `.github/scripts/test-subagent-gate.ps1`, `changelog.d/586-workspace-subagent-gate.md`
- **Layer:** framework hook/orchestration
- **Acceptance criteria:**
  - A focused Windows regression starts a role-gate descendant that inherits standard streams and outlives a short test-only deadline; the dispatcher emits a block within the host margin and no descendant survives or writes its completion marker.
  - Normal pass/block outputs, receipts, and malformed/non-AF inputs remain unchanged; failure to terminate is explicitly blocked, never a pass.
  - Windows and available Bash dialect tests pass; the full in-scope dispatcher suite passes.
  - Loaded normal gates, slow gates, and a real disposable Agent Host parent-control measure block delivery before the chosen host timeout. Do not activate production registration in this change.
- **Exit criterion:** focused descendant test, existing dispatcher suite, source gates, and separate Windows host timing evidence pass; production registration and its timeout remain unchanged.
- **Tests needed:** deterministic process-tree regression with a short inner deadline and live child marker; existing test-subagent-gate scenarios; deployed fixture timeout/retry control.
- **Dependencies:** none.
- **Status:** TODO

## Quality Gates

| Gate | Target | Type |
|---|---|---|
| Regression suite | Existing dispatcher cases plus a descendant-held-output timeout case pass on Windows | HARD |
| Termination error handling | Failed or indeterminate process-tree kill returns a blocking unknown result | HARD |
| Native live control | Host-visible block and one retry finish inside the new outer timeout; no child remains | HARD |
| Scope and compatibility | Inactive registration, unchanged role payloads, and POSIX process-group handling | SOFT |

- **Suggested workflow:** Full TDD
- **Skills consulted:** `tdd-orchestration`, `unit-testing`, `test-execution`, `performance-testing`, `git-workflow`, `git-worktrees`, `work-item-state`

## Plan Approval

**Approved by:** auto-approved (1 subtask, no high-risk scope expansion)
**Verdict:** APPROVED

### Open Findings

- None. The live fail-open result is the reason for this focused, gated implementation; it is not acceptance evidence for a production rollout.
