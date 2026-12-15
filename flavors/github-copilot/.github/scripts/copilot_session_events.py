#!/usr/bin/env python3
"""Read exact-session Copilot Agent Host events without persisting conversation text."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sqlite3
import sys
from collections.abc import Iterator
from pathlib import Path
from typing import Any

SESSION_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
SAFE_LABEL = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,79}")
SCHEMA_VERSION = 1
ROOT_MESSAGES_VERSION = "1"
NESTED_HOOKS_VERSION = "1"
UNIT = "nano-AIU"
CHECKER_READ_TOOLS = frozenset({"read_file", "readFile", "view"})
CHECKER_EVENT_TAIL_BYTES = 8 * 1024 * 1024
# A subagentStop record may carry the camelCase or the VS Code compatible input.
STOP_FIELD_ALIASES = {
    "sessionId": ("sessionId", "session_id"),
    "agentId": ("agentId", "agent_id"),
    "agentName": ("agentName", "agent_name"),
    "response": ("response", "last_assistant_message"),
}
DECISIONS = {
    "decision": frozenset({"allow", "approve", "block", "continue", "deny", "ask"}),
    "permissionDecision": frozenset({"allow", "deny", "ask"}),
}


def _session_id(payload: dict[str, Any]) -> str:
    """Return the host session id from either observed hook-payload dialect."""
    value = payload.get("session_id") or payload.get("sessionId")
    return value if isinstance(value, str) and SESSION_ID.fullmatch(value) else ""


def session_events_path(payload: dict[str, Any]) -> Path | None:
    """Resolve the event file by exact session id, never by file recency."""
    session_id = _session_id(payload)
    if not session_id:
        return None

    transcript = payload.get("transcript_path") or payload.get("transcriptPath")
    if isinstance(transcript, str) and transcript:
        candidate = Path(transcript)
        if candidate.name == "events.jsonl" and candidate.parent.name == session_id:
            return candidate

    root = os.environ.get("AF_SESSION_EVENTS_ROOT")
    state_root = Path(root) if root else Path.home() / ".copilot" / "session-state"
    return state_root / session_id / "events.jsonl"


def checker_stop_evidence(
    events_file: Path,
    session_id: str,
    agent_id: str,
    response: str,
    max_tail_bytes: int = CHECKER_EVENT_TAIL_BYTES,
) -> tuple[int, list[str], int]:
    """Return successful checker reads, their paths and the checker's earlier stops.

    Earlier stops are ``subagentStop`` hook starts for the same checker inside
    its window, before the current stop: each one is a stop the host already
    turned into another turn, so callers can bound re-blocking.
    """
    if not SESSION_ID.fullmatch(session_id) or not agent_id or not response:
        raise ValueError("checker_identity_missing")
    if events_file.name != "events.jsonl" or events_file.parent.name != session_id:
        raise ValueError("event_path_session_mismatch")
    if max_tail_bytes < 1:
        raise ValueError("invalid_event_tail_limit")
    if not events_file.is_file():
        raise FileNotFoundError("session_events_missing")

    events = _checker_events(events_file, session_id, max_tail_bytes)
    window = _checker_window(events, session_id, agent_id, response)
    read_count, read_paths = _checker_reads(window, agent_id)
    return read_count, read_paths, _earlier_checker_stops(window, session_id, agent_id)


def _event_object(raw: bytes, error_message: str) -> dict[str, Any]:
    try:
        event = json.loads(raw.decode("utf-8-sig"))
    except (UnicodeDecodeError, ValueError) as error:
        raise ValueError(error_message) from error
    if not isinstance(event, dict):
        raise ValueError(error_message)
    return event


def _verify_checker_session(raw: bytes, session_id: str) -> None:
    first = _event_object(raw, "session_start_unreadable")
    data = first.get("data")
    if first.get("type") != "session.start" or not isinstance(data, dict) or data.get("sessionId") != session_id:
        raise ValueError("foreign_session")


def _checker_events(events_file: Path, session_id: str, max_tail_bytes: int) -> list[dict[str, Any]]:
    size = events_file.stat().st_size
    with events_file.open("rb") as source:
        _verify_checker_session(source.readline(), session_id)
        source.seek(0)
        if size > max_tail_bytes:
            source.seek(size - max_tail_bytes - 1)
            if source.read(1) != b"\n":
                source.readline(max_tail_bytes)
        tail = source.read(max(0, size - source.tell()))
    if not tail or not tail.endswith(b"\n"):
        raise ValueError("event_tail_incomplete")
    return [_event_object(raw, "event_tail_unreadable") for raw in tail.split(b"\n")[:-1]]


def _checker_stop_input(event: dict[str, Any]) -> dict[str, Any] | None:
    data = event.get("data")
    if event.get("type") != "hook.start" or not isinstance(data, dict) or data.get("hookType") != "subagentStop":
        return None
    hook_input = data.get("input")
    return hook_input if isinstance(hook_input, dict) else None


def _stop_field(hook_input: dict[str, Any], key: str) -> object:
    """One identity value across the camelCase and VS Code compatible spellings.

    Two spellings that disagree identify nothing, so they never match.
    """
    values = [hook_input[alias] for alias in STOP_FIELD_ALIASES[key] if alias in hook_input]
    if not values or any(value != values[0] for value in values):
        return None
    return values[0]


def _is_checker_stop(event: dict[str, Any], expected: dict[str, str]) -> bool:
    hook_input = _checker_stop_input(event)
    return hook_input is not None and all(_stop_field(hook_input, key) == value for key, value in expected.items())


def _earlier_checker_stops(window: list[dict[str, Any]], session_id: str, agent_id: str) -> int:
    # The window ends before the current stop, and a second stop with the
    # current text already makes the window ambiguous, so every remaining
    # stop of this checker -- with any or no recorded text -- is an earlier one.
    return sum(
        1
        for event in window
        if (hook_input := _checker_stop_input(event)) is not None
        and _stop_field(hook_input, "sessionId") == session_id
        and _stop_field(hook_input, "agentId") == agent_id
    )


def _is_checker_start(event: dict[str, Any], agent_id: str) -> bool:
    data = event.get("data")
    return (
        event.get("type") == "subagent.started"
        and event.get("agentId") == agent_id
        and isinstance(data, dict)
        and data.get("agentName") == "compliance-checker"
    )


def _checker_window(
    events: list[dict[str, Any]], session_id: str, agent_id: str, response: str
) -> list[dict[str, Any]]:
    starts = [index for index, event in enumerate(events) if _is_checker_start(event, agent_id)]
    expected = {"sessionId": session_id, "agentId": agent_id, "agentName": "compliance-checker", "response": response}
    stops = [index for index, event in enumerate(events) if _is_checker_stop(event, expected)]
    if len(starts) != 1 or len(stops) != 1 or starts[0] >= stops[0]:
        raise ValueError("checker_boundary_missing_or_ambiguous")
    return events[starts[0] + 1 : stops[0]]


def _checker_tool_events(events: list[dict[str, Any]], agent_id: str) -> Iterator[tuple[str, str, dict[str, Any]]]:
    for event in events:
        event_type = event.get("type")
        if event_type not in {"tool.execution_start", "tool.execution_complete"}:
            continue
        owner = event.get("agentId")
        if not isinstance(owner, str) or not owner:
            # Untagged root calls can interleave with checker calls; ownership is not provable.
            raise ValueError("checker_tool_agent_missing")
        if owner != agent_id:
            continue
        call_id, data = _checker_tool_data(event)
        yield event_type, call_id, data


def _checker_tool_data(event: dict[str, Any]) -> tuple[str, dict[str, Any]]:
    data = event.get("data")
    if not isinstance(data, dict):
        raise ValueError("checker_tool_event_unreadable")
    call_id = data.get("toolCallId")
    if not isinstance(call_id, str) or not call_id:
        raise ValueError("checker_tool_call_id_missing")
    return call_id, data


def _checker_read_start(data: dict[str, Any]) -> tuple[str, dict[str, Any]]:
    tool_name = data.get("toolName")
    arguments = data.get("arguments")
    if not isinstance(tool_name, str) or not isinstance(arguments, dict):
        raise ValueError("checker_tool_start_ambiguous")
    return tool_name, arguments


def _checker_completed_read(started: tuple[str, dict[str, Any]] | None, success: object) -> tuple[bool, str]:
    if started is None or not isinstance(success, bool):
        raise ValueError("checker_tool_completion_unmatched")
    tool_name, arguments = started
    if tool_name not in CHECKER_READ_TOOLS or not success:
        return False, ""
    path = arguments.get("path") or arguments.get("filePath") or arguments.get("file_path")
    return True, path if isinstance(path, str) else ""


def _checker_reads(events: list[dict[str, Any]], agent_id: str) -> tuple[int, list[str]]:
    pending: dict[str, tuple[str, dict[str, Any]]] = {}
    read_count = 0
    read_paths: set[str] = set()
    for event_type, call_id, data in _checker_tool_events(events, agent_id):
        if event_type == "tool.execution_start":
            if call_id in pending:
                raise ValueError("checker_tool_start_ambiguous")
            pending[call_id] = _checker_read_start(data)
            continue

        is_read, path = _checker_completed_read(pending.pop(call_id, None), data.get("success"))
        read_count += int(is_read)
        if path:
            read_paths.add(path)
    if pending:
        raise ValueError("checker_tool_events_incomplete")
    return read_count, sorted(read_paths)


def _event_key(event: dict[str, Any], raw: bytes) -> str:
    value = event.get("id")
    return value if isinstance(value, str) and value else hashlib.sha256(raw).hexdigest()


def _safe_label(value: object, fallback: str = "unknown") -> str:
    if isinstance(value, str) and SAFE_LABEL.fullmatch(value):
        return value
    return fallback


def _timestamp_ms(value: object) -> int | None:
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    if not isinstance(value, str) or not value:
        return None
    try:
        from datetime import datetime

        return int(datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp() * 1000)
    except ValueError:
        return None


def _meta(connection: sqlite3.Connection, key: str, default: str = "") -> str:
    row = connection.execute("SELECT value FROM metadata WHERE key = ?", (key,)).fetchone()
    return str(row[0]) if row else default


def _set_meta(connection: sqlite3.Connection, key: str, value: object) -> None:
    connection.execute(
        "INSERT INTO metadata(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        (key, str(value)),
    )


def _connect(store: Path, session_id: str) -> sqlite3.Connection:
    store.mkdir(parents=True, exist_ok=True)
    database = store / f"{session_id}.sqlite3"
    connection = sqlite3.connect(database, timeout=5)
    connection.execute("PRAGMA journal_mode = WAL")
    connection.executescript(
        """
        CREATE TABLE IF NOT EXISTS metadata (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS processed_events (
            event_key TEXT PRIMARY KEY
        );
        CREATE TABLE IF NOT EXISTS usage_records (
            usage_id TEXT PRIMARY KEY,
            signature TEXT NOT NULL,
            agent_id TEXT,
            source_session_id TEXT,
            model TEXT,
            credit_status TEXT,
            nano_aiu INTEGER,
            event_timestamp TEXT
        );
        CREATE TABLE IF NOT EXISTS subagents (
            agent_id TEXT PRIMARY KEY,
            agent_name TEXT NOT NULL,
            agent_type TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS subagent_parents (
            agent_id TEXT PRIMARY KEY,
            parent_agent_id TEXT NOT NULL,
            root_bound INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS user_messages (
            event_key TEXT PRIMARY KEY,
            timestamp_ms INTEGER
        );
        CREATE TABLE IF NOT EXISTS hook_events (
            event_key TEXT PRIMARY KEY,
            invocation_id TEXT,
            phase TEXT NOT NULL,
            hook_type TEXT NOT NULL,
            timestamp_ms INTEGER,
            session_match INTEGER NOT NULL,
            success INTEGER,
            output_present INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS hook_decisions (
            event_key TEXT NOT NULL,
            hook_type TEXT NOT NULL,
            field TEXT NOT NULL,
            outcome TEXT NOT NULL,
            timestamp_ms INTEGER,
            PRIMARY KEY(event_key, field, outcome)
        );
        """
    )
    existing_session = _meta(connection, "session_id")
    if existing_session and existing_session != session_id:
        connection.close()
        raise ValueError("store_session_mismatch")
    _set_meta(connection, "session_id", session_id)
    connection.commit()
    return connection


def _decision_values(value: object) -> list[tuple[str, str]]:
    found: list[tuple[str, str]] = []
    if isinstance(value, dict):
        for field, allowed in DECISIONS.items():
            candidate = value.get(field)
            if isinstance(candidate, str) and candidate.lower() in allowed:
                found.append((field, candidate.lower()))
        for nested in value.values():
            found.extend(_decision_values(nested))
    elif isinstance(value, list):
        for nested in value:
            found.extend(_decision_values(nested))
    return found


def _root_bound_agent(connection: sqlite3.Connection, agent_id: object) -> bool:
    if not isinstance(agent_id, str) or not agent_id:
        return False
    row = connection.execute("SELECT root_bound FROM subagent_parents WHERE agent_id = ?", (agent_id,)).fetchone()
    return bool(row and row[0])


def _record_subagent_parent(
    connection: sqlite3.Connection,
    agent_id: object,
    parent_agent_id: object,
    root_bound: bool,
) -> None:
    if not isinstance(agent_id, str) or not agent_id or not isinstance(parent_agent_id, str) or not parent_agent_id:
        return
    prior = connection.execute(
        "SELECT parent_agent_id FROM subagent_parents WHERE agent_id = ?", (agent_id,)
    ).fetchone()
    if prior and prior[0] != parent_agent_id:
        _set_meta(connection, "nested_identity_conflict", 1)
        connection.execute("UPDATE subagent_parents SET root_bound = 0 WHERE agent_id = ?", (agent_id,))
        return
    connection.execute(
        "INSERT INTO subagent_parents(agent_id, parent_agent_id, root_bound) VALUES(?, ?, ?) "
        "ON CONFLICT(agent_id) DO UPDATE SET root_bound = MAX(root_bound, excluded.root_bound)",
        (agent_id, parent_agent_id, int(root_bound)),
    )


def _insert_event(
    connection: sqlite3.Connection,
    event: dict[str, Any],
    raw: bytes,
    session_id: str,
    first_line: bool,
) -> None:
    key = _event_key(event, raw)
    cursor = connection.execute("INSERT OR IGNORE INTO processed_events(event_key) VALUES(?)", (key,))
    if cursor.rowcount == 0:
        return

    event_type = event.get("type")
    data = event.get("data")
    if not isinstance(data, dict):
        return

    if event_type == "session.start" and first_line:
        matches = data.get("sessionId") == session_id
        _set_meta(connection, "head_seen", int(matches))
        if not matches:
            _set_meta(connection, "foreign_session", 1)
        return

    if event_type == "subagent.started":
        agent_id = event.get("agentId")
        if isinstance(agent_id, str) and agent_id:
            agent_name = _safe_label(data.get("agentName"))
            agent_type = _safe_label(data.get("agentType"))
            connection.execute(
                "INSERT INTO subagents(agent_id, agent_name, agent_type) VALUES(?, ?, ?) "
                "ON CONFLICT(agent_id) DO UPDATE SET "
                "agent_name = excluded.agent_name, agent_type = excluded.agent_type",
                (agent_id, agent_name, agent_type),
            )
        return

    if event_type == "session.usage_record":
        usage = data.get("usage")
        if not isinstance(usage, dict):
            _set_meta(
                connection, "incomplete_usage_records", int(_meta(connection, "incomplete_usage_records", "0")) + 1
            )
            return
        accounting = usage.get("accounting")
        accounting = accounting if isinstance(accounting, dict) else {}
        usage_id = accounting.get("usageId")
        if not isinstance(usage_id, str) or not usage_id:
            _set_meta(connection, "missing_usage_ids", int(_meta(connection, "missing_usage_ids", "0")) + 1)
            return

        copilot_usage = usage.get("copilotUsage")
        copilot_usage = copilot_usage if isinstance(copilot_usage, dict) else {}
        nano_aiu = copilot_usage.get("totalNanoAiu")
        if isinstance(nano_aiu, bool) or not isinstance(nano_aiu, int) or nano_aiu < 0:
            nano_aiu = None
        status = usage.get("aiCreditsStatus")
        status = status if isinstance(status, str) else ""
        if status != "complete" or nano_aiu is None:
            _set_meta(
                connection, "incomplete_usage_records", int(_meta(connection, "incomplete_usage_records", "0")) + 1
            )

        agent_id = event.get("agentId")
        agent_id = agent_id if isinstance(agent_id, str) and agent_id else None
        source_session_id = accounting.get("sourceSessionId")
        source_session_id = source_session_id if isinstance(source_session_id, str) else None
        model = _safe_label(usage.get("model"))
        signature_value = {
            "agent_id": agent_id,
            "credit_status": status,
            "model": model,
            "nano_aiu": nano_aiu,
            "source_session_id": source_session_id,
        }
        signature = hashlib.sha256(
            json.dumps(signature_value, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()
        prior = connection.execute("SELECT signature FROM usage_records WHERE usage_id = ?", (usage_id,)).fetchone()
        if prior:
            _set_meta(connection, "duplicate_usage_ids", int(_meta(connection, "duplicate_usage_ids", "0")) + 1)
            if prior[0] != signature:
                _set_meta(connection, "conflicting_usage_ids", int(_meta(connection, "conflicting_usage_ids", "0")) + 1)
            return
        connection.execute(
            "INSERT INTO usage_records(usage_id, signature, agent_id, source_session_id, model, "
            "credit_status, nano_aiu, event_timestamp) VALUES(?, ?, ?, ?, ?, ?, ?, ?)",
            (
                usage_id,
                signature,
                agent_id,
                source_session_id,
                model,
                status,
                nano_aiu,
                event.get("timestamp") if isinstance(event.get("timestamp"), str) else None,
            ),
        )
        return

    if event_type == "user.message" and "agentId" not in event:
        connection.execute(
            "INSERT OR IGNORE INTO user_messages(event_key, timestamp_ms) VALUES(?, ?)",
            (key, _timestamp_ms(event.get("timestamp"))),
        )
        return

    if event_type == "hook.start":
        input_data = data.get("input")
        input_data = input_data if isinstance(input_data, dict) else {}
        invocation_id = data.get("hookInvocationId")
        invocation_id = invocation_id if isinstance(invocation_id, str) else None
        hook_type = _safe_label(data.get("hookType"))
        timestamp_ms = _timestamp_ms(input_data.get("timestamp")) or _timestamp_ms(event.get("timestamp"))
        agent_id = input_data.get("agentId")
        parent_agent_id = input_data.get("parentAgentId")
        session_match = input_data.get("sessionId") == session_id
        if not session_match:
            session_match = parent_agent_id == session_id or _root_bound_agent(connection, parent_agent_id)
        if not session_match:
            session_match = _root_bound_agent(connection, agent_id)
        if hook_type == "subagentStart":
            parent_bound = parent_agent_id == session_id or _root_bound_agent(connection, parent_agent_id)
            _record_subagent_parent(connection, agent_id, parent_agent_id, session_match or parent_bound)
        connection.execute(
            "INSERT OR IGNORE INTO hook_events(event_key, invocation_id, phase, hook_type, timestamp_ms, "
            "session_match, success, output_present) VALUES(?, ?, 'start', ?, ?, ?, NULL, 0)",
            (key, invocation_id, hook_type, timestamp_ms, int(session_match)),
        )
        return

    if event_type == "hook.end":
        invocation_id = data.get("hookInvocationId")
        invocation_id = invocation_id if isinstance(invocation_id, str) else None
        hook_type = _safe_label(data.get("hookType"))
        output = data.get("output")
        output_present = int(isinstance(output, (dict, list)) and bool(output))
        connection.execute(
            "INSERT OR IGNORE INTO hook_events(event_key, invocation_id, phase, hook_type, timestamp_ms, "
            "session_match, success, output_present) VALUES(?, ?, 'end', ?, ?, 0, ?, ?)",
            (
                key,
                invocation_id,
                hook_type,
                _timestamp_ms(event.get("timestamp")),
                int(data.get("success") is True),
                output_present,
            ),
        )
        if output_present:
            for field, outcome in set(_decision_values(output)):
                connection.execute(
                    "INSERT OR IGNORE INTO hook_decisions(event_key, hook_type, field, outcome, timestamp_ms) "
                    "VALUES(?, ?, ?, ?, ?)",
                    (key, hook_type, field, outcome, _timestamp_ms(event.get("timestamp"))),
                )


def _upgrade_root_messages(connection: sqlite3.Connection, events_file: Path, offset: int) -> None:
    """Rebuild only turn boundaries from the indexed, verified source prefix."""
    seen: set[str] = set()
    messages: list[tuple[str, int | None]] = []
    with events_file.open("rb") as source:
        while source.tell() < offset:
            raw = source.readline()
            if not raw.endswith(b"\n") or source.tell() > offset:
                raise ValueError("receipt_index_upgrade_source_changed")
            try:
                event = json.loads(raw.decode("utf-8-sig"))
            except (UnicodeDecodeError, ValueError) as error:
                raise ValueError("receipt_index_upgrade_source_changed") from error
            if not isinstance(event, dict):
                continue
            key = _event_key(event, raw)
            if key in seen:
                continue
            seen.add(key)
            if event.get("type") == "user.message" and "agentId" not in event and isinstance(event.get("data"), dict):
                messages.append((key, _timestamp_ms(event.get("timestamp"))))
    indexed = {row[0] for row in connection.execute("SELECT event_key FROM processed_events")}
    if seen != indexed:
        raise ValueError("receipt_index_upgrade_source_changed")
    connection.execute("DELETE FROM user_messages")
    connection.executemany("INSERT INTO user_messages(event_key, timestamp_ms) VALUES(?, ?)", messages)
    _set_meta(connection, "root_messages_version", ROOT_MESSAGES_VERSION)


def _upgrade_nested_hooks(connection: sqlite3.Connection, events_file: Path, offset: int, session_id: str) -> None:
    """Rebuild root-descendant hook bindings from the verified indexed prefix."""
    seen: set[str] = set()
    indexed = {row[0] for row in connection.execute("SELECT event_key FROM processed_events")}
    connection.execute("DELETE FROM subagent_parents")
    connection.execute("UPDATE hook_events SET session_match = 0 WHERE phase = 'start'")
    _set_meta(connection, "nested_identity_conflict", 0)
    with events_file.open("rb") as source:
        while source.tell() < offset:
            raw = source.readline()
            if not raw.endswith(b"\n") or source.tell() > offset:
                raise ValueError("nested_index_upgrade_source_changed")
            try:
                event = json.loads(raw.decode("utf-8-sig"))
            except (UnicodeDecodeError, ValueError) as error:
                raise ValueError("nested_index_upgrade_source_changed") from error
            if not isinstance(event, dict):
                continue
            key = _event_key(event, raw)
            if key in seen:
                continue
            seen.add(key)
            if event.get("type") != "hook.start":
                continue
            data = event.get("data")
            data = data if isinstance(data, dict) else {}
            input_data = data.get("input")
            input_data = input_data if isinstance(input_data, dict) else {}
            agent_id = input_data.get("agentId")
            parent_agent_id = input_data.get("parentAgentId")
            session_match = input_data.get("sessionId") == session_id
            if not session_match:
                session_match = parent_agent_id == session_id or _root_bound_agent(connection, parent_agent_id)
            if not session_match:
                session_match = _root_bound_agent(connection, agent_id)
            connection.execute(
                "UPDATE hook_events SET session_match = ? WHERE event_key = ? AND phase = 'start'",
                (int(session_match), key),
            )
            if _safe_label(data.get("hookType")) == "subagentStart":
                parent_bound = parent_agent_id == session_id or _root_bound_agent(connection, parent_agent_id)
                _record_subagent_parent(connection, agent_id, parent_agent_id, session_match or parent_bound)

    if seen != indexed:
        raise ValueError("nested_index_upgrade_source_changed")
    _set_meta(connection, "nested_hooks_version", NESTED_HOOKS_VERSION)


def refresh(
    events_file: Path,
    session_id: str,
    store: Path,
    max_tail_bytes: int | None = None,
) -> dict[str, Any]:
    """Incrementally read one exact session file and return its sanitized summary."""
    if not SESSION_ID.fullmatch(session_id):
        raise ValueError("invalid_session_id")
    if events_file.name != "events.jsonl" or events_file.parent.name != session_id:
        raise ValueError("event_path_session_mismatch")
    if not events_file.is_file():
        raise FileNotFoundError("session_events_missing")

    size = events_file.stat().st_size
    with events_file.open("rb") as source:
        first_line = source.readline()
    first_hash = hashlib.sha256(first_line).hexdigest() if first_line.endswith(b"\n") else ""

    connection = _connect(store, session_id)
    try:
        connection.execute("BEGIN IMMEDIATE")
        offset = int(_meta(connection, "offset", "0"))
        gap = int(_meta(connection, "history_gap", "0"))
        previous_first_hash = _meta(connection, "first_line_hash")
        previous_last_hash = _meta(connection, "last_line_hash")
        previous_last_length = int(_meta(connection, "last_line_length", "0"))

        if offset > size:
            gap = 1
            offset = 0
        elif offset and previous_last_hash and previous_last_length:
            with events_file.open("rb") as source:
                source.seek(max(0, offset - previous_last_length))
                anchor = source.read(previous_last_length)
            if hashlib.sha256(anchor).hexdigest() != previous_last_hash:
                gap = 1
                offset = 0

        if previous_first_hash and first_hash and previous_first_hash != first_hash:
            gap = 1
            _set_meta(connection, "head_seen", 0)
        message_version = _meta(connection, "root_messages_version")
        if message_version and message_version != ROOT_MESSAGES_VERSION:
            raise ValueError("receipt_index_version_unsupported")
        if not message_version:
            if offset:
                if (
                    gap
                    or _meta(connection, "head_seen") != "1"
                    or _meta(connection, "parse_errors", "0") != "0"
                    or not previous_first_hash
                    or not previous_last_hash
                    or not previous_last_length
                    or (max_tail_bytes is not None and offset > max_tail_bytes)
                ):
                    raise ValueError("receipt_index_upgrade_required")
                _upgrade_root_messages(connection, events_file, offset)
            elif connection.execute("SELECT 1 FROM processed_events LIMIT 1").fetchone():
                raise ValueError("receipt_index_upgrade_required")
            else:
                _set_meta(connection, "root_messages_version", ROOT_MESSAGES_VERSION)
        nested_hooks_version = _meta(connection, "nested_hooks_version")
        if nested_hooks_version and nested_hooks_version != NESTED_HOOKS_VERSION:
            raise ValueError("nested_index_version_unsupported")
        if not nested_hooks_version:
            if offset:
                if (
                    gap
                    or _meta(connection, "head_seen") != "1"
                    or _meta(connection, "parse_errors", "0") != "0"
                    or not previous_first_hash
                    or not previous_last_hash
                    or not previous_last_length
                    or (max_tail_bytes is not None and offset > max_tail_bytes)
                ):
                    raise ValueError("nested_index_upgrade_required")
                _upgrade_nested_hooks(connection, events_file, offset, session_id)
            elif connection.execute("SELECT 1 FROM processed_events LIMIT 1").fetchone():
                raise ValueError("nested_index_upgrade_required")
            else:
                _set_meta(connection, "nested_hooks_version", NESTED_HOOKS_VERSION)
        if first_hash:
            _set_meta(connection, "first_line_hash", first_hash)
        _set_meta(connection, "history_gap", gap)

        if max_tail_bytes is not None and size - offset > max_tail_bytes:
            _set_meta(connection, "tail_pending", 1)
            _set_meta(connection, "source_size", size)
            connection.commit()
            return summary(store, session_id)

        tail_pending = 0
        with events_file.open("rb") as source:
            source.seek(offset)
            first_record = offset == 0
            while True:
                raw = source.readline()
                if not raw:
                    break
                if not raw.endswith(b"\n"):
                    tail_pending = 1
                    break
                try:
                    event = json.loads(raw.decode("utf-8-sig"))
                except (UnicodeDecodeError, ValueError):
                    _set_meta(connection, "parse_errors", int(_meta(connection, "parse_errors", "0")) + 1)
                    if first_record:
                        _set_meta(connection, "head_seen", 0)
                    event = None
                if isinstance(event, dict):
                    _insert_event(connection, event, raw, session_id, first_record)
                    if _meta(connection, "foreign_session") == "1":
                        offset += len(raw)
                        _set_meta(connection, "offset", offset)
                        _set_meta(connection, "last_line_hash", hashlib.sha256(raw).hexdigest())
                        _set_meta(connection, "last_line_length", len(raw))
                        break
                elif first_record:
                    _set_meta(connection, "head_seen", 0)
                offset += len(raw)
                _set_meta(connection, "offset", offset)
                _set_meta(connection, "last_line_hash", hashlib.sha256(raw).hexdigest())
                _set_meta(connection, "last_line_length", len(raw))
                first_record = False

        _set_meta(connection, "tail_pending", tail_pending)
        _set_meta(connection, "source_size", size)
        connection.commit()
    except (OSError, sqlite3.Error, ValueError):
        connection.rollback()
        raise
    finally:
        connection.close()

    return summary(store, session_id)


def _connection_for_read(store: Path, session_id: str) -> sqlite3.Connection | None:
    database = store / f"{session_id}.sqlite3"
    if not database.is_file():
        return None
    connection = sqlite3.connect(f"{database.resolve().as_uri()}?mode=ro", uri=True, timeout=3)
    connection.row_factory = sqlite3.Row
    return connection


def summary(store: Path, session_id: str) -> dict[str, Any]:
    """Return cost and telemetry facts without IDs, paths, or conversation text."""
    if not SESSION_ID.fullmatch(session_id):
        raise ValueError("invalid_session_id")
    connection = _connection_for_read(store, session_id)
    if connection is None:
        return {
            "schema_version": SCHEMA_VERSION,
            "source": "agent-host-events.jsonl",
            "session_hash": hashlib.sha256(session_id.encode("utf-8")).hexdigest()[:12],
            "available": False,
            "reason": "events_not_collected",
            "coverage": "unavailable",
            "unit": UNIT,
            "retention": "unknown",
            "otel": "unknown",
            "by_agent": {},
        }
    try:
        if _meta(connection, "foreign_session") == "1":
            return {
                "schema_version": SCHEMA_VERSION,
                "source": "agent-host-events.jsonl",
                "session_hash": hashlib.sha256(session_id.encode("utf-8")).hexdigest()[:12],
                "available": False,
                "reason": "foreign_session",
                "coverage": "unavailable",
                "unit": UNIT,
                "retention": "unknown",
                "otel": "unknown",
                "by_agent": {},
            }

        head_seen = _meta(connection, "head_seen", "-1") == "1"
        history_gap = _meta(connection, "history_gap", "0") == "1"
        tail_pending = _meta(connection, "tail_pending", "0") == "1"
        parse_errors = int(_meta(connection, "parse_errors", "0"))
        missing_ids = int(_meta(connection, "missing_usage_ids", "0"))
        incomplete = int(_meta(connection, "incomplete_usage_records", "0"))
        conflicts = int(_meta(connection, "conflicting_usage_ids", "0"))
        if not head_seen:
            coverage = "truncated" if int(_meta(connection, "offset", "0")) else "partial"
        elif history_gap or tail_pending or parse_errors or missing_ids or incomplete or conflicts:
            coverage = "partial"
        else:
            coverage = "full"

        records = connection.execute(
            "SELECT usage_id, agent_id, source_session_id, credit_status, nano_aiu "
            "FROM usage_records ORDER BY event_timestamp, usage_id"
        ).fetchall()
        agent_rows: dict[str, dict[str, int]] = {}
        known_amounts = 0
        lower_bound = 0
        for record in records:
            amount = record["nano_aiu"]
            if record["credit_status"] != "complete" or amount is None:
                continue
            known_amounts += 1
            lower_bound += int(amount)
            if record["agent_id"]:
                agent = connection.execute(
                    "SELECT agent_name FROM subagents WHERE agent_id = ?", (record["agent_id"],)
                ).fetchone()
                label = str(agent[0]) if agent else "unattributed"
            elif record["source_session_id"] == session_id:
                label = "main"
            else:
                label = "unattributed"
            aggregate = agent_rows.setdefault(label, {"usage_records": 0, "nano_aiu_lower_bound": 0})
            aggregate["usage_records"] += 1
            aggregate["nano_aiu_lower_bound"] += int(amount)

        if coverage == "truncated" and not records:
            coverage = "truncated"
        explicit_verdicts = int(connection.execute("SELECT COUNT(*) FROM hook_decisions").fetchone()[0])
        hook_counts = {
            str(row["hook_type"]): int(row["count"])
            for row in connection.execute(
                "SELECT hook_type, COUNT(*) AS count FROM hook_events "
                "WHERE phase = 'start' AND session_match = 1 GROUP BY hook_type"
            )
        }
        usage_count = len(records)
        available = head_seen or usage_count > 0
        reason = None
        if not available:
            reason = "session_start_missing"
        elif coverage != "full":
            reason = "source_incomplete"
        elif usage_count == 0:
            reason = "no_usage_records"

        result: dict[str, Any] = {
            "schema_version": SCHEMA_VERSION,
            "source": "agent-host-events.jsonl",
            "session_hash": hashlib.sha256(session_id.encode("utf-8")).hexdigest()[:12],
            "available": available,
            "reason": reason,
            "coverage": coverage,
            "unit": UNIT,
            "usage_records": usage_count,
            "duplicate_usage_ids": int(_meta(connection, "duplicate_usage_ids", "0")),
            "missing_usage_ids": missing_ids,
            "incomplete_usage_records": incomplete,
            "conflicting_usage_ids": conflicts,
            "nano_aiu_total": lower_bound
            if coverage == "full" and usage_count and known_amounts == usage_count
            else None,
            "nano_aiu_lower_bound": lower_bound if known_amounts else None,
            "subagent_starts": int(connection.execute("SELECT COUNT(*) FROM subagents").fetchone()[0]),
            "hook_starts": sum(hook_counts.values()),
            "hook_types": hook_counts,
            "explicit_gate_verdicts": explicit_verdicts,
            "hook_success_is_pass": False,
            "by_agent": agent_rows,
            "retention": "unknown",
            "otel": "unknown",
        }
        return result
    finally:
        connection.close()


def receipt(store: Path, session_id: str, timestamp: object) -> dict[str, str]:
    """Report only explicit current-turn decisions; never infer PASS from hook success."""
    target = _timestamp_ms(timestamp)
    if target is None:
        return {"systemMessage": "Copilot turn receipt unavailable: current hook timestamp is unreadable."}
    connection = _connection_for_read(store, session_id)
    if connection is None:
        return {"systemMessage": "Copilot turn receipt unavailable: session events have not been indexed."}
    try:
        connection.execute("BEGIN")
        if _meta(connection, "root_messages_version") != ROOT_MESSAGES_VERSION:
            return {"systemMessage": "Copilot turn receipt unavailable: turn boundary index needs an upgrade."}
        if _meta(connection, "nested_hooks_version") != NESTED_HOOKS_VERSION:
            return {"systemMessage": "Copilot turn receipt unavailable: nested hook index needs an upgrade."}
        if _meta(connection, "nested_identity_conflict", "0") != "0":
            return {"systemMessage": "Copilot turn receipt unavailable: nested agent identity is ambiguous."}
        if any(_meta(connection, key, "0") != "0" for key in ("history_gap", "tail_pending", "parse_errors")):
            return {"systemMessage": "Copilot turn receipt unavailable: session event history is incomplete."}
        current = connection.execute(
            "SELECT invocation_id FROM hook_events WHERE phase = 'start' AND hook_type = 'agentStop' "
            "AND session_match = 1 AND timestamp_ms BETWEEN ? AND ? "
            "ORDER BY ABS(timestamp_ms - ?) LIMIT 1",
            (target - 1000, target + 1000, target),
        ).fetchone()
        if current is None:
            return {"systemMessage": "Copilot turn receipt unavailable: current agentStop is not session-bound."}

        latest_user = connection.execute(
            "SELECT MAX(timestamp_ms) FROM user_messages WHERE timestamp_ms < ?", (target,)
        ).fetchone()
        if not latest_user or latest_user[0] is None:
            return {
                "systemMessage": (
                    "Copilot turn receipt unavailable: the current turn boundary is not present "
                    "in the session event store."
                )
            }
        since = int(latest_user[0])
        rows = connection.execute(
            "SELECT d.hook_type, d.field, d.outcome FROM hook_decisions d "
            "JOIN hook_events e ON e.event_key = d.event_key "
            "JOIN hook_events s ON s.invocation_id = e.invocation_id "
            "WHERE e.phase = 'end' AND s.phase = 'start' AND s.session_match = 1 "
            "AND e.timestamp_ms >= ? AND e.timestamp_ms < ? "
            "ORDER BY e.timestamp_ms, d.hook_type, d.field, d.outcome",
            (since, target),
        ).fetchall()
        if not rows:
            return {
                "systemMessage": (
                    "Copilot turn receipt unavailable: no explicit gate verdict was recorded; "
                    "hook success is not a PASS."
                )
            }

        counts: dict[tuple[str, str, str], int] = {}
        for row in rows:
            key = (_safe_label(row["hook_type"]), str(row["field"]), str(row["outcome"]))
            counts[key] = counts.get(key, 0) + 1
        labels = []
        for (hook_type, field, outcome), count in sorted(counts.items()):
            suffix = f" x{count}" if count > 1 else ""
            labels.append(f"{hook_type} {field} {outcome}{suffix}")
        return {"systemMessage": "Copilot turn findings: " + "; ".join(labels)}
    finally:
        connection.close()


def render_report(result: dict[str, Any]) -> str:
    """Render a valid YAML top-level block using JSON's YAML-compatible flow map."""
    return "copilot_usage: " + json.dumps(result, sort_keys=True, separators=(",", ":"))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--snapshot", action="store_true", help="Incrementally ingest one session's events.")
    mode.add_argument("--report", action="store_true", help="Print a sanitized YAML summary.")
    parser.add_argument("--session-id", required=True)
    parser.add_argument("--store", required=True)
    parser.add_argument("--events-file")
    args = parser.parse_args(argv)

    store = Path(args.store)
    try:
        if args.snapshot:
            if not args.events_file:
                parser.error("--snapshot requires --events-file")
            result = refresh(Path(args.events_file), args.session_id, store)
            print(json.dumps(result, sort_keys=True, separators=(",", ":")))
            return 0
        if args.report:
            print(render_report(summary(store, args.session_id)))
            return 0
    except (OSError, sqlite3.Error, ValueError) as error:
        reason = (
            str(error)
            if str(error)
            in {
                "invalid_session_id",
                "event_path_session_mismatch",
                "session_events_missing",
                "store_session_mismatch",
                "receipt_index_upgrade_required",
                "receipt_index_upgrade_source_changed",
                "receipt_index_version_unsupported",
                "nested_index_upgrade_required",
                "nested_index_upgrade_source_changed",
                "nested_index_version_unsupported",
            }
            else "event_store_unavailable"
        )
        if args.snapshot:
            print(json.dumps({"available": False, "reason": reason}, separators=(",", ":")))
        else:
            print(json.dumps({"systemMessage": f"Copilot telemetry unavailable: {reason}"}))
        return 1


if __name__ == "__main__":
    sys.exit(main())
