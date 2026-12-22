# AF Deploy MCP Server — Proof of Concept

A Model Context Protocol (MCP) server that exposes the AF framework deploy as
MCP tools, so an agent can inspect, preview **and apply** a rollout **without
cloning the AF repository next to the target project**.

> PoC for the design in
> [`../ideas/mcp-deploy-server.md`](../ideas/mcp-deploy-server.md).
> **Phase 0** (read-only status/dry-run), **Phase 1** (guarded write path) and
> **Phase 2** (`[vscode]` file coverage) are implemented. Write tools require
> `confirm=true` (a production server would use MCP *elicitation*); all writes
> stay under the target `.github/` or `.vscode/`, back up before overwrite, and
> never touch CONFLICT / PROTECT / PRESERVE files or a `[customizable]` file the
> project changed.

> **Status: experimental — runs in parallel to `deploy.ps1` / `deploy.sh` for
> now, not yet a replacement.** The scripts remain the supported, CI-integrated
> path while this path matures; the server is opt-in and does not deprecate them.
>
> The MCP path is *designed to eventually supersede* the script-based deploy: it
> delivers the full payload by writing the `.github/` / `.vscode/` files to disk,
> exactly like the scripts, so the AF repo need not sit next to the target.
> What MCP does **not** change: VS Code still consumes agents / instructions /
> prompts / skills as files on disk — MCP *delivers* those files, it does not turn
> them into MCP-native primitives (and it need not). Remaining blockers before it
> can retire the scripts: cross-platform hardening (Windows has no MCP filesystem
> sandbox), packaged payload distribution, and the fact that a *remote-hosted*
> server still needs a local component to write to disk (run stdio locally, pull
> the payload from a bundled/remote source).

## What it does

| Primitive | Name | Purpose |
|---|---|---|
| Tool (R) | `status(workspace_root)` | Bundled framework version vs. the version deployed in the target repo. |
| Tool (R) | `dry_run(workspace_root)` | Classify every deployable file (3-way), read-only. |
| Tool (R) | `conflict_diff(workspace_root, path)` | Unified diff between a deployed file and the resolved source. |
| Tool (W) | `apply(workspace_root, confirm)` | Apply CREATE/UPDATE files and clean 3-way MERGEs; back up first; skip conflicts/customizable. |
| Tool (W) | `write_resolved(workspace_root, path, content, confirm)` | Write an agent-merged file (conflict resolution). |
| Tool (W) | `update_hashes(workspace_root, confirm)` | Re-baseline `.af-hashes` after resolving conflicts. |
| Tool (R) | `list_orphans(workspace_root)` | List baselined framework files a rename/manifest change left behind, read-only. |
| Tool (W) | `prune_orphans(workspace_root, confirm)` | Back up + delete orphaned framework files; drop them from `.af-hashes`. |
| Tool (W) | `prune_backups(workspace_root, days, confirm)` | Remove stale `.af-backup-*` dirs. |
| Resource | `af://source/{path}` | Read a bundled source file, e.g. `af://source/agents/planner.agent.md`. |
| Prompt | `deploy(workspace_root)` | Lifecycle-aware slash-command workflow: status → dry-run → guarded apply → **branch on first-time vs. redeploy** (first-time: `/af-onboard-project` + initial `/af-curate-skills`; redeploy: curated-skill `--reapply`) → conflict resolution. |
| Prompt | `resolve_conflicts(workspace_root)` | Slash-command workflow: diff → merge → write → re-baseline for CONFLICT files. |

Write tools (**W**) do nothing unless `confirm=true`; otherwise they return a
preview. Classification and hashing (SHA-256 uppercase; agent **model-tier
resolution**) mirror `deploy.ps1`, so `dry_run`/`apply` agree with it.

The two **prompts** surface as `/mcp.af.deploy` and
`/mcp.af.resolve_conflicts` slash commands. They inject a step-by-step
instruction that drives the tools in the right order and pauses for a human
confirmation before any write — this is the “agent handles the non-programmatic
aspects” entry point (tier choice, conflict merges, skill activation).

## Run it

```bash
pip install -e ".[dev]"        # or: uv pip install -e ".[dev]"
af-deploy-mcp                # stdio server
```

The framework **payload** is resolved in this order:

1. `AF_SOURCE_ROOT` env var, if set (dev / tests / explicit override);
2. a hash-pinned **remote payload** (`AF_PAYLOAD_URL` + `AF_PAYLOAD_SHA256`) —
   governance mode, see below;
3. a `payload/` directory **bundled inside the installed wheel** (see
   `force-include` in `pyproject.toml`) — this is what lets an installed server
   run **without an AF clone** next to the target project;
4. the in-repo flavor directory, when running from a source checkout (dev mode).

### Freshness (important)

The payload's freshness depends on **how the server is installed**:

- **Editable install** (`pip install -e`, dev) → resolves the **live** flavor
  directory, so it is always current.
- **Wheel install** (`uv tool install af-deploy-mcp`, packaged) → uses the
  payload **bundled at build time** — it is only as fresh as the wheel. The
  wheel **version equals the AF payload version** (sourced from `../VERSION`),
  so `af-deploy-mcp@1.19.27` bundles AF payload `1.19.27`. **Rebuild + reinstall
  (`uv tool upgrade`) on every AF release** to refresh the payload; `af_status`
  reports the bundled `source_version` so staleness is visible.
- **Remote payload** (`AF_PAYLOAD_URL`, below) → fetched fresh (hash-pinned) on
  each run, independent of the installed wheel.

### Governance mode (remote payload)

An operator can pin every install to a centrally published payload without a
hosted compute server (no project data leaves the machine — the fetch is a
one-way, outbound download of the framework payload only):

| Env var | Meaning |
|---|---|
| `AF_PAYLOAD_URL` | `https://` (or `file://`) URL of a `.zip` / `.tar.gz` payload archive |
| `AF_PAYLOAD_SHA256` | expected SHA-256 (hex) of the archive — **mandatory** (unpinned URL is refused) |
| `AF_PAYLOAD_CACHE` | optional cache dir (default `~/.cache/af-deploy-mcp`) |

The archive is verified **before** extraction, extraction is path-traversal-safe
(zip-slip / tar-escape / links refused), and results are cached by hash so
integrity is inherent and re-fetch is skipped. Only `https`/`file` schemes are
allowed (no plain `http`).

Build a self-contained wheel (payload bundled, nothing extra committed to git):

```bash
python -m build --wheel        # produces dist/af_deploy_mcp-*.whl
```

## Use in VS Code (`.vscode/mcp.json`)

```jsonc
{
  "servers": {
    "af": {
      "type": "stdio",
      "command": "af-deploy-mcp",
      // Windows note: MCP filesystem sandboxing is macOS/Linux only. On macOS/Linux
      // you can add "sandboxEnabled": true with a workspace-scoped allowWrite.
    }
  }
}
```

No AF clone is required — VS Code launches the packaged server locally (stdio)
and the payload is read from the bundled wheel. For a zero-install run straight
from a published/registry build, point `command`/`args` at a runner, e.g.:

```jsonc
{ "servers": { "af": { "type": "stdio", "command": "uvx", "args": ["af-deploy-mcp"] } } }
```

(`uvx` / `pipx run` fetch and run the package on demand — the same local-process
model as other VS Code MCP servers; “remote” only ever refers to *where the
package/payload is published*, never to where files are written.)

Then in chat: *"Use status for `${workspaceFolder}`"* and *"Run dry_run for
`${workspaceFolder}` and summarize the conflicts."* The agent passes the
workspace path; the server only reads.

## Test

```bash
pytest            # unit tests for the read-only deploy logic (no MCP needed)
```

## Command server (`af-command-mcp`, #60)

A second stdio server from the same wheel. It runs project scripts with
agent-supplied arguments, so agents need neither `createAndRunTask` nor a new
`tasks.json` entry per argument set. Register it under the key `af-command`,
because the agent files grant `af-command/run_script` and `af-command/list_scripts`:

```jsonc
{ "servers": { "af-command": { "type": "stdio", "command": "af-command-mcp" } } }
```

- **Where scripts may live:** `AF_SCRIPT_DIRS` (default `.github/scripts/agent`,
  `dir:mode` per folder) plus `AF_TASK_SCRIPT_DIRS` in mode `reviewed`.
  `.py` runs with the project venv, `.ps1` with PowerShell, `.sh` with bash;
  arguments are an argv list, never a shell string.
- **Approval:** `AF_SCRIPT_APPROVAL` = `off | ask | ask-always | autonomous`.
  `ask` prompts once per script content through MCP elicitation and remembers
  the answer in a per-user store outside the workspace
  (`%LOCALAPPDATA%\af-command-mcp\trust`, XDG state elsewhere). Every mode but
  `reviewed` first runs the script text through the project's
  `block-dangerous` hook.
- **How the prompt travels (#612):** the approval uses resolver elicitation
  (`Resolve`/`Elicit`, protocol `2026-07-28`). The first `run_script` call
  returns an input request that names the script and its content hash. The
  client shows it and resumes the same call with the answer. The legacy
  server-to-client `elicitation/create` request is not used, because the
  Copilot transport has no back channel for it. On the resumed call the
  server re-checks script content, policy, mode and trust, and re-scans with
  the hook before anything runs. Failure modes:
  - a client without elicitation support gets an MCP error;
  - cancelling leaves the request unanswered and nothing runs;
  - declining returns `REFUSED`;
  - a script that changed between prompt and answer is asked about again,
    and nothing runs on the stale answer.
  Only an approval given in mode `ask` is remembered.
- **Walltime:** an upper bound, not a duration: the call returns when the
  script exits. Default: twice the slowest of the last five passing runs
  (floor 30 s), else the suite budget, else `AF_SCRIPT_WALLTIME_DEFAULT`;
  capped at `AF_SCRIPT_WALLTIME_MAX`. Past it the process tree is killed and
  the verdict is `TIMEOUT`.
- **Output:** the tail (60 lines, 6000 chars) in the result; the full log in
  `.github/logs/command-runs/`, one JSONL line per run in
  `.github/logs/command-runs.jsonl`.
- **VS Code confirmation:** `run_script` executes code, so it carries no
  `readOnlyHint`; answer the confirmation with "always allow" for the tool.

## Scope & safety (PoC)

- **Guarded writes.** Write tools require `confirm=true`; all writes stay under
  the target `.github/` (or `.vscode/`); existing files are backed up before
  overwrite; CONFLICT / PROTECT / PRESERVE files and `[customizable]` files the
  project changed are never
  written by `apply`. The terminal `block-dangerous` hook does **not** see MCP
  tool calls, so these guards *are* the safety boundary (see the spec).
- **3-way merge (#105).** A non-customizable file both sides changed is merged
  with `git merge-file` against the content stored in `.github/.af-baseline/`
  (gitignored, one object per recorded hash, verified before use). A clean merge
  is `MERGE` and is applied with a backup. Overlap, a missing or tampered object,
  a binary file, or no `git` on `PATH` keep it `CONFLICT`. `deploy.ps1` /
  `deploy.sh` do not merge yet and report such files as `CONFLICT`.
- **Full payload.** Both the `.github/` tree and manifest `[vscode]` files
  (deployed to `.vscode/`) are covered.
- **Payload parity.** Tier resolution and hashing match `deploy.ps1`; keys are
  normalized to forward slashes so a baseline written by `.ps1` or `.sh`
  compares consistently.
- The full trust/security model (and the Windows no-sandbox caveat) is in the
  [specification](../ideas/mcp-deploy-server.md).
