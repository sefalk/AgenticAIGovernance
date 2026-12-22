"""Approval and trust for the AF command server (#60).

Decides whether a resolved script may run, per the folder's approval mode:

* ``off``        -- refuse.
* ``reviewed``   -- run a script committed and unchanged against ``HEAD``;
                    anything else falls back to ``AF_SCRIPT_APPROVAL``.
* ``ask``        -- ask the user once per content hash; an accepted hash runs freely.
* ``ask-always`` -- ask on every run.
* ``autonomous`` -- run without asking.

Every mode except ``reviewed`` first passes the script text through the
project's own ``block-dangerous`` hook; a ``deny`` refuses. Asking fails
closed: no elicitation, a failed one, or a decline all refuse.

The trust store lives outside the workspace, under the user profile, so an
agent's file edits cannot approve its own script.
"""

# copilot:generated | coordinator | 2026-12-18

from __future__ import annotations

import hashlib
import json
import os
import subprocess
import sys
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

from . import command_core as core
from .command_core import Config, Resolved

Elicit = Callable[[str], "bool | None"]
Scanner = Callable[[Path, Path], "str | None"]
HOOK_TIMEOUT_S = 60


@dataclass(frozen=True)
class ApprovalPlan:
    """The policy and script identity that an approval response is bound to."""

    resolved: Resolved | None
    digest: str | None
    config: Config | None
    mode: str | None
    needs_approval: bool
    reason: str | None


def default_store_base() -> Path:
    """Per-user trust directory: ``%LOCALAPPDATA%`` on Windows, XDG state elsewhere."""
    if sys.platform == "win32":
        base = Path(os.environ.get("LOCALAPPDATA") or Path.home() / "AppData" / "Local")
    else:
        base = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return base / "af-command-mcp" / "trust"


def store_path(workspace_root: Path, base: Path | None = None) -> Path:
    """The trust file for one repository, keyed by a hash of its resolved path."""
    key = os.path.normcase(str(workspace_root.resolve()))
    return (base or default_store_base()) / f"{hashlib.sha256(key.encode('utf-8')).hexdigest()}.json"


class TrustStore:
    """Accepted ``(path, sha256)`` pairs for one repository."""

    def __init__(self, path: Path) -> None:
        self.path = path

    def _load(self) -> dict[str, list[str]]:
        if not self.path.is_file():
            return {}
        try:
            return json.loads(self.path.read_text(encoding="utf-8")).get("trusted", {})
        except (json.JSONDecodeError, OSError):
            return {}

    def is_trusted(self, rel: str, digest: str) -> bool:
        return digest in self._load().get(rel, [])

    def add(self, rel: str, digest: str) -> None:
        trusted = self._load()
        trusted.setdefault(rel, [])
        if digest not in trusted[rel]:
            trusted[rel].append(digest)
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.path.write_text(json.dumps({"trusted": trusted}, indent=2), encoding="utf-8")


def _git_ok(workspace_root: Path, *args: str) -> bool:
    try:
        proc = subprocess.run(["git", "-C", str(workspace_root), *args], capture_output=True, timeout=30, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return proc.returncode == 0


def is_reviewed(workspace_root: Path, rel: str) -> bool:
    """True if ``rel`` is tracked and byte-equal to ``HEAD``."""
    return _git_ok(workspace_root, "ls-files", "--error-unmatch", "--", rel) and _git_ok(
        workspace_root, "diff", "--quiet", "HEAD", "--", rel
    )


def effective_mode(workspace_root: Path, resolved: Resolved, config: Config) -> str:
    """The approval mode that applies to this script right now."""
    mode = resolved.folder_mode or config.approval
    if mode != "reviewed":
        return mode
    if is_reviewed(workspace_root, resolved.rel):
        return "reviewed"
    return "off" if config.approval == "reviewed" else config.approval


def hook_scan(workspace_root: Path, script: Path) -> str | None:
    """Pass the script text through ``block-dangerous``; return the refusal reason or ``None``."""
    hooks = workspace_root / ".github" / "hooks" / "scripts"
    if sys.platform == "win32":
        hook = hooks / "block-dangerous.ps1"
        argv = ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(hook)]
    else:
        hook = hooks / "block-dangerous.sh"
        argv = ["bash", str(hook)]
    if not hook.is_file():
        return f"content scan unavailable: {hook} not found; refusing (fail closed)"
    payload = json.dumps(
        {
            "hookEventName": "PreToolUse",
            "cwd": str(workspace_root),
            "tool_name": "run_in_terminal",
            "tool_input": {"command": script.read_text(encoding="utf-8", errors="replace")},
        }
    )
    try:
        proc = subprocess.run(
            argv,
            input=payload,
            capture_output=True,
            text=True,
            encoding="utf-8",
            cwd=str(workspace_root),
            timeout=HOOK_TIMEOUT_S,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return f"content scan unavailable: {exc}; refusing (fail closed)"
    lines = [line for line in proc.stdout.splitlines() if line.strip().startswith("{")]
    try:
        output = json.loads(lines[-1]) if lines else None
    except json.JSONDecodeError:
        output = None
    if not isinstance(output, dict):
        return "content scan unavailable: unreadable hook output; refusing (fail closed)"
    decision = output.get("hookSpecificOutput", {})
    if decision.get("permissionDecision") == "deny":
        return f"content scan denied: {decision.get('permissionDecisionReason', 'no reason given')}"
    return None


class Approver:
    """The ``approve`` callback for ``command_core.run_script``."""

    def __init__(
        self, workspace_root: Path, store: TrustStore, elicit: Elicit | None, scanner: Scanner = hook_scan
    ) -> None:
        self.root = workspace_root
        self.store = store
        self.elicit = elicit
        self.scanner = scanner
        self._scans: dict[str, str | None] = {}

    def prepare(self, path: str) -> ApprovalPlan:
        """Resolve the script and determine whether an approval is required.

        Notes
        -----
        copilot:modified | coordinator | 2026-12-18 | bind approval to script and policy
        """
        config = core.load_config(self.root)
        try:
            resolved = core.resolve_script(self.root, config, path)
        except core.Refused as exc:
            return ApprovalPlan(None, None, config, None, False, str(exc))

        digest = core.content_hash(resolved.path)
        mode = effective_mode(self.root, resolved, config)
        if mode == "off":
            reason = f"'{resolved.rel}' may not run: approval mode is off for {resolved.folder}"
            return ApprovalPlan(resolved, digest, config, mode, False, reason)

        if mode != "reviewed":
            if digest not in self._scans:
                self._scans[digest] = self.scanner(self.root, resolved.path)
            if (reason := self._scans[digest]) is not None:
                return ApprovalPlan(resolved, digest, config, mode, False, reason)

        needs_approval = not (
            mode in {"reviewed", "autonomous"} or (mode == "ask" and self.store.is_trusted(resolved.rel, digest))
        )
        return ApprovalPlan(resolved, digest, config, mode, needs_approval, None)

    def authorize(
        self,
        plan: ApprovalPlan,
        resolved: Resolved,
        digest: str,
        config: Config,
        approved: bool,
    ) -> str | None:
        """Revalidate the plan and approval immediately before executing a script.

        Notes
        -----
        copilot:modified | coordinator | 2026-12-18 | recheck identity, policy, trust, and hooks
        """
        if plan.reason is not None:
            return plan.reason
        if plan.resolved is None or plan.config is None or plan.mode is None or plan.digest is None:
            return "approval plan is incomplete; refusing"
        if resolved.rel != plan.resolved.rel or resolved.path != plan.resolved.path or digest != plan.digest:
            return "script identity or content changed after approval was requested; refusing"

        current_config = core.load_config(self.root)
        if current_config != plan.config:
            return "script approval policy changed after approval was requested; refusing"

        current_mode = effective_mode(self.root, resolved, current_config)
        if current_mode != plan.mode:
            return "script approval mode changed after approval was requested; refusing"
        if current_mode == "off":
            return f"'{resolved.rel}' may not run: approval mode is off for {resolved.folder}"

        if current_mode != "reviewed" and (reason := self.scanner(self.root, resolved.path)) is not None:
            return reason

        needs_approval = not (
            current_mode in {"reviewed", "autonomous"}
            or (current_mode == "ask" and self.store.is_trusted(resolved.rel, digest))
        )
        if needs_approval != plan.needs_approval:
            return "script trust changed after approval was requested; refusing"
        if needs_approval and not approved:
            return f"'{resolved.rel}' declined by the user"
        if needs_approval and current_mode == "ask":
            self.store.add(resolved.rel, digest)
        return None

    def __call__(self, resolved: Resolved, digest: str, config: Config) -> str | None:
        mode = effective_mode(self.root, resolved, config)
        if mode == "off":
            return f"'{resolved.rel}' may not run: approval mode is off for {resolved.folder}"
        if mode == "reviewed":
            return None
        if digest not in self._scans:
            self._scans[digest] = self.scanner(self.root, resolved.path)
        if (reason := self._scans[digest]) is not None:
            return reason
        if mode == "autonomous" or (mode == "ask" and self.store.is_trusted(resolved.rel, digest)):
            return None
        if self.elicit is None:
            return f"mode {mode} needs the user's approval, but the client offers no elicitation; refusing"
        answer = self.elicit(
            f"Run the agent script '{resolved.rel}' (sha256 {digest[:12]})? Approval mode: {mode}."
            + (" An approval holds until the script changes." if mode == "ask" else "")
        )
        if answer is None:
            return f"elicitation failed for '{resolved.rel}'; refusing (fail closed)"
        if not answer:
            return f"'{resolved.rel}' declined by the user"
        if mode == "ask":
            self.store.add(resolved.rel, digest)
        return None
