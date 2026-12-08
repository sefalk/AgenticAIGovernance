"""Global Stop hook core: lift this turn's actionable gate verdicts to the top level (#478).

Probed 2026-11-02: every hook systemMessage renders as a collapsed "Warning
from Stop hook", but a subagent's verdict sits inside the coordinator's
collapsed thinking and then inside the collapsed subagent block. So
"implementer:Stop -- Green gate NOT RUN" stayed unseen for a week (#473). A
global Stop hook renders under the answer itself, so this one repeats there
the verdicts of this turn that need a human: NOT RUN, block, deny, error.
A clean turn prints nothing, so the warning badge keeps its meaning.

Source: the `hook` spans of the session's own debug logs -- main.jsonl and each
subagent log -- which carry the command and its output. Not VS Code's
Hooks.log: it is per window, mixes every session, and has to be located by
launch folder (the newest one can be empty; #492). The turn is
everything after the session's previous Stop. ``AF_SESSION_DIR`` points the
hook at a fixture session. Advisory: any failure prints ``{}``.
"""

from __future__ import annotations

import importlib.util
import json
import os
import sqlite3
import sys
import time
from collections import Counter
from datetime import datetime
from pathlib import Path
from types import ModuleType

import _agentlog

ACTIONABLE = ("not_run", "block", "deny", "error")
LABEL = {"not_run": "NOT RUN"}
# Hooks of one Stop event share its timestamp; an earlier Stop is a previous turn.
SAME_EVENT_MS = 1000


def _gate_health() -> ModuleType:
    path = Path(__file__).resolve().parents[2] / "scripts" / "gate-health.py"
    spec = importlib.util.spec_from_file_location("gate_health", path)
    if spec is None or spec.loader is None:
        raise ImportError(path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def session_dir(payload: dict) -> Path | None:
    override = os.environ.get("AF_SESSION_DIR")
    if override:
        return Path(override)
    sid = str(payload.get("session_id") or payload.get("sessionId") or "")
    transcript = str(payload.get("transcript_path") or payload.get("transcriptPath") or "")
    if not sid or not transcript or any(c in sid for c in "/\\:"):
        return None
    # <ws>/GitHub.copilot-chat/transcripts/<sid>.jsonl -> .../debug-logs/<sid>
    return Path(transcript).parent.parent / "debug-logs" / sid


def _copilot_reader() -> ModuleType:
    """Load the session event reader from this deployed flavor."""
    root = Path(__file__).resolve().parents[3]
    scripts = root / ".github" / "scripts"
    if str(scripts) not in sys.path:
        sys.path.insert(0, str(scripts))
    import copilot_session_events

    return copilot_session_events


def copilot_events_file(payload: dict) -> tuple[str, Path | None]:
    """Resolve the event file for the exact session, if the hook names one."""
    copilot_session_events = _copilot_reader()
    sid = str(payload.get("session_id") or payload.get("sessionId") or "")
    return sid, copilot_session_events.session_events_path(payload)


def copilot_receipt(payload: dict, events_file: Path | None = None) -> dict[str, str]:
    """Read an exact-session Copilot receipt, without inferring a passing gate."""
    copilot_session_events = _copilot_reader()
    sid = str(payload.get("session_id") or payload.get("sessionId") or "")
    resolved_file = copilot_session_events.session_events_path(payload)
    events_file = events_file or resolved_file
    if events_file is None:
        return {"systemMessage": "Copilot turn receipt unavailable: session id is missing; no PASS inferred."}
    if not events_file.is_file():
        return {"systemMessage": "Copilot turn receipt unavailable: session events file is missing; no PASS inferred."}

    root = Path(__file__).resolve().parents[3]
    store = root / ".github" / "logs" / "cost" / "copilot-sessions"
    try:
        copilot_session_events.refresh(events_file, sid, store, max_tail_bytes=8 * 1024 * 1024)
    except (OSError, ValueError, sqlite3.Error):
        return {
            "systemMessage": "Copilot turn receipt unavailable: session events could not be indexed; no PASS inferred."
        }
    return copilot_session_events.receipt(store, sid, payload.get("timestamp"))


def _ms(stamp: object) -> int:
    try:
        return int(datetime.fromisoformat(str(stamp).replace("Z", "+00:00")).timestamp() * 1000)
    except ValueError:
        return int(time.time() * 1000)


def findings(spans: list[dict], now: int, health: ModuleType) -> Counter:
    earlier_stops = [s["ts"] for s in spans if s.get("name") == "Stop" and s["ts"] < now - SAME_EVENT_MS]
    since = max(earlier_stops, default=None)
    hits: Counter = Counter()
    for span in spans:
        ts, event = span["ts"], span.get("name")
        if (since is not None and ts <= since) or (event == "Stop" and ts >= now - SAME_EVENT_MS):
            continue
        verdict = health.span_verdict(span)
        if verdict["outcome"] not in ACTIONABLE:
            continue
        script = verdict["script"].rsplit(".", 1)[0]
        outcome = verdict["outcome"]
        label = "FAIL-OPEN" if outcome == "error" and script in _agentlog.GUARD_HOOKS else LABEL.get(outcome, outcome)
        hits[(script, label)] += 1
    return hits


def main() -> int:
    try:
        payload = json.loads(sys.stdin.read() or "{}")
        payload = payload if isinstance(payload, dict) else {}
        directory = session_dir(payload)
        events_file = None
        if not os.environ.get("AF_SESSION_DIR"):
            _, events_file = copilot_events_file(payload)
        if events_file is not None and events_file.is_file():
            print(json.dumps(copilot_receipt(payload, events_file), separators=(",", ":")))
            return 0
        if directory is not None and directory.is_dir():
            hits = findings(_agentlog.hook_spans(str(directory)), _ms(payload.get("timestamp")), _gate_health())
            if hits:
                parts = [f"{script} {what}" + (f" x{n}" if n > 1 else "") for (script, what), n in sorted(hits.items())]
                print(json.dumps({"systemMessage": "turn findings (#478): " + "; ".join(parts)}))
                return 0
        else:
            print(json.dumps(copilot_receipt(payload), separators=(",", ":")))
            return 0
    except (OSError, ValueError, ImportError, AttributeError):
        print('{"systemMessage":"Copilot turn receipt unavailable: telemetry reader failed; no PASS inferred."}')
        return 0
    print("{}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
