---
title: Configuration
type: ops-note
description: Reference for af-env.conf — the L4 binding read by all hooks and the test runner.
tags: [aaig, flavor, config, reference]
updated: 2026-07-29
sources: [flavors/github-copilot/.github/af-env.conf]
---

# Configuration

`.github/af-env.conf` is the flavor's **L4 binding**: a `KEY=value` file read by
every hook script and the canonical test runner. It is marked `[customizable]`,
so [deploy](12-deployment.md) never overwrites it. This page groups the keys by
purpose; the file itself carries authoritative inline documentation.

## Project & language

| Key | Purpose |
|---|---|
| `SRC_DIR` | Source package directory (e.g. `src`, `mpusage`) |
| `PROJECT_LANGUAGE` | Active language profile (`python`) |
| `PY_ENV_BOOTSTRAP` | Behavior when no `.venv` exists: `ask` / `always` / `off` |

## Agent autonomy

Controls the [three-tier classifier](11-hooks-and-autonomy.md):

| Key | Purpose |
|---|---|
| `AUTONOMY_LEVEL` | Default tier set: `conservative` / `balanced` / `autonomous` |
| `AUTONOMY_CAT_*` | Per-category override (`GIT_READ`, `GIT_FEATURE`, `GIT_MERGE`, `TESTS`, `FS_READ`, `FS_WRITE`, `PKG_INSTALL`, `DATABRICKS`, `CLOUD_READ`) — `auto` / `ask` / `deny` |
| `PROTECTED_BRANCHES` | Branches never pushed/merged to directly (default `main,master,dev`) |
| `WEB_FETCH_ALLOWLIST` | Domains auto-approved for the researcher |

> `FS_WRITE` is opt-in: it auto-approves *non-destructive* local writes
> (`Set-Content`, `mkdir`, `cp`/`mv`, a `> file` redirect, a single-file delete).
> Recursive/force deletes stay hard-denied regardless of the setting.

## Agent model tiers

Resolved into each subagent's `model:` at [deploy time](12-deployment.md); the
coordinator stays unpinned.

| Key | Applies to |
|---|---|
| `AF_MODEL_TIER_PREMIUM` | arbiter, code-critic (deep reasoning) |
| `AF_MODEL_TIER_BALANCED` | planner, implementer, test-critic |
| `AF_MODEL_TIER_EFFICIENT` | test-writer, refactorer, documenter, researcher, compliance-checker, `ado-*` workers |

Format: Copilot runtime model IDs — the catalogue `id`, e.g.
`claude-sonnet-5.5`. Comma-separated entries become a YAML list in fallback
order; the host skips an unresolvable entry silently, which is why deploy runs
a catalogue check (#421). Blank = deploy's curated built-in default.

A project value in the older display-name format (`Claude Sonnet 5.5
(copilot)`) is still accepted: the check prints a HINT naming the runtime ID,
and deploy never rewrites your `af-env.conf`. The VS Code **Local** agent mode
documents display names as its format; whether it resolves runtime IDs is not
measured. Local support is scheduled for removal in February 2027.

Each tier also sets the subagent's `reasoning-effort:` (#557). Without it a
subagent runs at the effort of the chat that called it.

| Key | Default | Meaning |
|---|---|---|
| `AF_EFFORT_TIER_PREMIUM` | `high` | blank = default, `inherit` = no line |
| `AF_EFFORT_TIER_BALANCED` | `medium` | |
| `AF_EFFORT_TIER_EFFICIENT` | `low` | |

Values: `low`, `medium`, `high`, `xhigh`, `max` (the last two only on models
that offer them). An agent's own `reasoning-effort:` wins.

## Dependencies & quality

| Key | Purpose |
|---|---|
| `DEP_FILE` / `DEP_DEV_FILE` | Runtime / dev dependency spec files |
| `LINTING_STRICTNESS` | ruff rule set for the lint gate in the implementer and refactorer stop hooks: `minimal` / `standard` / `strict` |
| `BASE_BRANCH` | Branch the lint gate diffs against to find files an earlier phase of the same workflow committed (default `dev`) |
| `PYLANCE_TYPE_CHECKING` | Mirrors `python.analysis.typeCheckingMode` (`off`…`strict`) |
| `NOTEBOOKS_ENABLED` | Registers the `nbstripout` git filter when `true` |

### Lint gate scope

The lint gate's input set is the **branch delta** —
`merge-base(HEAD, BASE_BRANCH)..HEAD` — not just the current step's diff.
Without this, files the workflow committed in an earlier phase (Red-phase test
files above all) were invisible to every later phase and shipped unlinted.

The two sets are linted separately so pre-existence is part of the decision:

- **Current step** — violations block with the usual message.
- **Inherited from an earlier phase** — violations also block, but the message
  names them as such and offers two legal moves: fix them, or acknowledge each
  with `# noqa: RULE  # reason` in its own standalone commit. Acknowledgement
  is already enforced elsewhere (ignore-justification and atomic-ignore-commit
  gates) and shows up in the PR diff, so debt becomes an explicit, reviewable
  decision instead of being carried silently.

`BASE_BRANCH` is deliberately separate from `ADO_DEFAULT_TARGET_BRANCH`, which
is capability-scoped to the Azure DevOps integration; the lint gate must work
with no provider configured. If the branch cannot be resolved (locally or as
`origin/<name>`), the inherited set is empty and the gate falls back to the
current-step scope — degradation never turns into a block.

## Large-file commit guard

| Key | Purpose |
|---|---|
| `LARGE_FILE_MAX_BYTES` | Staged-blob size threshold (default `1048576` = 1 MB) |
| `LARGE_FILE_ALLOWLIST` | Comma-separated fnmatch globs exempt from the guard |

Enforced by a **real git pre-commit hook** deployed to
`.github/hooks/git/pre-commit` — see [Hooks & Autonomy](11-hooks-and-autonomy.md).

## Worktrees

| Key | Purpose |
|---|---|
| `WORKTREE_ENABLED` | Run agent workflows in isolated git worktrees |
| `WORKTREE_DIR` | Where worktrees are created (auto-computed if blank) |
| `WORKTREE_VENV_MODE` | `shared` (reuse parent `.venv`) / `isolated` |
| `WORKTREE_BRANCH_PREFIX` | Branch naming prefix (default `agent`) |

> **Limitation.** Only **one** active worktree at a time is supported — hook
> routing uses a single-path sentinel (`.github/.active-worktree`). Creating a
> second worktree while the first is active breaks routing for the first task.
> Default is `WORKTREE_ENABLED=false`.

## Deploy retention

| Key | Purpose |
|---|---|
| `BACKUP_PRUNE_DAYS` | Retention for `.af-backup-*` conflict backups (default 14; `0` disables) |

## Session scratch directory

See [Hooks & Autonomy](11-hooks-and-autonomy.md#session-scratch-directory-560).

| Key | Purpose |
|---|---|
| `SCRATCH_RETENTION_DAYS` | Session scratch dirs idle this long go to the trash at `SessionStart` (default 7) |
| `SCRATCH_TRASH_HOURS` | Trash entries older than this are deleted for good (default 24) |
| `SCRATCH_WARN_MB` | `SessionStart` warns when the scratch root exceeds this size (default 1000) |

## Azure DevOps capability workers (optional)

Active only when `ADO_CAPABILITY_MODE` ≠ `off`:

| Key | Purpose |
|---|---|
| `ADO_CAPABILITY_MODE` | `off` / `optional` / `required` |
| `ADO_PROJECT` | Default ADO project |
| `ADO_WIKI_IDENTIFIER` | Default **project-wiki** id (general/project-wide docs) |
| `ADO_CODE_WIKI_PATH` | In-repo path for **code-wiki** docs (default `docs/wiki`) |
| `ADO_REPOSITORY_ID` / `ADO_REPOSITORY_NAME` | Linking helpers |
| `ADO_DEFAULT_AREA_PATH` / `_ITERATION_PATH` / `_TEAM` | Work-item routing defaults |
| `ADO_DEFAULT_TARGET_BRANCH` | PR target (default `dev`) |
| `ADO_PR_AUTOCOMPLETE_BRANCHES` / `ADO_PR_HUMAN_ONLY_BRANCHES` | Branch-scoped PR completion policy |
| `ADO_PR_MERGE_STRATEGY` | Merge strategy for autocompleted PRs (default `noFastForward`, so `git branch -d agent/*` still recognizes the branch as merged) |
| `ADO_PR_DEFAULT_REVIEWERS` | Optional default PR reviewers |
| `ADO_GATE_BRANCHES` | Branches protected by the PR build-validation gate |

The wiki routing split (`ADO_WIKI_IDENTIFIER` for project-wide vs
`ADO_CODE_WIKI_PATH` for repo-specific) is described on the
[Deployment](12-deployment.md) page and enforced by the `ado-wiki` skill.

## See also

- [Hooks & Autonomy](11-hooks-and-autonomy.md) · [Deployment](12-deployment.md) · [Agent Team](10-agents.md)
