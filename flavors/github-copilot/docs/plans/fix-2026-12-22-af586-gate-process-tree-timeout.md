# Implementation Plan

> copilot:generated | planner | 2026-12-22

**Workflow:** Bug Fix
**Branch:** `agent/586-stop-tree-timeout`
**Status:** COMPLETED
**AF Version:** 1.28.6

## Context

The #586 dispatcher uses `subprocess.run(capture_output=True, timeout=...)` on Windows. When a role gate leaves a descendant holding inherited stdout/stderr pipes, CPython kills the direct process and then waits without a timeout to collect those pipes. The block verdict can therefore arrive after Agent Host's outer hook deadline, which is fail-open. Owner chose one native workspace dispatcher (A) and approved deadline shortening subject to measurement. This change fixes bounded process-tree execution; activation stays separate.

## References

- [Issue #586 decision and Windows host evidence](https://github.com/sefalk/AgenticAIGovernance/issues/586#issuecomment-7949138219)
- Existing timeout contract and role-routing regression: `.github/hooks/scripts/subagent-gate.py`, `.github/scripts/test-subagent-gate.ps1`
- Copilot hook timeout contract: https://docs.github.com/en/copilot/reference/hooks-reference#exit-codes-for-command-hooks

## Scope Assessment

- **Files affected:** 6 (including this plan; the suite-budget change is a one-line ceiling added after review)
- **Layers touched:** framework hook/orchestration and its regression suite
- **Complexity tier:** Standard
- **Estimated size:** small (1 subtask)
- **Not in scope:** production hook activation, changing the shipped template timeout, changing unrelated guards, Local release policy, and editing the shared main checkout.
- **Risks:** platform-specific descendant termination; a failed tree kill must remain a blocking unknown, not be reported as a successful timeout verdict. The command-hook schema must match the target Agent Host.

## Current Baseline (optional)

- Windows host: 60 concurrent real-gate results passed at concurrency 1/2/5; burst p95 10.338s, max 10.481s.
- Slow test-writer fixture: 64s child delay; internal 290s deadline returned at 72.914s. A 60s inner candidate returned its block only at 72.921s because descendants kept captured pipes open, missing a 70s outer deadline.
- Isolated process test: a two-second `subprocess.run(capture_output=True)` timeout returned in 6.422s with an inherited six-second grandchild, versus 2.031s when the grandchild did not inherit the pipes.
- Existing dispatcher regression: 63/63 passed, but does not cover descendant cleanup.

- Normal real-gate load passed all verdict and receipt checks: serial (10 calls) p95/max 6.225s; paired (10) 7.057s; five-way burst at 290s (20) p95 11.214s, max 12.047s; five-way burst at the 60s candidate (20) p95 10.349s, max 10.973s.
- Slow test-writer control: the 290s baseline completed in 71.922s and wrote its completion marker. The 60s candidate returned a blocking timeout in 60.979s; its completion marker was absent. Both receipts were valid and stderr was empty.
- `test-hooks.ps1 -Verbose`: 753 passed, 1 failed outside this diff (see Open Findings). The full AF suite remains blocked by the shared-venv guard; it was not bypassed.
- Candidate host control (2026-12-22, trusted disposable workspace, 300s outer timeout): `decision:block` after 60.421s, one retry with no decision after 0.797s, descendant gone, `test-hooks-integration.ps1` pass (max `subagentStop` 61.240s).
- The earlier `exec`/`args` runs produced no trace because the host logged `Repository hooks disabled because working directory is not trusted`; they do not show that `exec`/`args` fails. The inactive template uses the `bash`/`powershell` fields from the Copilot hooks reference, which ran in every trusted control. Live controls ran only in session scratch; the Probe checkout and permanent registration were untouched.
- These are local and disposable Agent Host measurements, not a production activation.
- After code and test review (both APPROVED): the focused dispatcher regression passed 69/69 in 66.5s and 71.5s (two runs). The added G30 case reproduces the normal-exit pipe drain on `origin/dev` (PowerShell 9.03s, Bash 8.60s) and returns in 0.98s/0.44s with the fix, verdict unchanged. `suite-budgets.json` raises the suite ceiling from 80s to 140s (about twice the measured runtime, per the file's rule) because G28-G30 deliberately wait out descendant delays.
- Final-code host control (2026-12-23, dispatcher files hash-identical to `f7e6c2d`, trusted disposable scratch workspace, top-level session): the dispatcher returned `decision:block` after 60.438s (host `subagentStop` 61.295s), the host retried once with `stop_hook_active=true`, and the retry returned no decision after 0.835s (host 1.680s). Attempt log `first`, `retry`; subagent start to completion 68.7s. The delayed descendant was no longer running and its marker was still absent after its 75-second delay. `test-hooks-integration.ps1` returned `pass` / `complete_lifecycle` with two `subagentStop` pairs (max 61.295s), zero failures and zero unmatched events.
- Three earlier attempts with the same code in an untrusted scratch folder never ran the hook (host: `Repository hooks disabled because working directory is not trusted`; `hook.end` after 1-3 ms without output), nested and top-level alike.

## Subtasks

### 1. Bound process-tree termination on timeout

- **Action:** Replace the pipe-draining `subprocess.run` path with bounded process waiting, file-backed standard streams, and explicit process-tree termination on timeout. Retain the original gate verdict on normal completion; if termination cannot be verified, return the existing fail-closed unknown-gate block. Reduce the inner deadline to 60 seconds only after loaded measurements confirm headroom; keep the outer timeout at 300 seconds and registration inactive.
- **Files:** `.github/hooks/scripts/subagent-gate.py`, `.github/hooks/subagent-gate.json.template`, `.github/scripts/test-subagent-gate.ps1`, `.github/scripts/suite-budgets.json`, `changelog.d/586-workspace-subagent-gate.md`
- **Layer:** framework hook/orchestration
- **Acceptance criteria:**
  - A focused Windows regression with a two-second test deadline and a descendant holding inherited stdout/stderr returns a blocking timeout verdict within six seconds total; the descendant is no longer running and its delayed marker is still absent after the descendant's own delay has elapsed. (Revised from one/five seconds after review: the shorter margin risked flakiness on loaded CI runners.)
  - A gate that passes and exits normally while a background child keeps the inherited handles open returns its own verdict without waiting for that child.
  - Under the existing five-way load profile, all normal gates pass with p95 and maximum latency at or below 15 seconds. The 64-second delayed gate blocks within 70 seconds, including process-tree termination.
  - A disposable Agent Host parent-control with the 60-second inner and existing 300-second outer deadlines delivers the block, performs exactly one retry, and finishes within 140 seconds; the delayed descendant is absent. This is validation only, not hook activation.
  - The inactive registration template uses the command fields verified in the target Agent Host; production registration remains inactive.
  - Existing dispatcher output, receipts, role routing, and malformed/non-AF behavior remain unchanged; failed or indeterminate tree termination returns a blocking unknown verdict.
  - Windows PowerShell and available Bash-dialect regression cases pass. The existing native registration stays inactive and the shipped outer timeout stays 300 seconds.
- **Exit criterion:** the focused descendant regression, full dispatcher suite, and loaded/host control measurements meet the stated limits without activating production registration.
- **Tests needed:** deterministic process-tree regression with a short inner deadline and live child marker; existing test-subagent-gate scenarios; deployed fixture timeout/retry control.
- **Dependencies:** none.
- **Status:** COMPLETED

## Quality Gates

| Gate | Target | Type |
|---|---|---|
| Regression suite | Existing dispatcher cases plus a descendant-held-output timeout case pass on Windows | HARD |
| Termination error handling | Failed or indeterminate process-tree termination returns a blocking unknown verdict | HARD |
| Loaded host control | Block reaches parent, one retry completes within 140 seconds, and no descendant remains | HARD |
| Scope and compatibility | Registration stays inactive; measured template schema, outer timeout and role payloads remain unchanged | SOFT |

- **Suggested workflow:** Full TDD
- **Skills consulted:** `tdd-orchestration`, `unit-testing`, `test-execution`, `performance-testing`, `git-workflow`, `git-worktrees`, `work-item-state`

## Plan Approval

**Approved by:** auto-approved (1 subtask, no high-risk scope expansion)
**Verdict:** APPROVED

### Open Findings

- `test-hooks.ps1 -Verbose` has one failure outside the changed files (`test-writer-pretooluse confines a write without starting Python`). It is pre-existing and tracked in #575: the result depends only on the working directory and branch (flavor directory on `agent/*` returns `{}`, repository root returns the TDD-isolation deny, a detached HEAD returns the branch deny), and the hook, `_common.ps1` and `test-hooks.ps1` are unchanged against `origin/dev`.
- The POSIX process-group termination path (`_kill_posix_process_group`) is not executed by any test: CI runs on Windows only and no WSL is available locally. The Bash-dialect cases exercise the Windows tree kill through Git Bash. Treat POSIX tree termination as unverified until a Linux/macOS run exists.
- Review advisories, not addressed here: `taskkill` diagnostics are in the OEM code page; background descendants of a gate that exits normally are not terminated (a Windows Job Object would cover them); real gate runtimes must stay below the 60-second inner deadline before activation; `copilot-scoped-probe.json.template` still uses `exec`/`args`.
- The VS Code Agent Host runs repository hooks only in a trusted working directory. In an untrusted one it skips them silently: `hook.end` reports success after 1-3 ms, and `test-hooks-integration.ps1` cannot tell that run from one where the hooks executed. Activation evidence for this dispatcher must therefore come from a trusted workspace and show the dispatcher's own trace or output, not only a complete lifecycle.
- The live fail-open result motivated this fix; it is not acceptance evidence for a production rollout.

## Change Log

| Date | Agent | Change |
|---|---|---|
| 2026-12-22 | planner | Initial plan created; acceptance criteria quantify process and host deadlines. |
| 2026-12-22 | coordinator | Process-tree load met the latency and 64s-block criteria; selected the measured 60s internal deadline. Agent Host parent-control remains pending. |
| 2026-12-22 | coordinator | Recorded focused and hook-suite results; hook suite has one unrelated failure, full suite remains blocked, and host parent-control is still pending. |
| 2026-12-22 | coordinator | Completed isolated host parent-control and aligned the inactive registration template to the measured command schema. |
| 2026-12-22 | coordinator | Passed the final 67-case dispatcher suite, including fail-closed process-tree termination errors; finalized scoped acceptance with broad-suite limitations retained. |
| 2026-12-22 | coordinator | Applied review findings: system `taskkill.exe`, platform checks, wider G28/G29 margins, new G30 normal-exit case, StrictMode-safe template checks, derived host-headroom check, suite budget 140s; classified the hook-suite failure as pre-existing (#575) and recorded the untested POSIX path. |
| 2026-12-23 | coordinator | Repeated the host control with the final code in a trusted scratch workspace (block 60.4s, retry 0.8s, descendant gone, integration gate pass); traced the earlier no-trace runs to workspace trust and corrected the `exec`/`args` conclusion. |
