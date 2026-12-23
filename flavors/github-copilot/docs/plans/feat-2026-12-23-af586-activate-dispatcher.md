# Implementation Plan

> copilot:generated | planner | 2026-12-23

**Workflow:** Feature Development
**Branch:** `agent/586-activate-dispatcher`
**Status:** COMPLETED
**AF Version:** 1.28.7

## Context

Activate architecture A: the native workspace `subagentStop` dispatcher `.github/hooks/scripts/subagent-gate.py`, with exactly one owner per worker role. Owner go: [#586 decision](https://github.com/sefalk/AgenticAIGovernance/issues/586#issuecomment-7987793489).

> The compliance checker keeps its live-proven #605 route (`hooks/compliance-checker.json`). The dispatcher drops `compliance-checker` from `ROLES` so a checker stop runs its gate once; the dispatcher returns `{}` for it like any non-worker.

## References

- Prior plan: `docs/plans/fix-2026-12-22-af586-gate-process-tree-timeout.md`
- Dispatcher: `subagent-gate.py:3` (inactive docstring), `:24` (`ROLES`), `:330` (`main()` docstring)
- Tests: `test-subagent-gate.ps1:138` (G9), `:428-438` (R1), `:448` (R3); `suite-scope.json:266`
- Host semantics: https://docs.github.com/en/copilot/reference/hooks-reference (all entries run; `block` beats `modifiedResponse`; `{}` no-op)

## Scope Assessment

- **Files affected:** 9 (`subagent-gate.py`, `hooks/subagent-gate.json` (renamed from `.template`), `.af-manifest`, `test-subagent-gate.ps1`, `suite-scope.json`, `README.md`, `.github/hooks/README.md`, `changelog.d/586-workspace-subagent-gate.md`, this plan)
- **Layers touched:** framework hook/orchestration, registration config, regression suite, docs
- **Complexity tier:** Deep
- **Estimated size:** small (3 subtasks)
- **Not in scope:** POSIX/Bash host evidence; MP gate runtimes; removing frontmatter Stop hooks (separate Local-removal package); #553 Stage B; guards; telemetry; timeouts (`timeoutSec: 300`, inner 60s unchanged); `test-hooks.ps1` checker assertion (~4518) unchanged.
- **Risks:** (1) activation runs every worker stop through Python — a missing `python` blocks fail-closed, not open; (2) double ownership if any future `hooks/*.json` routes a dispatcher role — guarded by the new ownership case; (3) worktrees carry no hooks (#614), so only probe-folder evidence is valid; (4) untrusted workspaces skip hooks silently — evidence must show the dispatcher receipt, not just a complete lifecycle.
- **Rollback plan:** `git mv hooks/subagent-gate.json hooks/subagent-gate.json.template` and revert the manifest line; the ROLES change is safe to keep (checker still owned by #605).

## Subtasks

### 1. Single ownership in the dispatcher

- **Action:** Remove `compliance-checker` from `ROLES`; update module and `main()` docstrings (active; checker owned by `compliance-checker.json`).
- **Files:** `.github/hooks/scripts/subagent-gate.py`, `.github/scripts/test-subagent-gate.ps1`
- **Layer:** Orchestrator (framework hook)
- **Acceptance criteria:**
  - `ROLES == {"implementer","test-writer","refactorer","documenter"}`; no docstring says "inactive".
  - G9 uses a worker role (e.g. `documenter`) whose stub is absent and still reports the missing gate as a block.
  - New case: a `compliance-checker` stop, in camelCase native and PascalCase payload shapes, returns exactly `{}`, invokes no gate stub, and writes no file under the receipt dir.
- **Exit criterion:** `test-subagent-gate.ps1` passes all cases (69 + new) in PowerShell and available Bash dialect.
- **Tests needed:** G9 rewrite; checker no-op case (both payload shapes).
- **Dependencies:** none
- **Status:** DONE

### 2. Activate the registration

- **Action:** `git mv .github/hooks/subagent-gate.json.template .github/hooks/subagent-gate.json` (content byte-identical); add `hooks/subagent-gate.json` to `.af-manifest` after line 22; point `suite-scope.json:266` at the active file; R1/R3 read the active file.
- **Files:** `.github/hooks/subagent-gate.json`, `.github/.af-manifest`, `.github/scripts/suite-scope.json`, `.github/scripts/test-subagent-gate.ps1`
- **Layer:** Orchestrator (registration config)
- **Acceptance criteria:**
  - No `subagent-gate.json.template` remains; `git diff -M --stat` shows a 100% rename.
  - R1 asserts the active file: version 1, one `subagentStop` command entry, `bash`/`powershell` fields as before, no `exec`/`args`, `timeoutSec` 300. R3 reads `timeoutSec` from it.
  - New ownership case: dispatcher `ROLES` ∩ roles routed by every other `.github/hooks/*.json` = ∅, and `compliance-checker` is routed only by `compliance-checker.json`.
  - `.af-manifest` lists `hooks/subagent-gate.json` exactly once; R2 unchanged and passing.
- **Exit criterion:** `test-subagent-gate.ps1` and `test-hooks.ps1` pass (no new failures vs `origin/dev`).
- **Tests needed:** R1/R3 retarget; ownership-intersection case.
- **Dependencies:** 1
- **Status:** DONE

### 3. Docs and changelog

- **Action:** Describe the active dispatcher and the checker's single owner; edit the existing unreleased fragment in place (chosen over a second, contradictory fragment).
- **Files:** `README.md` (~509-545), `.github/hooks/README.md` (§ `compliance-checker.json`, ~631-637), `changelog.d/586-workspace-subagent-gate.md`
- **Layer:** Docs
- **Acceptance criteria:**
  - No remaining text in these files calls the dispatcher registration inactive or a template; `README.md` dispatcher table has no `compliance-checker` row (Citation Gate attributed to `compliance-checker.json`).
  - `.github/hooks/README.md` names `subagent-gate.json` as active and states each role has one owner.
  - Fragment says "Active", drops "remains a template", and passes `check-changelog-headings.py`.
- **Exit criterion:** `rg -n "inactive|json.template" README.md .github/hooks/README.md changelog.d/586-*.md` returns no dispatcher hit.
- **Tests needed:** none (docs); changelog check.
- **Dependencies:** 1, 2
- **Status:** DONE

## Implementation Sequence

1. Subtask 1 → Subtask 2 → Subtask 3 → live verification (coordinator)

## Quality Gates

| Gate | Target | Type |
|---|---|---|
| Dispatcher suite | `pwsh .github/scripts/test-subagent-gate.ps1` all pass | HARD |
| Hook suite | `pwsh .github/scripts/test-hooks.ps1` no new failures vs `origin/dev` | HARD |
| Changelog | `python .github/scripts/check-changelog-headings.py changelog.d/586-workspace-subagent-gate.md` exit 0 | HARD |
| Python lint | repo root: `ruff==0.16.2 format --check` and `check` on `git ls-files '*.py'` | HARD |
| Plan structure | `pwsh .github/scripts/test-plan-structure.ps1` pass | HARD |
| Single ownership | each worker role routed by exactly one registration | SOFT |

- **Live verification (coordinator, before attestation):** deploy to the trusted probe folder (not a worktree, #614). Controls: (a) worker block → exactly one retry, dispatcher receipt present; (b) checker stop → parent task result contains `compliance-checker:Stop` exactly once, no dispatcher checker receipt; (c) non-worker subagent → no receipt, result unchanged; (d) `test-hooks-integration.ps1` on the session returns pass.
- **Suggested workflow:** Full TDD
- **Skills consulted:** `task-decomposition`, `git-workflow`
- **Results:** `test-subagent-gate.ps1` 75/75; `test-hooks.ps1` 754/754; `check-changelog-headings` exit 0; changelog fragments 35 ok; `ruff format --check` (121 files) and `ruff check` pass; `test-plan-structure.ps1` all green; coverage N/A (PowerShell hook suite, no coverage tool).
- **Live verification:** 4/4 PASS in the trusted probe (fresh session `7c2e7279`, deployed @ `3745509`, payload SHA-256 equal to the commit): (a) test-writer block → exactly one retry, two dispatcher receipts; (b) `compliance-checker:Stop` exactly once in the parent result, no dispatcher receipt; (c) explore stop → `{}`, no receipt; (d) integration gate `pass`/`complete_lifecycle`, `failure_count` 0, `ask_requests` 0.

## Plan Approval

**Approved by:** auto-approved (3 subtasks; owner go on #586)
**Verdict:** APPROVED

## Follow-Up

- Receipt pruning: dispatcher receipts grow unbounded (code-critic A4).
- Stale `subagent-gate.json.template` remains in consumer repos after upgrade; cleanup beyond the changelog upgrade note (A3).
- Remove worker frontmatter `SubagentStop` hooks in the Local phase-out; double execution not separately observable live (A2, consistent with #587 finding B).
- Stop with `agentName` but no `agentType` blocks fail-closed (A1); not observed in 401 real stop inputs — keep monitoring.
- POSIX tree-kill and OEM codepage of `taskkill` output unverified.
- Load behaviour with parallel subagents not measured.
- test-writer provenance block reason cites root-relative `instructions/provenance.instructions.md`; should be `.github/instructions/…` (agent's view failed in the live run).

## Change Log

| Date | Agent | Change |
|---|---|---|
| 2026-12-23 | planner | Initial plan created |
| 2026-12-23 | documenter | Finalised: status COMPLETED, subtasks 1–3 DONE, results and live verification (4/4 PASS) recorded, Follow-Up added |
