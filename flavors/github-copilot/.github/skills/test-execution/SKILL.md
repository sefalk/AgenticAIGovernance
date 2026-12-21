---
name: test-execution
description: 'Run tests and lint from an agent — pre-defined task labels, phase-specific scoping, expected runtimes, the per-workflow test budget, and the shared test log. Read this before executing any test or lint run.'
---

# Test Execution

How agents actually run tests in this framework. The *rules* live in
`instructions/testing.instructions.md`; this is the operational detail behind
them. Read it when you are about to run something, not when you are writing a
test.

## When to Use

- Before the first test or lint run in a workflow step.
- When you need a scope the minimal inline task list does not cover.
- When deciding whether a run can be skipped in favour of the test log.

## Pre-Defined Tasks (preferred)

Use `run_task` with the task label. Arguments are fixed — no dynamic params.

| Task Label | Args | Primary Users |
|---|---|---|
| `tests: all` | `-Scope all` | refactorer, implementer (final) |
| `tests: domain` | `-Scope domain` | implementer, test-writer, test-critic |
| `tests: adapters` | `-Scope adapters` | implementer, test-writer |
| `tests: properties` | `-Scope properties` | test-writer, test-critic |
| `tests: contracts` | `-Scope contracts` | implementer |
| `tests: all + coverage` | `-Scope all -Coverage` | code-critic, implementer |
| `tests: domain + coverage` | `-Scope domain -Coverage` | code-critic, implementer |
| `tests: adapters + coverage` | `-Scope adapters -Coverage` | code-critic, implementer |
| `tests: domain + fail-fast` | `-Scope domain -FailFast` | test-writer (Red phase) |
| `tests: all + fail-fast` | `-Scope all -FailFast` | refactorer, implementer |
| `tests: all + coverage + save` | `-Scope all -Coverage -OutputFile` | code-critic |
| `tests: adapters + fail-fast` | `-Scope adapters -FailFast` | implementer |
| `lint: ruff check` | `-Scope all` | implementer, refactorer, code-critic |
| `lint: ruff check src` | `-Scope src` | implementer, refactorer |
| `lint: ruff check tests` | `-Scope tests` | test-writer, refactorer |
| `lint: changed files` | `-Scope changed` | implementer, refactorer |
| `lint: ruff fix` | `-Scope all -Fix` | refactorer |

All `lint:` tasks call `.github/scripts/run-lint.ps1`, which resolves the venv
interpreter itself — the workspace `.venv`, else the git toplevel's, else in a
`WORKTREE_VENV_MODE=shared` worktree the main checkout's; when nothing is found
it runs `bootstrap-python-env` itself (`PY_ENV_BOOTSTRAP=always`, default) or
reports BLOCKED (`ask`/`off`) (#579). It warns when the venv's ruff differs
from the `ruff==` pin in `DEP_DEV_FILE` — and derives the rule set
from `LINTING_STRICTNESS` in
`af-env.conf`. **Never invoke `ruff` directly** — task shells do not activate
the venv, so a bare `ruff` command fails with `CommandNotFoundException`, and a
direct call would bypass the configured strictness. It also would not
reproduce the gate's verdict even with the right `--select`:
`check-python-linting.py` applies the project's own ruff `ignore` /
`per-file-ignores` on top of the selected rules (visible as `project_ignore=`
in its output), so a direct `ruff check --select=...` call can show violations
the gate does not have — a wasted edit, and pressure to add a `# noqa` the
project never asked for (issue #124).

### Checking the gate's own file set

The stop-hook lint gate does not lint the repository — it lints the *branch
delta*: everything changed between `merge-base(HEAD, BASE_BRANCH)` and `HEAD`,
plus the staged or unstaged working tree. That is a different set from any
directory scope, which is why a green `lint: ruff check` run has never been
proof that the gate will pass.

`lint: changed files` reproduces that set exactly, so you can see what the gate
will say before it says it. Use it before handing off; use `lint: ruff check`
when you want the repository as a whole instead.

The scope reports `files=0` when the branch changes no Python — that is a pass,
not a skipped run. It fails loudly only when the changed set cannot be computed
at all (no git repository), because "I cannot tell" must never be reported as
"nothing to do".

## Fallback: `runTests` or `af-command/run_script` (dynamic cases only)

For file- or test-scoped runs, use `runTests` with `files` and/or `testNames`
arguments. For one-off invocations not covered by pre-defined tasks (e.g.,
syntax checks, custom lint), use `af-command/run_script`.

`runTests` writes a `.github/test-log.json` entry only when the project loads
the `af_test_log` pytest plugin (`pythonpath = [".github/scripts"]`,
`addopts = "-p af_test_log"` in `pyproject.toml`; the deploy warns while it is
missing, #180). Its entry carries `"run_by": "pytest-plugin"`, and a file- or
test-scoped run is filed as `partial`, never as a scope. Without the plugin,
`runTests` writes nothing (measured, #307): iterate with it, and when another
agent must see the result run the scope through a `tests:` label.

**Lint one file?** Use `lint: changed files` — the file you are working on is in
the branch delta. Never create a task label for a single file or a single
workflow: 66 of one consumer's 125 labels were exactly that, and duplicates
make `run_task` ambiguous.

**Caller-supplied arguments** go through `af-command/run_script`: a reviewed
script under `AF_SCRIPT_DIRS`, the arguments passed per call, no label minted.
Under the Copilot harness this is also the fallback when a subagent has no
terminal (#612). In an asking approval mode, the call first returns an approval
prompt naming the script and its content hash. The user answers it in the chat,
and the same call then resumes. A declined prompt returns `REFUSED`: report it
and do not retry through another route.
Where that server is not registered, only the fixed `run_task` labels remain:
report BLOCKED and ask the user to register it. `createAndRunTask` is removed
for every agent and denied by `block-dangerous` (#60).

Only `code-critic` and `coordinator` have `run_in_terminal` — other agents
must use `run_task`, `runTests`, or `af-command/run_script`.

When adding or editing tasks in `.vscode/tasks.json`, follow
`instructions/tooling.instructions.md`; a pre-commit guard enforces strict JSON.

If the thing you want to run has no reviewed script, the answer is to add one,
not to look for another route to it.

## Phase-Specific Test Strategy

| Phase | Agent | Preferred Task | Fallback (when -Filter/-File needed) |
|---|---|---|---|
| Red (verify failing) | test-writer | `tests: domain + fail-fast` | `runTests` with `files`/`testNames` |
| Green (make pass) | implementer | `tests: domain` | `runTests` with `files` |
| Green (full suite) | implementer | `tests: all` | — |
| Refactor (no regression) | refactorer | `tests: domain` | `runTests` with `files` |
| Code review (metrics) | code-critic | `tests: all + coverage` | — |
| Code review (save report) | code-critic | `tests: all + coverage + save` | — |
| Re-Red (specific test) | test-writer | — | `runTests` with `files` + `testNames` |

## Expected Runtimes

| Scope | Tests | Typical Runtime | Cost |
|---|---|---|---|
| domain | ~600 | ~5s | LOW — run freely |
| properties | ~40 | <1s | LOW — run freely |
| contracts | ~20 | ~2s | LOW — run freely |
| adapters | ~300 | ~15–20 min | HIGH — run sparingly |
| all | ~1100 | ~20 min | HIGH — once per workflow |

Counts and runtimes are indicative for a mature project — the cost *ordering*
is the durable part, not the absolute numbers.

## Test Budget per Workflow

**Cardinal Rule:** a full-suite run (`tests: all`) happens **at most ONCE** per
producer phase that changed code (Green, Refactor), run by that producer as its
last step. Stop hooks never run it: a 20-minute suite cannot finish inside a
hook's timeout (#497). All other test execution must be scoped.

| Agent | Budget | Scope | When to Skip |
|---|---|---|---|
| test-writer | 1–3 targeted runs | `-Filter` or `-File` on new tests, domain scope, fail-fast | Never runs all. Never adapters unless writing adapter tests. Stop hook runs only the changed test files (#507). |
| implementer | unlimited domain, 1 adapters (if changed), 1× all | domain during dev, adapters only if adapter code changed; `tests: all` once, after the last code change | Stop hook only reads the log: it blocks without a current, passing `all` entry and never runs the suite itself (#497). |
| refactorer | unlimited domain, 0 adapters, 1× all | domain after each step; `tests: all` once, after the last step | Stop hook only reads the log, as for the implementer. |
| code-critic | 0–1 scoped runs | domain+coverage or adapters+coverage | Accept implementer results if test log shows < 5 min old. Never re-run what test log shows as current. |
| test-critic | 0–2 targeted runs | `runTests` with `files`/`testNames`, only to verify a claim the test log cannot back | Read the test log first; never all, never adapters. |

## Test Log (`.github/test-log.json`)

The test runner automatically maintains a persistent test log at
`.github/test-log.json`. Each scoped run updates ONLY that scope's entry —
other scope data is preserved.

**Before running tests**, read the test log:

- Compare `last_run` with the last code change time.
- If the scope passed recently and no relevant code changed → **skip the run**.
- Report: `Tests: accepted from test log (domain: 619/619 passed, 5s ago)`.

The test log is the source of truth for cross-agent test visibility.

**Never accept an entry with `"status": "error"` as evidence.** That status
means the runner itself failed — wrong interpreter, missing dependency, usage
error, nothing collected — and no test was executed. Such an entry carries
`passed`/`failed`/`errors` as `null`, never `0`, precisely so that a run which
never happened cannot be read as a green one. Its `error_message` field holds
the interpreter's own words. Fix the runner and re-run the scope; do not report
the scope as passing and do not skip the run.

**Never accept an entry with `"status": "running"` as evidence either.** The
runner claims its entry *before* pytest starts and replaces it when pytest
returns, so `running` means one of exactly two things: a run is in flight right
now, or a run was interrupted — terminal closed, agent cancelled, machine
slept — and never reported. Counters and `exit_code` are `null`; `started`
holds the moment the entry was claimed. Neither case is a result: re-run the
scope. Before this marker existed, an interrupted run left the *previous*
entry in place, and a stale green was indistinguishable from a fresh one.

**A scope entry is only evidence for that scope when `"partial": false`.** A
run narrowed by `-File`/`--file` or `-Filter`/`--filter` covers less than the
scope it was narrowed from, so it is never written under a scope key at all —
it goes to the single `partial` entry, which names what it ran in `target` and
the `-k` expression in `selector`. Treat `partial` as a record of what was
executed, never as a scope result. Require `partial: false` explicitly rather
than reading a missing field as complete: every log written before this field
existed also lacks it, and those are the entries that cannot be trusted.

## Direct Invocation (terminal-capable agents only)

```bash
# Via terminal (for -Filter or -File):
.github/scripts/run-tests.ps1 -Scope domain -Filter "test_name"
.github/scripts/run-tests.ps1 -File tests/domain/test_helper.py
.github/scripts/run-tests.ps1 -Scope all -Coverage

# Mutation testing (manual only, not via task):
mutmut run --paths-to-mutate=<module> --tests-dir=tests/domain/
```

Never call `pytest` directly — the canonical runner resolves the interpreter,
applies the scope mapping, and writes the test log. A bare `pytest` call does
none of that.

## pytest Configuration (`pyproject.toml`)

```toml
[tool.pytest.ini_options]
testpaths = ["tests"]
markers = [
    "slow: tests taking > 5 seconds",
    "property: hypothesis property-based tests",
]
addopts = "-ra --strict-markers"
```

## References

- `instructions/testing.instructions.md` — the binding rules and quality gates
- `skills/unit-testing/SKILL.md` — how to write the tests being run
- `instructions/tooling.instructions.md` — authoring `.vscode/tasks.json`
