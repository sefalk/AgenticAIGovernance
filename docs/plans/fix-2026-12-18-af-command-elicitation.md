**Workflow:** Bug Fix
**Branch:** `agent/612-mcp-elicitation`
**Status:** IN_PROGRESS
**AF Version:** 2.0.0

## Context

AF #612: under the Copilot harness, producer subagents need to run tests and scripts without broad shell access. Owner decision 7842028032: use native test tools or elicitation first, `af-command` as the fallback, and give a subagent a shell only by exception.

`af-command` asked for approval through the legacy server-to-client `ctx.elicit` request. The Copilot transport has no back channel for that request, so the prompt never reached the user and the call failed.

The minimal probe (comment 7842184392) showed that resolver elicitation works there. That is `Resolve`/`Elicit` under protocol `2026-07-28`: the tool returns an `InputRequiredResult`, and the client resumes the call with `input_responses` and `request_state`.

## References

- AF #612: observation, owner decision 7842028032, probe 7842184392, reviewed-mode run 7841846982
- AF #528: Copilot-harness migration epic
- AF #284: absent rather than gated execution surfaces

## Scope Assessment

- **Files affected:** 8. These are 4 code and test files, the `mcp-deploy` README, the test-execution skill, a changelog fragment and this plan.
- **Layers touched:** `mcp-deploy` command server and trust model, tests, docs
- **Complexity tier:** Standard
- **Estimated size:** medium (5 subtasks)
- **Not in scope:**
  - agent `tools:` lists;
  - `command_core`, which keeps the legacy `Approver.__call__`;
  - hooks;
  - the Local release line;
  - the root cause of the varying subagent tool set, which stays open in #612.
- **Risks:**
  - **Approval must stay fail-closed.** Script content, policy, mode or trust may change between the prompt and the run. The resumed call must re-check all of them and re-scan with the hook. A missing elicitation capability must fail and never fall through to a run.
  - **Agent-script runs in AF source worktrees.** In mode `ask` they need `.github/hooks/scripts/block-dangerous.ps1` at the workspace root. AF source worktrees only have the flavor copy, so `af-command` refuses such runs there, fail-closed. Do not work around this. Reviewed scripts run without the scan.
  - **Run logs.** They live in the worktree under `.github/logs/` and are not committed.

## Subtasks

### 1. Expressing the protocol contract as failing tests

- **Action:** Drive `test_command_server.py` through real `cs.mcp.call_tool` round trips instead of `FakeCtx`. Add four `authorize` cases to `test_command_trust.py`.
- **Files:** `mcp-deploy/tests/test_command_server.py`, `mcp-deploy/tests/test_command_trust.py`
- **Acceptance criteria:**
  - No elicitation capability → `MCPError`.
  - Cancel leaves the request open.
  - Decline → `REFUSED`, and nothing runs.
  - Changed content, changed policy, a re-scan before the run, and trust persisted only in mode `ask` are each covered.
- **Exit criterion:** The new cases fail against the legacy `ctx.elicit` implementation.
- **Status:** DONE

### 2. Resolver-based approval

- **Action:**
  - `command_server.py`: add `_PreparedRun`, `_prepare_run`, `_request_approval` and `_approval_refusal`; `run_script` resolves `prepared` and `approval`.
  - `command_trust.py`: add `ApprovalPlan`, `Approver.prepare()` and `Approver.authorize()`.
- **Files:** `mcp-deploy/af_deploy_mcp/command_server.py`, `mcp-deploy/af_deploy_mcp/command_trust.py`
- **Acceptance criteria:** The resumed call re-checks identity, hash, config, mode and trust, and re-scans with the hook. Trust persists only in mode `ask`.
- **Exit criterion:** All cases from subtask 1 pass.
- **Status:** DONE

### 3. Green suite

- **Action:** Run the reviewed script `.github/scripts/run-deploy-suite.py`.
- **Files:** none (verification only)
- **Acceptance criteria:** 0 failed, only listed skips, and `MIN_PASSED` met.
- **Exit criterion:** The suite reports OK.
- **Status:** DONE. Results:
  - **2026-12-18:** 9 failed. All had one cause: the result payload is JSON text in `content[0]`, not in `structuredContent`. `_payload` was fixed to read it there.
  - **2026-12-21:** 335 passed, 15 listed skips. The suite is still green after the lint refactor.
  - One interim run under parallel load failed only the wall-clock progress-timestamp test. It passed on a quiet re-run.

### 4. Docs, lint, dependency floor

- **Action:**
  - Describe resolver elicitation and its failure modes in the README "Command server" section and in the module docstring.
  - Name `af-command` as the no-terminal fallback in the test-execution skill.
  - Add the changelog fragment.
  - Confirm the `mcp` floor.
- **Files:** `mcp-deploy/README.md`, `.github/skills/test-execution/SKILL.md`, `changelog.d/612-af-command-elicitation.md`
- **Acceptance criteria:**
  - Ruff check and format are clean on the four code files.
  - The skill suites pass.
  - The command suites pass against the lowest allowed `mcp`.
- **Exit criterion:** All three hold. Measured results:
  - The command suites pass against SDK 2.0.0, so `mcp>=2,<3` stands.
  - `lint: changed files` covers only `SRC_DIR`/`tests`, so ruff was run directly on `mcp-deploy`.
  - On 2026-12-21, `af_command_note` was extended to recognize workspace-root `.mcp.json`; a regression test was added.
- **Status:** DONE

### 5. Live check and delivery

- **Action:** The probe session deploys the pushed commit. A producer subagent in a fresh Copilot session triggers an `ask`-mode `af-command` run. Both the approve and the decline path are exercised.
- **Files:** none in the AF repo (probe only)
- **Acceptance criteria:**
  - The approval prompt reaches the user.
  - Approve runs the script.
  - Decline returns `REFUSED` without running it.
  - Both runs appear in the command-run audit log.
- **Exit criterion:** The evidence is posted in AF #612. The PR is then opened against `dev`.
- **Status:** TODO

## Quality Gates

| Gate | Target | Type |
|---|---|---|
| Regression behavior | Deploy suite green, only listed skips | HARD |
| Fail-closed approval | No run without an accepted, re-checked approval | HARD |
| Live approval round trip | Probe evidence in #612 before the PR | HARD |

- **Suggested workflow:** Full TDD
- **Skills consulted:** `git-workflow`, `test-execution`, `unit-testing`

## Plan Approval

**Approved by:** owner decision 7842028032 in AF #612
**Verdict:** APPROVED

## Change Log

| Date | Agent | Change |
|---|---|---|
| 2026-12-18 | coordinator | Initial plan; subtasks 1 and 2 done |
| 2026-12-21 | coordinator | Suite green, docs/lint/floor done; plan completed to template |