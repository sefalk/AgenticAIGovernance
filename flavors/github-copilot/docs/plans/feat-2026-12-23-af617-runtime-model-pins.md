## Implementation Plan

<!-- copilot:generated | planner | 2026-12-23 -->

**Workflow:** Feature Development
**Branch:** `agent/617-runtime-model-pins`
**Status:** COMPLETED
**AF Version:** 2.0.0 (flavor `VERSION`; `.github/.af-version` absent in the framework source)

### Context

Deploy renders tier tokens as Local display names; Copilot documents runtime IDs, and the coordinator never picks a model per task. Change defaults to runtime IDs, give the coordinator a tier table plus a per-call `model` override rule, and adapt the #421 catalogue check. Owner decisions of 2026-12-23 are binding (per-role pins stay; AF suggests, coordinator decides; coordinator keeps no `model:`; Copilot-only, Local degrades). Issue: sefalk/AgenticAIGovernance#617. Sibling: #618 (out of scope).

> **Verified: the deploy paths need no change.** `resolve_tier_tokens` (deploy_core.py:80–107), `Resolve-TierTokens` (deploy.ps1:158–243) and deploy.sh (363–445) only split `AF_MODEL_*` on commas and emit a string or YAML list. No `(copilot)` literal exists in any of them (test_tier_defaults enforces it). Subtask 2 therefore edits config only; the three-path parity is proven by the existing parity tests staying green.

**Design answers**

- **A. Tier table (owner-approved 2026-12-23, as proposed).** Standard = role pin, pass no `model`. Deep = +1 tier (BALANCED→PREMIUM, EFFICIENT→BALANCED) for planner, implementer, test-critic, test-writer. Trivial = code-critic at BALANCED (all other roles keep their pin). Retry: after a REJECTED, the retried implementer/test-writer gets +1 tier, once, never above PREMIUM. Never adjusted: arbiter, refactorer, documenter, compliance-checker, researcher, ado-*/gh-* workers. PREMIUM is the ceiling. Quick Fix counts as Standard. Rationale: spend goes where a weak first pass costs a retry loop (Deep planning/implementation, rejected retries), and is saved where the gate is thin (Trivial). Refactorer is kept off the list because it runs with tests already green.
- **B. Mapping source: Option B.** The coordinator reads the rendered `model:` of a deployed reference agent per tier (PREMIUM `arbiter`, BALANCED `implementer`, EFFICIENT `documenter`) from `.github/agents/`. Evidence: tokens are rendered in `agents/` only (deploy.ps1:194 and deploy.sh:396 scan `agents` alone), so a token in a skill needs new rendering code in two paths plus parity tests, and the MCP path would behave differently (it scans every file). Option C is rejected: deploy reads payload defaults, so a project `af-env.conf` can be stale or lack the lines.
- **C. Display-name overrides.** Keep accepting them; never rewrite project-owned config. The check emits a non-fatal hint naming the catalogue ID. Deploy output is where the hint surfaces, since every deploy path already prints the check.
- **D. Rule 5.** Keep "design for the weakest executor" and "never branch task text on which model answers"; replace "the tier is a fallback list" with "the model is the role pin or the tier-table override (tdd-orchestration § 3a)".
- **E. Lists.** Pass the first entry of the reference agent's `model:` (string, or first list item) as the per-call `model`. The fallback list is lost for the override. **Measured (live, Copilot CLI host):** an unknown entry inside a frontmatter `model:` list is skipped silently and the next entry is used; a valid runtime ID passed per call yields `modelSelectionSource=explicit_override`. **Not measured:** what an unresolvable per-call `model` does; the CLI docs say it falls back to the session model, not to the agent pin. Rule: pass only an ID taken from a rendered reference agent (validated by the catalogue check at deploy); if the lookup fails or yields no entry, pass no `model`, so the role pin applies.

### References

- Issue #617; #418 (defaults home), #421 (catalogue check), #557 (effort, unchanged); #618 (sibling).
- `.github/skills/copilot-authoring/SKILL.md` § Model Assignment; `.github/agents/coordinator.agent.md` Cardinal Rule 5.

### Scope Assessment

- **Files affected:** 17 (config 1, script 1, agent 1, skills 2, tests 5, README 1, wiki 4 under repo-root `docs/wiki/`, changelog 1, plan 1).
- **Layers touched:** orchestrators (coordinator, tdd-orchestration), adapters (af-env.conf, check script), docs, tests. No deploy script changes.
- **Complexity tier:** Deep
- **Estimated size:** large (6 subtasks)
- **Not in scope:** session/main model, Fusion, user `subagents` settings, #618 inheritance, effort rendering, hooks, guards, timeouts, telemetry, #553/#586/#588 artifacts.
- **Risks:**
  - MEDIUM: coordinator.agent.md is budget-guarded (`AF_AGENT_CONTEXT_BUDGET_TOKENS=18600`); keep edits to about 3 lines and put the table in the skill.
  - MEDIUM: a per-call override leaves the agent's tier `reasoning-effort` unchanged (a BALANCED agent lifted to PREMIUM keeps `medium`); document, do not change.
  - MEDIUM: display-name entries are not verified to resolve under Copilot; the hint says so.
  - MEDIUM: the `task` tool's `model` parameter exists in the Copilot CLI; the VS Code subagent tool may lack it, so the docs state Local/VS Code degrades to the role pin.
  - MEDIUM: per-call fallback for an unknown ID is not measured; docs say session model. Mitigation is the deploy-time catalogue check plus the pass-nothing-on-lookup-failure rule, not a fallback.
  - LOW: the ID heuristic can drift from the catalogue; the check, not the heuristic, is authoritative.
  - No HIGH risk. Needs a human decision on the tier rule (A).
- **Rollback plan:** revert the branch; defaults return to display names, which still resolve. Projects holding display-name overrides are unaffected either way.

### Subtasks

#### 1. Tests first (red): runtime-ID fixtures and guards

- **Action:** Convert fixtures to IDs; guard no hard-coded IDs; add a table-vs-frontmatter drift test.
- **Files:** `mcp-deploy/tests/test_tier_defaults.py`, `test_model_tiers_check.py`, `test_effort_tiers.py`, `test_deploy_core.py`, `test_eol_parity.py` (keep each file's existing provenance header).
- **Layer:** Tests
- **Acceptance criteria:**
  - Defaults test asserts every `AF_MODEL_DEFAULT_*` entry matches `^[a-z0-9][a-z0-9.\-]*$` (no `(`, no spaces); the withdrawn-model guard uses `claude-(opus|sonnet|haiku)-[1-4]([.-]|$)`.
  - `test_no_deploy_path_hardcodes_a_model` also fails on any `claude-`/`gpt-` ID literal in the three deploy files.
  - Check tests: catalogue fixtures carry `id`; a name-only (display-name) entry exits 0 with a `HINT` naming the catalogue ID; an unknown entry exits 1; no catalogue exits 2; a `{"data": [...]}` catalogue still reads.
  - Drift test: parse `model: __AF_TIER_X__` from every `.github/agents/*.agent.md` and assert the tdd-orchestration § 3a table lists each role under its tier.
  - Effort tests assert unchanged `reasoning-effort` output with ID fixtures.
- **Exit criterion:** new/changed tests fail for the right reason; effort and EOL tests are already green.
- **Tests needed:** this subtask is the tests.
- **Dependencies:** none
- **Status:** DONE

#### 2. Defaults to runtime IDs

- **Action:** Set the defaults to `claude-opus-5.5, gpt-6-astra`; `claude-sonnet-5.5, gpt-6.1-sol`; `claude-haiku-5.5, gpt-6-luna`. Rewrite the format comment (runtime ID = catalogue `id`; display names still accepted, hinted).
- **Files:** `.github/af-env.conf` (lines ~114–138 only; effort block untouched)
- **Layer:** Adapter (config)
- **Acceptance criteria:**
  - Subtask 1 default and deploy-path tests pass.
  - Deploying the payload to a temp project via deploy_core renders `model:` lists of IDs.
  - For each tier the rendered `reasoning-effort:` line equals the `AF_EFFORT_DEFAULT_*` value (asserted in `test_effort_tiers.py` with ID-form model defaults, alongside `test_framework_ships_the_owner_defaults`).
  - ps1/sh/MCP outputs stay identical (`test_cross_tool_parity.py`: `test_ps1_deploy_then_mcp_dryrun_is_clean`, `test_mcp_apply_then_ps1_dryrun_is_clean`, `test_ps1_effort_override_matches_mcp`, `test_sh_deploy_then_mcp_dryrun_is_clean`); `test_eol_parity.py` stays green.
- **Exit criterion:** the tier-default and parity suites are green.
- **Tests needed:** covered by subtask 1.
- **Dependencies:** 1
- **Status:** DONE

#### 3. Catalogue check accepts runtime IDs

- **Action:** `catalogue_names` returns `{id}` and `{name}` for chat entries (skip entries without `id` for the id set). `check` matches the entry as-is against ids first, then the vendor-stripped entry against names. A name-only match prints `HINT  '<entry>' is a Local display name; Copilot expects runtime ID '<id>'`, taking the id from that catalogue entry. Docstring updated. Exit codes 0/1/2 unchanged (hints do not change them).
- **Files:** `.github/scripts/check-model-tiers.py`
- **Layer:** Adapter (script)
- **Acceptance criteria:**
  - Subtask 1 check tests pass.
  - Cyclomatic complexity of every function ≤ 10; changed-code coverage ≥ 80% line, ≥ 70% branch.
  - An all-ID tier list against a real-shaped catalogue exits 0 with no hint.
- **Exit criterion:** `test_model_tiers_check.py` green including the ps1 and MCP report cases.
- **Tests needed:** covered by subtask 1; add a catalogue entry lacking `id` as an edge case.
- **Dependencies:** 1
- **Status:** DONE

#### 4. Coordinator override rule and tier table

- **Action:** Add `§ 3a Per-call model override` to tdd-orchestration: role/tier table, adjustment rule (answer A, owner-approved), reference-agent lookup (B), first-entry rule (E), "pass only an ID taken from a rendered reference agent; if the lookup fails or yields no entry, or the tier is unadjusted, pass no `model` so the role pin applies" (per-call fallback for an unknown ID is unmeasured), note that the override reaches only Copilot-CLI-style `task` calls, and a pointer in § 3. Edit Cardinal Rule 5 (D) and one line in Subagent Context Injection pointing at § 3a.
- **Files:** `.github/skills/tdd-orchestration/SKILL.md`, `.github/agents/coordinator.agent.md`
- **Layer:** Orchestrator
- **Acceptance criteria:**
  - The § 3a table passes the subtask 1 drift test.
  - coordinator.agent.md still has no `model:` field and stays under the agent context budget (`check-context-budget.py` passes).
  - Rule 5 no longer says "never condition on the model" without the carve-out for the tier-table override.
- **Exit criterion:** drift test and context-budget check green.
- **Tests needed:** drift test from subtask 1.
- **Dependencies:** 1
- **Status:** DONE

#### 5. Docs and changelog

- **Action:** Document the runtime-ID format, main-model choice (human picks it; AF sets none), the per-call override, reading `modelSelectionSource` (`agent_definition_default` = pin, `explicit_override` = coordinator override; unknown entry skipped silently, hence the check), Local degradation (removal Feb 2027), and the display-name migration (accepted, hinted).
- **Files:** `.github/skills/copilot-authoring/SKILL.md` (§ Model Assignment), `README.md` (~325–334), `../../docs/wiki/10-agents.md`, `12-deployment.md`, `13-configuration.md`, `15-glossary.md`, `changelog.d/617-runtime-model-pins.md` (### Changed, same style as `557-reasoning-effort-tiers.md`).
- **Layer:** Docs
- **Acceptance criteria:**
  - No remaining `Model Name (vendor)` or `(copilot)` example in those files except in the migration note.
  - Each of the four issue doc topics appears in at least one file.
  - Fragment exists and describes the defaults change plus the override.
- **Exit criterion:** grep finds no stale format claim; the changelog fragment is committed.
- **Tests needed:** none (docs); the drift and grep checks above.
- **Dependencies:** 2, 3, 4
- **Status:** DONE

#### 6. Live probe verification (coordinator-owned)

- **Action:** After the PR is opened, deploy to a probe project and run live sessions; read `subagent.completed` events. A unit test is not host evidence.
- **Files:** none
- **Layer:** Verification
- **Acceptance criteria:**
  - One agent per tier (arbiter, implementer, documenter) reports `modelSelectionSource=agent_definition_default` with the intended runtime ID.
  - A Deep-tier planner call (or an adjusted retry) reports `modelSelectionSource=explicit_override` with the tier-table model.
  - Rendered `reasoning-effort` is unchanged in the probe project.
- **Exit criterion:** evidence is recorded in the PR.
- **Tests needed:** none
- **Dependencies:** 2, 3, 4, 5
- **Status:** DONE — run before the PR, not after it (see Change Log). Probe deployed from `b416ba2`; fresh Copilot CLI session `4618a34b`, `subagent.completed` events: arbiter `claude-opus-5.5`, implementer `claude-sonnet-5.5`, documenter `claude-haiku-5.5`, each `agent_definition_default` (14:44:29Z, 14:44:59Z, 14:45:26Z); Deep-tier planner `claude-opus-5.5` with `explicitModelOverride` set and `explicit_override` (14:45:58Z), derived by the probe coordinator from § 3a (BALANCED +1 → PREMIUM → first entry of `arbiter`). Rendered `reasoning-effort` in the probe: arbiter high, implementer medium, documenter low, planner medium; the `af-env.conf` diff against `dev` changes only the three `AF_MODEL_DEFAULT_*` lines.

### Implementation Sequence

1. Subtask 1 → Subtask 2 and Subtask 3 and Subtask 4 (parallel after 1) → Subtask 5 → Subtask 6.

### Quality Gates

| Gate | Target | Type |
|---|---|---|
| Line coverage (check-model-tiers.py) | ≥ 80% line, ≥ 70% branch | HARD |
| Complexity | ≤ 10 per function | HARD |
| `mcp-deploy/tests` full suite incl. tier, effort, EOL, cross-tool parity | green | HARD |
| Context budget (coordinator.agent.md) | within `AF_AGENT_CONTEXT_BUDGET_TOKENS` | HARD |
| No model literal in deploy paths | test passes for names and IDs | HARD |
| Live probe (subtask 6) | both sources shown | SOFT |

- **Suggested workflow:** Full TDD
- **Skills consulted:** task-decomposition, git-workflow

**Measured results** (coordinator and critics, 2026-12-23):

- Live probe (Subtask 6): all three criteria met; evidence under Subtask 6.

- `check-model-tiers.py`: line 95.8 % (91/95), branch 94.4 % (34/36); complexity ≤ 10 per function (inferred by code-critic).
- Full `run-deploy-suite.py`: 383 passed, 15 allowed skips, OK. An earlier run had one failure caused by a coordinator edit during the run; clean re-runs gave 365, then 383.
- Focused suite after the implementer batch: 69 passed, 1 skipped.
- Context budget: PASS (tdd-orchestration 6,674 / 7,150 per-skill; conditional 3,810 / 3,850).
- `ruff check` and `ruff format --check` clean (CI pin 0.16.2).
- CI script tests: changelog-fragments 25/25; always-on-restatement OK; skill-index-layout OK; env-change-gate 9/9.
- Commits: a4c78a3 (plan), 6c21167 (plan revision), 9a9a090 (owner approval), e0c3e30 (tests), ae025df (implementation), 4ac60bd (docs).

### Plan Approval

**Approved by:** human (owner), 2026-12-23 — plan and tier rule A approved as proposed

### Change Log

| Date | Agent | Change |
|---|---|---|
| 2026-12-23 | planner | Initial plan created |
| 2026-12-23 | planner | Revise plan: separate measured from unmeasured per-call model fallback (answer E, subtask 4, new MEDIUM risk); replace subtask 2 "byte-identical" criterion with named test assertions |
| 2026-12-23 | coordinator | Owner approved plan and tier rule A as proposed; status APPROVED |
| 2026-12-23 | coordinator | Subtask 5 scope extended to the `.github/MANIFEST.md` § 9 example and the `.github/instructions/copilot-authoring.instructions.md` checklist line, which still made stale `(copilot)` format claims |
| 2026-12-23 | coordinator | Fixtures `X (copilot)` in `test_deploy_core.py` and `test_eol_parity.py` intentionally left unchanged: those render paths are format-neutral (test-critic advisory 7) |
| 2026-12-23 | coordinator | Retry row in § 3a read cumulatively: "+1 over the rejected attempt's tier"; code-critic confirmed this is consistent with tier rule A |
| 2026-12-23 | coordinator | Doc corrections from the coordinator's own brief: the changelog no longer says display names went unresolved (#617 says they resolve under Copilot today; the canary measured only runtime IDs); Local sentences say Local documents display names and runtime-ID resolution there is unmeasured; `check-model-tiers.py` docstring aligned |
| 2026-12-23 | coordinator | Subtask 6 run before the PR instead of after it: an `agent/*` PR auto-merges on green CI and no attestation gate covers this change, so the live evidence had to exist first. All criteria met; status COMPLETED |

### Follow-Up

Unresolved findings from the critic reviews, carried for the PR or a later issue:

- Catalogue `WITHDRAWN` pattern does not match `claude-3.5-sonnet` (test-critic advisory).
- Code fences in tdd-orchestration § 3a (test-critic advisory).
- No test for the HINT line in the MCP `apply()` `model_check["lines"]` (test-critic advisory).
- Malformed catalogue shapes (`{"data": null}`, non-dict `capabilities`) raise uncaught TypeError or AttributeError in-process (code-critic #6).
- `"id": ""` is stored as a display name's runtime ID (code-critic round 2 #1).
- MANIFEST § 9 and copilot-authoring strategy tables contradict the actual tier mapping; README, `af-env.conf` and copilot-authoring tier lists omit `gh-*` workers (code-critic #7).
- Local resolution of runtime IDs is unmeasured. Record as a known risk in the PR (code-critic #8).
