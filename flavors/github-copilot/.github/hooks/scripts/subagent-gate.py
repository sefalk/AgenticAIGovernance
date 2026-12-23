"""Run an AF worker exit gate once per child/stop phase (#586).

The workspace registration ``hooks/subagent-gate.json`` is active for the four
worker roles. The compliance checker is owned solely by
``hooks/compliance-checker.json`` (#605), so a checker stop returns ``{}``.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

from _baseline import AGENT_ID
from _native_adapter import _snake, translate

ROLES = frozenset({"implementer", "test-writer", "refactorer", "documenter"})
# The measured 60-second budget leaves room for cleanup and one retry
# before the host's 300-second deadline.
GATE_TIMEOUT_SECONDS = 60
PROCESS_TERMINATION_TIMEOUT_SECONDS = 10
RETRY_NOTE = (
    " Your next final message replaces your previous result: restate your complete result, including the Gate Summary."
)


def _unique_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for key, value in pairs:
        if key in out:
            raise ValueError(f"duplicate JSON key: {key}")
        out[key] = value
    return out


def _payload(raw: bytes) -> dict[str, Any]:
    parsed = json.loads(raw.decode("utf-8-sig"), object_pairs_hook=_unique_object)
    if not isinstance(parsed, dict):
        raise ValueError("payload must be a JSON object")
    aliases: dict[str, Any] = {}
    for key, value in parsed.items():
        canonical = _snake(key)
        if canonical in aliases and (type(aliases[canonical]) is not type(value) or aliases[canonical] != value):
            raise ValueError(f"conflicting aliases for {canonical}")
        aliases[canonical] = value
    return translate(parsed, "SubagentStop")


def _payload_text(payload: dict[str, Any], key: str) -> str:
    value = payload.get(key)
    if not isinstance(value, str) or not AGENT_ID.fullmatch(value):
        raise ValueError(f"missing or invalid {key}")
    return value


def _worker_role(payload: dict[str, Any]) -> str | None:
    role = payload.get("agent_type")
    name = payload.get("agent_name")
    named_worker = isinstance(name, str) and name.lower() in ROLES
    if isinstance(role, str) and role and role.lower() not in ROLES and not named_worker:
        return None
    role = _payload_text(payload, "agent_type")
    if "agent_name" in payload and _payload_text(payload, "agent_name") != role:
        raise ValueError("agent_type contradicts agent_name")
    if role not in ROLES:
        raise ValueError("worker role does not match the exact allowlist")
    return role


def _retry_flag(payload: dict[str, Any]) -> bool:
    if "stop_hook_active" not in payload:
        raise ValueError("stop_hook_active is missing; receipt phase cannot be determined")
    flag = payload["stop_hook_active"]
    if not isinstance(flag, bool):
        raise ValueError("stop_hook_active must be a JSON boolean")
    return flag


def _failure(reason: str, active: bool) -> dict[str, Any]:
    message = f"AF worker gates NOT run or verdict unknown: {reason}."
    if active:
        return {"additionalContext": message + " Already a stop-hook retry; escalate."}
    return {"decision": "block", "reason": message + RETRY_NOTE}


def _bound_retry(verdict: dict[str, Any], role: str, active: bool) -> dict[str, Any]:
    if active and verdict.get("decision") == "block":
        reason = str(verdict.get("reason", "")).removesuffix(RETRY_NOTE)
        return {
            "additionalContext": (
                f"AF worker gate {role} remains BLOCKED on retry: {reason}. "
                "No further stop retry requested; escalate this blocked result."
            )
        }
    return verdict


def _nested_verdict(parsed: dict[str, Any]) -> dict[str, Any] | None:
    nested = parsed.get("hookSpecificOutput")
    if nested is None:
        return None
    if not isinstance(nested, dict):
        raise ValueError("hookSpecificOutput must be an object")
    for key in ("decision", "reason"):
        if key in nested:
            if key in parsed and parsed[key] != nested[key]:
                raise ValueError(f"conflicting gate {key}")
            parsed[key] = nested[key]
    return nested


def _gate_verdict(raw: bytes) -> dict[str, Any]:
    parsed = json.loads(raw.decode("utf-8-sig"), object_pairs_hook=_unique_object)
    if not isinstance(parsed, dict):
        raise ValueError("role gate output must be a JSON object")
    nested = _nested_verdict(parsed)
    if "decision" in parsed and parsed["decision"] not in ("block", "approve"):
        raise ValueError("invalid role gate decision")
    if parsed.get("decision") == "block":
        reason = parsed.get("reason")
        if not isinstance(reason, str) or not reason.strip():
            raise ValueError("blocking role gate returned no reason")
        parsed["reason"] = reason + RETRY_NOTE
    if isinstance(nested, dict):
        nested["hookEventName"] = "SubagentStop"
        for key in ("decision", "reason"):
            if key in parsed:
                nested[key] = parsed[key]
    return parsed


def _claim(receipts: Path, key: str, role: str) -> dict[str, Any] | None:
    receipts.mkdir(parents=True, exist_ok=True)
    claim = receipts / f"{key}.lock"
    try:
        claim_fd = os.open(claim, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    except FileExistsError:
        receipt = receipts / f"{key}.json"
        if not receipt.is_file():
            raise ValueError("this child's gate is still running or was interrupted") from None
        saved = json.loads(receipt.read_text(encoding="utf-8"))
        if not isinstance(saved, dict) or saved.get("role") != role:
            raise ValueError("duplicate receipt has a conflicting role") from None
        verdict = saved.get("verdict")
        if not isinstance(verdict, dict):
            raise ValueError("duplicate receipt has no verdict") from None
        return verdict
    os.close(claim_fd)
    return None


def _system_taskkill() -> str:
    # Never resolved through PATH or the working directory: a planted
    # taskkill in the workspace must not decide whether a gate was stopped.
    system_root = os.environ.get("SYSTEMROOT") or os.environ.get("WINDIR")
    if system_root:
        candidate = Path(system_root) / "System32" / "taskkill.exe"
        if candidate.is_file():
            return str(candidate)
    raise OSError("taskkill.exe was not found under %SystemRoot%\\System32")


def _kill_windows_process_tree(proc: subprocess.Popen[bytes]) -> None:
    taskkill = _system_taskkill()
    try:
        done = subprocess.run(
            [taskkill, "/T", "/F", "/PID", str(proc.pid)],
            capture_output=True,
            timeout=PROCESS_TERMINATION_TIMEOUT_SECONDS,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise OSError(f"taskkill failed ({exc})") from exc
    if done.returncode:
        detail = (done.stderr or done.stdout).decode("utf-8", errors="replace").strip()[:400]
        raise OSError(f"taskkill exited {done.returncode}: {detail}")


def _kill_posix_process_group(proc: subprocess.Popen[bytes]) -> None:
    if sys.platform == "win32":
        raise OSError("process-group termination is not available on Windows")
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except OSError as exc:
        raise OSError(f"process-group termination failed ({exc})") from exc


def _kill_direct_process(proc: subprocess.Popen[bytes]) -> None:
    if proc.poll() is not None:
        return
    proc.kill()
    try:
        proc.wait(timeout=PROCESS_TERMINATION_TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired:
        raise OSError("role gate process did not exit after forced termination") from None


def _wait_for_process_tree(proc: subprocess.Popen[bytes]) -> None:
    try:
        proc.wait(timeout=PROCESS_TERMINATION_TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired as exc:
        _kill_direct_process(proc)
        raise OSError("role gate process survived process-tree termination") from exc


def _terminate_process_tree(proc: subprocess.Popen[bytes]) -> None:
    """Terminate a timed-out role gate and report any unverified cleanup."""
    try:
        if sys.platform == "win32":
            _kill_windows_process_tree(proc)
        else:
            _kill_posix_process_group(proc)
    except OSError as exc:
        try:
            _kill_direct_process(proc)
        except OSError as kill_error:
            raise OSError(f"process-tree termination failed ({exc}); direct kill failed ({kill_error})") from kill_error
        raise OSError(f"process-tree termination could not be verified ({exc})") from exc
    _wait_for_process_tree(proc)


def _run_gate(payload: dict[str, Any], gate: Path, shell: str) -> dict[str, Any]:
    if not gate.is_file():
        raise ValueError(f"{gate.name} is missing")
    command = (
        [
            "powershell",
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(gate),
        ]
        if shell == "powershell"
        # PATH order, not CreateProcess order: on Windows a bare "bash" finds
        # System32's WSL launcher before Git Bash, which then fails silently.
        else [shutil.which("bash") or "bash", str(gate)]
    )
    with (
        tempfile.TemporaryFile() as stdin_file,
        tempfile.TemporaryFile() as stdout_file,
        tempfile.TemporaryFile() as stderr_file,
    ):
        stdin_file.write(json.dumps(payload).encode())
        stdin_file.flush()
        stdin_file.seek(0)
        options: dict[str, Any] = {
            "stdin": stdin_file,
            "stdout": stdout_file,
            "stderr": stderr_file,
        }
        if sys.platform == "win32":
            options["creationflags"] = subprocess.CREATE_NEW_PROCESS_GROUP
        else:
            options["start_new_session"] = True
        proc = subprocess.Popen(command, **options)
        try:
            proc.wait(timeout=GATE_TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired:
            _terminate_process_tree(proc)
            raise

        stdout_file.seek(0)
        stderr_file.seek(0)
        stdout = stdout_file.read()
        stderr = stderr_file.read()
        if stderr:
            sys.stderr.buffer.write(stderr)
        if proc.returncode:
            detail = stderr.decode("utf-8", errors="replace").strip()[:400]
            raise ValueError(f"role gate exited {proc.returncode}: {detail}")
        return _gate_verdict(stdout)


def dispatch(raw: bytes, gate_dir: Path, receipts: Path, shell: str) -> dict[str, Any]:
    """Validate identity, run the existing gate, and replay duplicate verdicts.

    A retry has its own receipt phase. The existing role loop guard decides
    whether checks can rerun; replaying a block must never become an empty pass.
    """
    active = False
    try:
        payload = _payload(raw)
        flag = payload.get("stop_hook_active")
        active = flag if isinstance(flag, bool) else False
        role = _worker_role(payload)
        if role is None:
            return {}
        active = _retry_flag(payload)
        session = _payload_text(payload, "session_id")
        child = _payload_text(payload, "agent_id")
    except (ValueError, UnicodeError) as exc:
        return _failure(str(exc), active)

    key = hashlib.sha256(f"{session}\0{child}\0{int(active)}".encode()).hexdigest()
    receipt = receipts / f"{key}.json"
    try:
        saved = _claim(receipts, key, role)
        if saved is not None:
            return _bound_retry(saved, role, active)
    except (OSError, ValueError) as exc:
        return _failure(f"cannot claim/read gate receipt ({exc})", active)

    gate = gate_dir / f"{role}-stop.{'ps1' if shell == 'powershell' else 'sh'}"
    try:
        verdict = _run_gate(payload, gate, shell)
    except (OSError, ValueError, UnicodeError, subprocess.TimeoutExpired) as exc:
        verdict = _failure(f"{role} gate failed ({exc})", active)
    verdict = _bound_retry(verdict, role, active)
    try:
        temporary = receipt.with_suffix(".tmp")
        temporary.write_text(json.dumps({"role": role, "verdict": verdict}), encoding="utf-8")
        temporary.replace(receipt)
    except OSError as exc:
        return _failure(f"cannot persist {role} gate verdict ({exc})", active)
    return verdict


def main() -> int:
    """Run the active workspace ``subagentStop`` hook entry point."""
    parser = argparse.ArgumentParser(description=__doc__)
    # af-caller-ok: fixtures isolate receipts and exercise both real shell dialects.
    parser.add_argument("--receipt-dir", type=Path)
    # af-caller-ok: the production default follows the operating system.
    parser.add_argument(
        "--shell",
        choices=("powershell", "bash"),
        default="powershell" if os.name == "nt" else "bash",
    )
    args = parser.parse_args()
    gate_dir = Path(__file__).resolve().parent
    receipts = args.receipt_dir or gate_dir.parents[1] / "logs" / "subagent-gate"
    result = dispatch(sys.stdin.buffer.read(), gate_dir, receipts, args.shell)
    sys.stdout.write(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
