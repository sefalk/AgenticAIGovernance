"""AF command server -- run project scripts with agent-supplied arguments (#60).

A stdio MCP server, separate from the deploy server, so agent tool tables can
grant it on its own. Two tools:

* ``run_script``   -- run one script inside a configured script folder.
* ``list_scripts`` -- list the runnable scripts per folder (read-only).

Scripts run without a shell, with an argv list, under a walltime that is an
upper bound: the call returns as soon as the script exits. Approval follows
``AF_SCRIPT_APPROVAL`` / ``AF_SCRIPT_DIRS`` in ``.github/af-env.conf``; see
``command_trust``. Approval is requested through resolver elicitation
(``Resolve``/``Elicit``): the call returns an input request and resumes
with the answer, re-checking the script before it runs. A client without
elicitation support gets an MCP error.
"""

# copilot:generated | coordinator | 2026-12-18

from __future__ import annotations

import contextlib
import os
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path
from typing import Annotated

import anyio
import anyio.from_thread
import anyio.to_thread
from mcp.server.elicitation import (
    AcceptedElicitation,
    CancelledElicitation,
    DeclinedElicitation,
    ElicitationResult,
)
from mcp.server.mcpserver import Context, MCPServer
from mcp.server.mcpserver.resolve import Elicit, Resolve
from mcp.types import ToolAnnotations
from pydantic import BaseModel, Field

from . import command_core as core
from . import command_schema
from . import command_trust as trust

mcp = MCPServer("af-command")
PROGRESS_TICK_S = 15.0


class Approval(BaseModel):
    approve: bool = Field(description="Run this script now?")


@dataclass(frozen=True)
class _PreparedRun:
    """Workspace-bound state resolved before approval is requested."""

    root: Path
    approver: trust.Approver
    plan: trust.ApprovalPlan


def _trust_base(root: Path) -> Path | None:
    """``AF_COMMAND_TRUST_DIR`` if set and outside the workspace; agents can edit the workspace."""
    override = os.environ.get("AF_COMMAND_TRUST_DIR")
    if not override:
        return None
    base = Path(override).resolve()
    try:
        base.relative_to(root)
    except ValueError:
        return base
    return None


def _prepare_run(workspace_root: str, path: str) -> _PreparedRun:
    """Resolve the target workspace and bind its current approval plan."""
    root = Path(workspace_root).resolve()
    approver = trust.Approver(
        root,
        trust.TrustStore(trust.store_path(root, _trust_base(root))),
        None,
    )
    return _PreparedRun(root, approver, approver.prepare(path))


def _request_approval(
    prepared: Annotated[_PreparedRun, Resolve(_prepare_run)],
) -> Approval | Elicit[Approval]:
    """Request approval only for the prepared script identity and policy.

    Notes
    -----
    copilot:modified | coordinator | 2026-12-18 | use protocol resolver elicitation
    """
    plan = prepared.plan
    if plan.reason is not None or not plan.needs_approval:
        return Approval(approve=plan.reason is None)

    if plan.resolved is None or plan.digest is None or plan.mode is None:
        return Approval(approve=False)
    message = f"Run '{plan.resolved.rel}' (sha256 {plan.digest[:12]})? Approval mode: {plan.mode}." + (
        " This approval is remembered until the script changes." if plan.mode == "ask" else ""
    )
    return Elicit(message, Approval)


def _approval_refusal(prepared: _PreparedRun, approval: object, path: str) -> str | None:
    """The refusal reason for an approval outcome, or ``None`` when the user approved."""
    if prepared.plan.reason is not None:
        return prepared.plan.reason
    if isinstance(approval, DeclinedElicitation):
        return f"'{path}' declined by the user"
    if isinstance(approval, CancelledElicitation):
        return f"'{path}' cancelled by the user"
    if isinstance(approval, AcceptedElicitation):
        return None if approval.data.approve else f"'{path}' declined by the user"
    return "approval response is invalid; refusing"


def _ticker(ctx: Context | None):
    if ctx is None:
        return None

    def tick(elapsed: float, last_line: str, walltime_s: int) -> None:
        started = (datetime.now() - timedelta(seconds=elapsed)).strftime("%H:%M:%S")
        message = f"{started} - {int(elapsed)}s/{walltime_s}s max: {last_line}"[:200]
        with contextlib.suppress(Exception):
            anyio.from_thread.run(ctx.report_progress, elapsed, None, message)

    return tick


@mcp.tool()
async def run_script(
    workspace_root: str,
    path: str,
    prepared: Annotated[_PreparedRun, Resolve(_prepare_run)],
    approval: Annotated[ElicitationResult[Approval], Resolve(_request_approval)],
    args: list[str] | None = None,
    walltime_s: int | None = None,
    ctx: Context | None = None,
) -> dict:
    """Run a project script with arguments; returns when it exits.

    ``path`` is repo-relative and must lie in a configured script folder
    (default ``.github/scripts/agent``; reviewed scripts in ``.github/scripts``).
    ``.py`` runs with the project venv, ``.ps1`` with PowerShell, ``.sh`` with bash.
    ``args`` are passed as argv, never through a shell. ``walltime_s`` is an
    optional upper bound; omitted, it comes from past runs or the suite budget.
    Past it the process tree is killed and the verdict is TIMEOUT.

    Returns ``verdict`` (PASS, FAIL, TIMEOUT, REFUSED), ``exit_code``,
    ``duration_s``, ``walltime_s``, ``walltime_source``, the output ``tail``,
    the full ``log_path`` and, when refused or timed out, the ``reason``.

    Notes
    -----
    copilot:modified | coordinator | 2026-12-18 | approval uses protocol-compatible MCP resolution
    """
    root = Path(workspace_root).resolve()
    if not root.is_dir():
        return {
            "verdict": "REFUSED",
            "exit_code": None,
            "duration_s": 0.0,
            "walltime_s": None,
            "walltime_source": None,
            "tail": "",
            "log_path": None,
            "reason": f"workspace root {root} is not a directory",
        }

    if prepared.root != root:
        return {
            "verdict": "REFUSED",
            "exit_code": None,
            "duration_s": 0.0,
            "walltime_s": None,
            "walltime_source": None,
            "tail": "",
            "log_path": None,
            "reason": "workspace changed after approval was requested; refusing",
        }

    refusal = _approval_refusal(prepared, approval, path)

    def approve(resolved: core.Resolved, digest: str, config: core.Config) -> str | None:
        if refusal is not None:
            return refusal
        return prepared.approver.authorize(prepared.plan, resolved, digest, config, approved=True)

    tick_s = PROGRESS_TICK_S

    def work() -> dict:
        return core.run_script(root, path, list(args or []), walltime_s, approve, _ticker(ctx), tick_s)

    return await anyio.to_thread.run_sync(work)


def _header(file: Path) -> dict:
    try:
        schema = command_schema.parse_header(file.read_text(encoding="utf-8", errors="replace"))
    except command_schema.HeaderError as exc:
        return {"header_error": str(exc)}
    return schema.to_dict() if schema is not None else {}


@mcp.tool(annotations=ToolAnnotations(readOnlyHint=True))
def list_scripts(workspace_root: str) -> dict:
    """List the scripts ``run_script`` accepts, per folder, with mode and default walltime.

    A script with an ``af-command`` / ``af-arg`` header also carries its
    ``description``, ``usage`` and ``args``; ``run_script`` refuses argv that
    does not fit them. ``header_error`` marks a header that cannot be read.
    """
    root = Path(workspace_root).resolve()
    config = core.load_config(root)
    folders = []
    for folder in [*config.dirs, *[core.ScriptDir(d, "reviewed") for d in config.task_dirs]]:
        if any(f["folder"] == folder.rel for f in folders):
            continue
        base = root / folder.rel
        scripts = []
        if base.is_dir():
            for file in sorted(p for p in base.rglob("*") if p.suffix.lower() in core.EXTENSIONS):
                rel = file.relative_to(root).as_posix()
                try:
                    resolved = core.resolve_script(root, config, rel)
                except core.Refused:
                    continue
                if resolved.folder != folder.rel:
                    continue
                walltime, source = core.resolve_walltime(
                    None, core.read_history(root, rel), core.suite_budget(root, rel), config
                )
                scripts.append(
                    {"path": rel, "default_walltime_s": walltime, "walltime_source": source, **_header(file)}
                )
        folders.append({"folder": folder.rel, "mode": folder.mode or config.approval, "scripts": scripts})
    return {"folders": folders, "approval_default": config.approval}


def main() -> None:
    mcp.run()


if __name__ == "__main__":
    main()
