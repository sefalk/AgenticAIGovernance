# Copilot Agent Team Framework

See [`VERSION`](VERSION) for the current release · [Changelog](CHANGELOG.md) · [Troubleshooting](.github/TROUBLESHOOTING.md) · [Interactive Map](agent-framework-map.v2.html)

> Drop `.github/` into any Python project to get an **autonomous**, multi-agent
> TDD workflow with quality gates, traceability, and deterministic enforcement hooks.

## Why Use This

You describe a task. The framework runs the full pipeline — planning, failing
tests, implementation, refactoring, code review, documentation — autonomously.
Critics review every output; hooks enforce quality gates with real code, not
suggestions. You stay in control through mandatory escalation points.

- **15 specialised agents** (1 coordinator + 10 core workers + 4 optional ADO workers) with isolated contexts
- **Test-Driven Development** enforced as separate Red → Green → Refactor phases
- **Deterministic hooks** run pytest, scan for secrets, block destructive commands
- **Maker-Checker pattern** — every agent's output is reviewed by a critic
- **Escalation, not surprise** — the coordinator asks you when it needs domain input

## Release lines

VS Code 1.146 deprecated the **Local** agent harness; it is removed in February 2027.

| Line | Branch | Harness | Status |
|---|---|---|---|
| **1.28.x** | `release/local-1.28` | Local | Hotfixes only. 1.28.6 is the final feature release. Start sessions with Session Target = **Local**. |
| **2.x** | `dev` → `main` | Copilot | Migration in progress ([#528](https://github.com/sefalk/AgenticAIGovernance/issues/528)). |

The deployed line is in `.github/.af-version`. Under the Copilot harness a 1.28.x
payload loads, but parts of it do not work there: subagent receipts and the
session-log based reports among them ([#447](https://github.com/sefalk/AgenticAIGovernance/issues/447)).

## Prerequisites

### Inactive Copilot scoped-hook probe (AF #541)

The Windows-only measurement template
[`copilot-scoped-probe.json.template`](.github/hooks/copilot-scoped-probe.json.template)
is **inactive**. Do not rename it in a production project. It uses native
`exec`/`args`, with Python on PATH, and requires a fresh Copilot chat after
activation in the disposable probe.

[`copilot-scoped-probe.py`](.github/hooks/scripts/copilot-scoped-probe.py)
records routing metadata only. The fixed slice selects coordinator pre/post,
and stop routes for coordinator, implementer, test-writer, refactorer,
documenter and compliance-checker. It never runs those gates. Other roles,
missing main-agent roles and unmapped events are recorded without a route.
`agentStop` never selects a role stop; only `subagentStop` does. Direct-agent
frontmatter and existing universal registrations remain unchanged.

Each hook prints one `{}`. Invalid/conflicting identity fields produce an
explicit stderr diagnostic and an `error` audit row, without blocking policy
decisions. An audit-write failure exits nonzero; this is an infrastructure
failure, not evidence that a policy gate works.

Run the regression with
`.github\scripts\run-all-tests.ps1 -Filter copilot-scoped-probe -FailOnSkip`.
For a **live** native-source check, use
`.github\scripts\test-copilot-scoped-probe.ps1 -LogPath <routing-log> -SessionIds <root-id>,<child-ids>`.
Pass root **and** child IDs: child hook `sessionId` may equal `agentId`.
This separate, owner-approved routing check does not claim coverage from
`test-hooks-integration.ps1`'s lifecycle report. Preserve the probe
registration hashes before activation and restore them afterwards.

### Copilot hook lifecycle attestation

After a fresh Copilot session in the deployed project, run:

```powershell
.\.github\scripts\test-hooks-integration.ps1 -Workspace <project-path> -SessionId <copilot-session-id>
```

The reader streams `~/.copilot/session-state/<id>/events.jsonl` and verifies
the recorded workspace, pairs hook invocation ids and reports per-event
counts, failures and elapsed durations. It requires sessionStart, preToolUse
and postToolUse observations. With no id, exactly one workspace-matching
session must exist; file modification times never choose a session.
Use `-SessionStateRoot` for an explicitly exported session-state directory.

Exit 0 means complete observed lifecycle without hook failures; exit 1 means
an observed hook failure; exit 2 means missing, ambiguous, malformed or
incomplete evidence. Retain the JSON report and session id with the
`local-check: test-hooks-integration.ps1` attestation. Reports omit raw
inputs, prompts, tool arguments and personal paths.

**Limits:** lifecycle events expose neither individual script identities nor
hook stdout/verdicts or timeout-specific metadata. These are reported as
`not_observable`, not as passed checks. The old Local output-channel reader
exists only on `release/local-1.28`. Automatic CLI CI attestation and its
repository-seat / supplied-PAT / no-licence cases remain separate work under
#553; no automatic licensed run is enabled by this reader.

### Runtime prerequisites

- VS Code with GitHub Copilot extension (agent mode enabled)
- Credentials: the harness sign-in runs the agents; a fine-grained PAT in
  `AF_GH_TOKEN` and/or Git Credential Manager reach extra repositories. See
  [docs/IDENTITIES.md](docs/IDENTITIES.md) (#563).
- **Python 3.10+, required by the hooks.** Gate logic lives in Python cores
  behind thin `.ps1`/`.sh` wrappers (#287): secret scan, quality and lint
  gates, plan and context-budget checks, the work-item owner gate and the
  commit guards. Without a working interpreter the framework degrades
  rather than blocks (#331), and says so:
  - PreToolUse gates refuse the calls they guard (#251)
  - the other Python-backed hooks run without their check
  - SessionStart names both groups once per session (#342)
  - the git pre-commit commits unchecked and lists every guard it skipped (#168)
- `pytest` and `hypothesis` (for property-based tests)
- `ruff` (required for refactorer linting hard gate)
- Optional: `radon` (complexity), `mutmut` (mutation testing)
- Optional: cost tracking — see below
- A missing `.venv` is created by the runners themselves
  (`bootstrap-python-env`, task `env: bootstrap python`); configurable via
  `.github/af-env.conf` (`PY_ENV_BOOTSTRAP=always|ask|off`, default `always`)

### Cost tracking (optional)

Every workflow log carries a `cost:` block with the tokens and premium requests
a workflow consumed. It is filled from VS Code's agent debug log, which is off
by default. Enable it in VS Code settings:

```jsonc
"github.copilot.chat.agentDebugLog.fileLogging.enabled": true
```

**What you gain:** per-workflow token and premium-request figures, the
retry-economy analysis (`analyze-retry-economy.py`), and the usage baseline
that makes "did this change get cheaper?" an answerable question.

**While it is off:** nothing breaks. Every workflow log simply records
`cost: available: false`, and no framework check, hook, or suite fails because
of it — the framework never gates on this setting.

**The honest caveat:** the setting is experiment-flagged and vendor-controlled.
Microsoft may rename or withdraw it without notice, at which point cost
collection degrades back to `available: false`.

To see the current state at any time, run
`.github/scripts/check-cost-source.ps1` (or `check-cost-source.sh`). The deploy
script reports it too, so a re-deploy tells you whether the source went dark.

## Quick Setup

1. **Place** the `_agent-framework/` directory in your project root
   (or clone it as a subdirectory).
2. **Run `/af-setup-project`** in Copilot Chat — this runs the full pipeline
   (deploy → onboard → curate skills) in one step. Review the combined
   summary and confirm once.
3. **Start using** — open Copilot Chat and type `@coordinator <your task>`,
   or use `/af-tdd-feature`, `/af-quick-fix`, or `/af-review-code` slash commands.

<details>
<summary><strong>Manual setup</strong> (step-by-step alternative)</summary>

If you prefer running each phase separately:

1. **Deploy:** Run the deploy script:
   ```powershell
   # Windows — preview first, then deploy
   .\_agent-framework\deploy.ps1 -DryRun
   .\_agent-framework\deploy.ps1
   ```
   ```bash
   # macOS / Linux
   ./_agent-framework/deploy.sh --dry-run
   ./_agent-framework/deploy.sh
   ```
2. **Onboard:** Run `/af-onboard-project` in Copilot Chat — analyses your
   codebase and auto-fills configuration.
3. **Curate skills:** Run `/af-curate-skills` — matches skills to your tech
   stack and activates/deactivates them.

</details>

### Updating the AF

Re-run the deploy script after pulling AF updates. Customizable files
(`copilot-instructions.md`, `architecture.instructions.md`) are protected once
you change them — they won't be overwritten unless you use `-Force` / `--force`.
One you never changed takes the framework update like any other file.

Use `-Diff` / `--diff` to compare source vs deployed before updating:
```powershell
.\_agent-framework\deploy.ps1 -Diff
```

### Recommended Deployment Policy

Use two deployment modes to balance speed and safety:

1. **Developer iteration (fast, non-blocking checks)**
  ```powershell
  .\_agent-framework\deploy.ps1 -Preflight -PreflightMode quick
  ```
  ```bash
  ./_agent-framework/deploy.sh --preflight --preflight-mode quick
  ```

2. **Release handoff (hard gate, blocks on failed checks)**
  ```powershell
  .\_agent-framework\deploy.ps1 -RequirePreflight -PreflightMode full
  ```
  ```bash
  ./_agent-framework/deploy.sh --require-preflight --preflight-mode full
  ```

**Backup retention:**
- Deploy now auto-prunes stale `.af-backup-*` folders older than 14 days.
- Team default can be set in `.github/af-env.conf` via `BACKUP_PRUNE_DAYS=<N>`.
- Override via `-BackupPruneDays <N>` / `--backup-prune-days <N>`.
- Set `0` to disable pruning.

**Git worktree configuration:**
- Agent workflows run in isolated **git worktrees** to enable parallel agent work.
- Disable via `WORKTREE_ENABLED=false` in `.github/af-env.conf` (useful for CI/CD or single-threaded environments).
- Worktree paths default to auto-computed project-scoped folder:
  ```
  WORKTREE_DIR=../{git_repo_folder_name}_worktrees
  ```
  Example: `MP Field Data Analysis CT` → `../MP Field Data Analysis CT_worktrees`
- Override `WORKTREE_DIR` explicitly if needed (sibling paths, absolute paths, or inside-repo `.worktrees/`).
- Configure Python mode via `WORKTREE_VENV_MODE=shared|isolated`:
  - `shared` (default): worktree uses parent repo `.venv` via explicit interpreter path.
  - `isolated`: worktree creates its own `.venv` (use for dependency-changing tasks).
- **VS Code integration:** Worktree folder is automatically added to your `.code-workspace` file,
  making it visible in Explorer as a separate workspace root. Workspace is cleaned up on worktree removal.
- **Interpreter prompt avoidance:** worktree bootstrap writes `python.defaultInterpreterPath`
  into worktree settings, so VS Code should not repeatedly ask to select/create an interpreter.

**Preflight profiles:**
- `quick`: hook integration tests, skills validation, tool audit, notebook git-filter alignment (`NOTEBOOKS_ENABLED=true` projects)
- `full`: quick + worktree integration tests

<details>
<summary>Manual file copy (if you prefer not to use any script or prompt)</summary>

1. **Copy AF-owned directories** from `_agent-framework/.github/` into your
   project's `.github/`. AF owns: `agents/`, `hooks/`, `instructions/`,
   `prompts/`, `skills/`, `templates/`, `logs/`, `retros/`, plus
   `MANIFEST.md`, `GOVERNANCE.md`, `TROUBLESHOOTING.md`, and
   `copilot-instructions.md`. See `.github/.af-manifest` for the full list.
   **Do NOT overwrite** existing non-AF files.
2. **Copy** `.vscode/toolsets.jsonc` into your `.vscode/` folder.
3. **Run `/af-onboard-project`** to auto-fill configuration, then
   `/af-curate-skills` to match skills to your tech stack.

</details>

## Your First Week

> Don't try to use the full pipeline from day one. Start small.

| Week | What to Do |
|---|---|
| **1** | Use `@coordinator` for small tasks — try `/af-quick-fix` or `/af-trivial-fix` |
| **2** | Run a feature with `/af-tdd-feature`. Watch the subagent calls in the chat |
| **3** | Customise `copilot-instructions.md` and `architecture.instructions.md` for your project |
| **4** | Review workflow logs in `.github/logs/` and retro snippets in `.github/retros/auto/` |

## How It Works

### The Coordinator Pattern

The **coordinator** is the only agent you interact with. It receives your task
and autonomously runs the full workflow by invoking workers as **subagents**:

```
You → @coordinator
        ├─→ researcher (subagent)          → returns research brief (conditional)
        ├─→ compliance-checker (subagent)   → returns pre-flight status
        ├─→ planner (subagent)              → returns plan
        ├─→ test-writer (subagent)          → returns failing tests
        ├─→ test-critic (subagent)          → returns APPROVED/REJECTED
        ├─→ implementer (subagent)          → returns passing code
        ├─→ refactorer (subagent)           → returns cleaned code
        ├─→ code-critic (subagent)          → returns APPROVED/REJECTED
        ├─→ documenter (subagent)           → returns workflow log
        ├─→ ado-work-item-manager (optional)→ provider sync for work items
        ├─→ ado-wiki-manager (optional)      → provider sync for wiki updates
        ├─→ ado-pr-manager (optional)        → request-based integration (PR)
        └─→ compliance-checker (subagent)   → returns post-flight status
```

Each subagent runs in its **own isolated context window** — it receives only
the task prompt, does its work, and returns a summary. The coordinator manages
the flow, handles retries, and escalates to you when needed.

### What Happens Under the Hood

0. The **researcher** fetches external docs (conditional — only for external APIs/libs)
0b. The **compliance-checker** runs pre-flight checks (branch, plan dir)
1. The coordinator invokes the **planner** subagent to decompose your task
2. The **test-writer** creates failing tests (Red phase)
3. The **test-critic** reviews test quality → APPROVED or REJECTED (retry)
4. The **implementer** makes tests pass (Green phase)
5. The **refactorer** cleans up without changing behaviour
6. The **code-critic** reviews everything → APPROVED or REJECTED (retry)
7. The **documenter** writes the workflow log
7b. The **compliance-checker** runs post-flight checks (plan, log, retro)

**Rejections** trigger automatic retries (up to 2). After a 3rd rejection,
the **arbiter** mediates or the workflow escalates to you.

### Workflow Modes

The coordinator picks the right workflow for the task:

| Task Type | Workflow | Agents Used | Slash Command |
|---|---|---|---|
| New feature | Full TDD | All 10 workers | `/af-tdd-feature` |
| Small bug fix | Quick Fix | planner → implementer → code-critic → documenter | `/af-quick-fix` |
| Mechanical fix | Trivial Fix | implementer → code-critic → documenter | `/af-trivial-fix` |
| Code review | Review Only | code-critic | `/af-review-code` |
| Planning | Plan Only | planner | — |

<details>
<summary><strong>Model Selection</strong> (click to expand)</summary>

Agents are deployed with a **model tier**, configured once in
`.github/af-env.conf` and resolved into each agent file at deploy time:

| Tier key | Agents |
|---|---|
| `AF_MODEL_TIER_PREMIUM` | arbiter, code-critic (deep reasoning) |
| `AF_MODEL_TIER_BALANCED` | planner, implementer, test-critic |
| `AF_MODEL_TIER_EFFICIENT` | test-writer, refactorer, documenter, researcher, compliance-checker, `ado-*` workers |

- The **coordinator stays unpinned** — it inherits whatever you pick in the
  Copilot Chat model selector.
- Entries are Copilot **runtime model IDs** — the catalogue `id`, e.g.
  `claude-sonnet-5.5`. Comma-separated entries become a YAML list in
  **fallback order**: the host skips an entry it cannot resolve, silently, and
  uses the next — so a model line-up change does not break the deployment, and
  deploy runs a catalogue check (#421) so the silent skip does not go unseen.
- Overrides in the older display-name format (`Claude Sonnet 5.5 (copilot)`)
  are still accepted; the catalogue check prints a HINT naming the runtime ID.
  Deploy never rewrites your `af-env.conf`.
- The coordinator may override a subagent's model per call by complexity tier
  — see `.github/skills/tdd-orchestration/SKILL.md` § 3a.
- Leave a tier **blank** to use the framework default: `AF_MODEL_DEFAULT_*`
  in the framework's own `af-env.conf`, the line-up's only home. Every deploy
  path reads it from the payload being deployed, so a re-deploy always brings
  the current line-up.
- Re-deploy after editing the tiers to propagate them into the agent files.
- Each tier also sets the subagent's **reasoning effort** (#557):
  `AF_EFFORT_TIER_*` (blank = framework default PREMIUM `high`, BALANCED
  `medium`, EFFICIENT `low`; `inherit` = no line, the subagent runs at the
  calling chat's effort). An agent's own `reasoning-effort:` wins.
- Every deploy checks the tier models against Copilot's model catalogue
  (`.github/scripts/check-model-tiers.py`) and prints a `WARN` per unknown
  model. VS Code itself only greys such an entry out. The catalogue is the
  `models.json` Copilot Chat writes into its debug-log directory (needs
  `github.copilot.chat.agentDebugLog.fileLogging.enabled`). It is a snapshot,
  so its age is printed too; without it the check says "not checked".

**History:** v1.18.6 removed the hardcoded per-agent model lists in favour of
pure user selection; tiers were reintroduced as *deploy-resolved configuration*
so critics can be run on stronger models than mechanical workers without
hardcoding anything in the agent files.

</details>

## When You're Involved

The coordinator runs autonomously but **escalates** to you for:

- 3rd rejection by any critic (after 2 retries)
- Ambiguous requirements needing domain expertise
- Large plans (6+ subtasks) requiring approval
- New architectural elements (ports, adapters)
- Destructive or security-sensitive actions

Everything else is fully autonomous.

<details>
<summary><strong>File Map</strong> (click to expand)</summary>

```
deploy.ps1                                 # AF deploy script (Windows)
deploy.sh                                  # AF deploy script (macOS/Linux)
VERSION                                    # Semver version of the framework
CHANGELOG.md                               # Release history (Keep a Changelog format)
.github/
├── copilot-instructions.md                # Global project instructions (customise!)
├── MANIFEST.md                            # Governing principles for the agent team
├── GOVERNANCE.md                          # Governance model and AI provenance rules
├── TROUBLESHOOTING.md                     # Common issues and diagnostic steps
├── .af-manifest                           # AF-owned file registry (controls deploy)
├── agents/                                # 15 agent definitions (includes optional ADO workers)
│   ├── coordinator.agent.md               # 🎯 Main entry point (user-facing)
│   ├── planner.agent.md                   # Worker: task decomposer
│   ├── test-writer.agent.md               # Worker: failing tests (Red phase)
│   ├── test-critic.agent.md               # Worker: test quality review
│   ├── implementer.agent.md               # Worker: passing code (Green phase)
│   ├── refactorer.agent.md                # Worker: code cleanup (Refactor phase)
│   ├── code-critic.agent.md               # Worker: architecture + metrics review
│   ├── arbiter.agent.md                   # Worker: dispute resolution
│   ├── documenter.agent.md                # Worker: workflow logging
│   ├── researcher.agent.md                # Worker: external research & domain expertise
│   ├── compliance-checker.agent.md        # Worker: workflow compliance watchdog (bookends)
│   ├── ado-work-item-manager.agent.md     # Optional worker: Azure DevOps work item lifecycle
│   ├── ado-wiki-manager.agent.md          # Optional worker: Azure DevOps wiki lifecycle
│   └── ado-pr-manager.agent.md            # Optional worker: Azure DevOps pull request integration
├── hooks/                                 # Agent hooks (deterministic enforcement)
│   ├── README.md                          # Hook documentation and templates
│   ├── agent-hooks.json                   # Active hooks: 5 total hook commands
│   ├── quality-gates.json.template        # Reference: example hook patterns
│   └── scripts/                           # Hook implementation scripts
│       ├── session-context.ps1            # SessionStart: inject git/env context (Windows)
│       ├── session-context.sh             # SessionStart: inject git/env context (Unix)
│       ├── block-dangerous.ps1            # PreToolUse: catch destructive commands (Windows)
│       ├── block-dangerous.sh             # PreToolUse: catch destructive commands (Unix)
│       ├── scan-secrets.ps1               # PostToolUse: detect hardcoded secrets (Windows)
│       ├── scan-secrets.sh                # PostToolUse: detect hardcoded secrets (Unix)
│       ├── stop-tests.ps1                 # Stop: run test suite gate (Windows)
│       ├── stop-tests.sh                  # Stop: run test suite gate (Unix)
│       ├── implementer-stop.ps1           # SubagentStop: Green phase gate (Windows)
│       ├── implementer-stop.sh            # SubagentStop: Green phase gate (Unix)
│       ├── test-writer-stop.ps1           # SubagentStop: Red phase gate (Windows)
│       ├── test-writer-stop.sh            # SubagentStop: Red phase gate (Unix)
│       ├── test-writer-pretooluse.ps1     # PreToolUse: block production code edits (Windows)
│       ├── test-writer-pretooluse.sh      # PreToolUse: block production code edits (Unix)
│       ├── refactorer-stop.ps1            # SubagentStop: Refactor phase gate (Windows)
│       ├── refactorer-stop.sh             # SubagentStop: Refactor phase gate (Unix)
│       ├── refactorer-pretooluse.ps1      # PreToolUse: block file creation (Windows)
│       ├── refactorer-pretooluse.sh       # PreToolUse: block file creation (Unix)
│       ├── documenter-stop.ps1            # SubagentStop: artifact existence gate (Windows)
│       └── documenter-stop.sh             # SubagentStop: artifact existence gate (Unix)
├── instructions/                          # Auto-applied instruction files
│   ├── architecture.instructions.md       # Architecture map (customise!)
│   ├── copilot-authoring.instructions.md  # Rules for authoring copilot files
│   ├── git-workflow.instructions.md       # Core git rules (depth: git-workflow skill)
│   ├── provenance.instructions.md         # AI traceability markers
│   ├── quality-gates.instructions.md      # Gate taxonomy, tiers, exit protocol
│   └── testing.instructions.md            # TDD and test conventions
├── templates/                             # Structured document templates
│   ├── PLAN.md                            # Plan template (persisted as {type}-{date}-{slug}.md in docs/plans/)
│   ├── INVESTIGATION.md                   # Quick Fix investigation template
│   └── WIP.md                             # WIP checkpoint template (docs/plans/WIP.md)
├── skills/                                # On-demand skill references (38 skills)
│   ├── metrics/SKILL.md                   # Coverage, complexity, mutation testing
│   ├── property-testing/SKILL.md          # Hypothesis property-based testing
│   ├── INDEX.md                           # Auto-generated skill index with agent matrix
│   └── ... (35 more)                      # See skills/ directory for full list
├── prompts/                               # Reusable slash commands
│   ├── setup-project.prompt.md            # /af-setup-project → deploy + onboard + curate (all-in-one)
│   ├── onboard-project.prompt.md          # /af-onboard-project → auto-fill config
│   ├── curate-skills.prompt.md            # /af-curate-skills → match skills to tech stack
│   ├── find-skill.prompt.md               # /af-find-skill → search skill library by topic
│   ├── audit-config.prompt.md             # /af-audit-config → detect config drift
│   ├── validate-framework.prompt.md       # /af-validate-framework → AF integrity scan
│   ├── simulate.prompt.md                 # /af-simulate → dry-run workflow prediction
│   ├── draft-pr-description.prompt.md     # /af-draft-pr-description → PR text from artifacts
│   ├── retro-summary.prompt.md            # /af-retro-summary → pull recent workflow lessons
│   ├── resume.prompt.md                   # /af-resume → discover paused workflows
│   ├── tdd-feature.prompt.md              # /af-tdd-feature → full TDD pipeline
│   ├── quick-fix.prompt.md                # /af-quick-fix → implement + review
│   ├── trivial-fix.prompt.md              # /af-trivial-fix → mechanical fix
│   ├── review-code.prompt.md              # /af-review-code → code review only
│   ├── smoke-test.prompt.md               # /af-smoke-test → verify framework health
│   └── workflow-summary.prompt.md         # /af-workflow-summary → log summary
├── logs/                                  # Workflow handoff logs (local only)
│   ├── .gitignore                          # ships the rule — keeps logs out of git
│   └── README.md
└── retros/                                # Retrospective documents
    ├── auto/.gitignore                     # agent-generated snippets stay local
    └── README.md
```

</details>

<details>
<summary><strong>Tool Configuration</strong> (click to expand)</summary>

Agents list their permitted tools individually in their `tools:` YAML
frontmatter using the `namespace/tool` format:

```yaml
tools:
  - search/codebase
  - search/textSearch
  - read/readFile
  - edit/editFiles
  - execute/runInTerminal
  - pylance-mcp-server/pylanceFileSyntaxErrors
```

Each agent has a minimal, explicitly scoped tool list. Read-only agents
(planner, critics, compliance-checker) have no edit or execute tools.

VS Code also supports **named tool sets** defined in `.vscode/tool-sets.jsonc`.
The project defines shared sets (`reader`, `dev`, `python-analysis`, etc.)
that can be referenced by name instead of listing tools individually.

</details>

## Agent Hooks (Deterministic Enforcement)

Hooks execute **your code** at lifecycle points — deterministic, not AI-guided.
Unlike instructions ("please run the formatter"), hooks guarantee execution.

### Ready-to-Use Hooks (active in `agent-hooks.json`)

| Hook | Event | What It Does |
|---|---|---|
| **Session Context** | `SessionStart` | Injects git branch, last commit, Python version into every session |
| **Safety Gate** | `PreToolUse` | Prompts for confirmation on `rm -rf`, `DROP TABLE`, `--force`, etc. |
| **Secret Scan** | `PostToolUse` | Scans edited files for hardcoded secrets (gitleaks or regex fallback) |
| **Test Gate** | `Stop` | Runs `pytest tests/ -q --tb=line` before session ends |

All five hooks work out of the box — no configuration needed.
`quality-gates.json.template` is kept as a reference for additional hook patterns.

### Agent-Scoped Hooks (in agent YAML frontmatter)

In addition to global hooks, individual agents have **scoped hooks** defined
in their `.agent.md` YAML frontmatter. These fire only when that agent is active:

| Hook | Agent | Event | What It Does |
|---|---|---|---|
| **Green Gate** | implementer | `SubagentStop` | Blocks if tests fail after implementation |
| **Red Gate** | test-writer | `SubagentStop` | Blocks if all tests pass (tests must FAIL) |
| **TDD Isolation** | test-writer | `PreToolUse` | Blocks edits to production code |
| **Refactor Gate** | refactorer | `SubagentStop` | Blocks if tests fail or new files created |
| **No New Files** | refactorer | `PreToolUse` | Blocks `createFile`/`createDirectory` |
| **Artifact Gate** | documenter | `SubagentStop` | Blocks if workflow log or retro is missing |

Requires `chat.useCustomAgentHooks: true` in `.vscode/settings.json`.

Frontmatter `Stop`/`SubagentStop` commands did not execute in the measured
VS Code Copilot task-subagent path (#586). The workspace registration
`.github/hooks/subagent-gate.json` is **active**. It invokes one Python
dispatcher, `subagent-gate.py`, which routes the four worker roles to their
existing `<role>-stop` gates:

| Gate | Agent | What It Does |
|---|---|---|
| **Green Gate** | implementer | Blocks if tests fail after implementation |
| **Red Gate** | test-writer | Blocks if all tests pass (tests must FAIL) |
| **Refactor Gate** | refactorer | Blocks if tests fail or new files created |
| **Artifact Gate** | documenter | Blocks if workflow log or retro is missing |

The compliance checker's **Citation Gate** (blocks a report citing `path:line`
it never read) runs only through its own registration,
`.github/hooks/compliance-checker.json`; each role has exactly one native owner.
The dispatcher returns `{}` for every other subagent, built-ins such as
`explore` and `general-purpose` included — the host sends matching
`agentName`/`agentType`, measured in 401 recorded `subagentStop` inputs.

The dispatcher normalizes snake/camel/Pascal identity fields, refuses conflicting
aliases and malformed input, and persists a per-session/child/stop-phase receipt.
Duplicate events replay the verdict without rerunning the gate; a duplicate
block never becomes an empty pass. It fails closed: invalid identity, a missing
gate, a gate error or a timeout blocks the first stop, and a second stop with
`stopHookActive` true escalates with an explicit unknown verdict instead of
looping. Worker payloads require a boolean `stop_hook_active`; absent phase
metadata is reported before creating a receipt. Nested and top-level block
reasons agree, including the complete-result restatement required by
replace-on-retry.

Worker frontmatter `SubagentStop` hooks are retained for the Local path; in the
measured VS Code Agent Host they did not run for task subagents. Removing them
is a separate Local-removal package. Copilot CLI execution and role-scoped
`PreToolUse` delivery to subagents remain unmeasured. Copilot transcript
readers and telemetry are a separate follow-up (#587).

Configure global hooks via `.github/hooks/*.json`.
See `hooks/README.md` for detailed format and templates.

## Slash Commands

Type `/` in chat to access workflow shortcuts:

### Workflow Entry Points (route to coordinator)

| Command | What It Does |
|---|---|
| `/af-tdd-feature` | Full TDD pipeline via coordinator |
| `/af-quick-fix` | Implement + review for small fixes |
| `/af-trivial-fix` | Mechanical fix (typo, rename, config) — no planning |
| `/af-review-code` | Code review only (no changes) |
| `/af-resume` | Find paused workflows and resume via coordinator |
| `/af-smoke-test` | Run canned task through full pipeline to verify framework health |

These pre-select a workflow and delegate to the coordinator. You can
also talk to `@coordinator` directly — it selects the right workflow
from your description.

### Post-Workflow Reporting (coordinator-assisted)

| Command | What It Does |
|---|---|
| `/af-workflow-summary` | Generate summary from workflow log |
| `/af-draft-pr-description` | Generate PR text from PLAN.md + log |

### Standalone Utilities (no coordinator needed)

| Command | What It Does |
|---|---|
| `/af-setup-project` | **Full setup** — deploy + onboard + curate skills in one step |
| `/af-onboard-project` | Analyse project and auto-fill AF config (onboarding only) |
| `/af-curate-skills` | Match skills to tech stack, activate/deactivate |
| `/af-audit-config` | Detect drift between AF config and project |
| `/af-validate-framework` | Scan AF files for internal consistency |
| `/af-find-skill` | Search the skill library by topic |
| `/af-simulate` | Dry-run a task without executing |
| `/af-retro-summary` | Aggregate past workflow lessons |

Standalone utilities run independently — the coordinator doesn't invoke
them. Use them for framework maintenance and discovery.

## Using Workers Standalone (Optional)

Workers are hidden from the agents dropdown by default (`user-invocable: false`).
To use a worker directly (e.g., just the planner or just the code-critic),
edit its `.agent.md` file and change:

```yaml
user-invocable: true
```

Then you can invoke it directly: `@planner Analyse my module structure`.

To add handoff buttons for standalone workers, add a `handoffs:` section
to the worker's YAML frontmatter.

## Key Principles (Summary)

1. **Autonomous by Default** — Coordinator runs the full pipeline via subagents
2. **Test-Driven Development** — Red → Green → Refactor as separate subagent steps
3. **Maker-Checker** — Every output is reviewed by a critic subagent
4. **Retry with Feedback** — Critics reject → maker retries (up to 2×)
5. **Human-in-the-Loop** — Escalation at mandatory triggers, never blind
6. **Isolated Context** — Each subagent has a clean context window
7. **Deterministic Hooks** — Quality gates enforced by code, not instructions
8. **Model Optimisation** — Cheaper models for analysis, capable for editing
9. **Traceability** — Provenance markers + workflow logs + git conventions

## Lessons Baked In

This framework was refined through real usage. Key lessons:

- **Instructions without gates are suggestions.** The pre-delivery checklist
  in each agent is a hard gate, not a guideline.
- **Subagents get clean context.** Pass all needed information in the prompt —
  subagents don't inherit the coordinator's conversation history.
- **Urgency may override TDD — but tests must be backfilled.**
- **Build incrementally.** Use the coordinator for one task, fix friction, expand.
- **Domain expertise is the human's irreplaceable contribution.** Agents
  investigate and implement; the human confirms domain semantics.

---

**Resources:** [CHANGELOG](CHANGELOG.md) · [TROUBLESHOOTING](.github/TROUBLESHOOTING.md) · [MANIFEST](.github/MANIFEST.md) · [Interactive Map](agent-framework-map.v2.html)
