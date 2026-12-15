#!/usr/bin/env python3
"""Did the compliance-checker read what it quotes? (issue #286)

#174 recorded a post-flight report that quoted a retro which did not say that,
and stated an `af-env.conf` value the file did not hold -- both produced in a
turn that read nothing. The agent file now forbids it; this is the mechanical
half that #174 left open, run from the compliance-checker's SubagentStop hook.

WHAT IS CHECKED, AND WHY ONLY THIS. Measured 2026-10-19 over 88 real
compliance-checker logs (comment on #286):

  * A -- the return cites `{path}:{line}` and the turn made **no** file-reading
    call at all: 0 of 88. It decides on the absence of evidence, which survives
    the editor's 5000-character truncation of the return, and it is the #174
    failure exactly. This one blocks.
  * B -- a cited path appears in no file-reading call: 5 of 88, and at least 4
    of those were false (URL-encoded names, a file read through
    `grep_search`, instruction files already in context). So B never blocks;
    it is reported as advisory, after URL-decoding.

For Local, the return text comes from `subagent-return.py`; for Copilot, it
must match the exact SubagentStop event. If the return or read attribution
cannot be established, report "not measurable" -- never pass, never fail.

This is the core of the compliance-checker-stop twin pair (#287): the `.ps1`
and `.sh` wrappers only resolve the interpreter and pass stdin through.

Stdlib only, on purpose -- a gate that needs `pip install` stops being run.

Input:   the SubagentStop hook payload on stdin. Copilot-harness payloads --
         camelCase, or the VS Code compatible form with
         `last_assistant_message` -- use the native session store for their
         exact session and agent identity; Local continues to use
         `session_id` and `transcript_path`.
Output:  one JSON object. Local: a nested `block` decision on check A,
         otherwise a `systemMessage` (PASS with any check-B advisory, or not
         measurable). Copilot harness (#587), which honours only top-level
         `decision`/`reason`/`modifiedResponse` on subagentStop: a top-level
         `block` on check A, at most once per checker; otherwise the original
         response with the verdict appended as `modifiedResponse`, so the
         parent receives it. Missing, conflicting or ambiguous native
         evidence is reported as not measurable -- never as PASS.
Exit:    always 0; a hook must never fail the agent for its own blind spot.
"""

from __future__ import annotations

import importlib.util
import json
import os
import re
import sys
from urllib.parse import unquote

from _agentlog import TOOL_CALL_HINT, find_own_log

AGENT = "compliance-checker"

# `{path}:{line}` or `{path}#L{line}` with a file extension -- the citation
# shape the agent file mandates. A bare word with a colon is not a citation.
CITATION = re.compile(r"([\w./\\%-]+\.[A-Za-z0-9]{1,6})(?::|#L)(\d+)")

# Local debug logs use `read_file`/`readFile`; native Copilot events use the
# separately verified `view` tool in copilot_session_events.py.
READ_TOOLS = frozenset({"read_file", "readFile"})

# Copilot harness keys (#587): camelCase from `subagentStop`, and the VS Code
# compatible `SubagentStop` form, documented with `last_assistant_message` and
# `agent_name`. Neither appears in the Local SubagentStop payload.
NATIVE_MARKERS = (
    "sessionId",
    "agentId",
    "agentName",
    "agentType",
    "transcriptPath",
    "last_assistant_message",
    "agent_name",
)
LOCAL_IDENTITY = ("session_id", "agent_id", "transcript_path")
NATIVE_SESSION = ("session_id", "sessionId")
NATIVE_AGENT = ("agent_id", "agentId")
NATIVE_RESPONSE = ("last_assistant_message", "response")
# A checker that already stopped once and still fails is reported, not looped.
NATIVE_MAX_RETRIES = 1


def _return_reader():
    """`subagent-return.py` as a module -- its hyphenated name blocks `import`."""
    here = os.path.dirname(os.path.abspath(__file__))
    spec = importlib.util.spec_from_file_location("subagent_return", os.path.join(here, "subagent-return.py"))
    if spec is None or spec.loader is None:
        return None
    module = importlib.util.module_from_spec(spec)
    try:
        spec.loader.exec_module(module)
    except (OSError, ImportError, SyntaxError):
        return None
    return module


def _session_reader():
    """Load the native Agent Host event reader from the deployed payload."""
    here = os.path.dirname(os.path.abspath(__file__))
    path = os.path.join(here, "..", "..", "scripts", "copilot_session_events.py")
    spec = importlib.util.spec_from_file_location("copilot_session_events", path)
    if spec is None or spec.loader is None:
        return None
    module = importlib.util.module_from_spec(spec)
    try:
        spec.loader.exec_module(module)
    except (OSError, ImportError, SyntaxError):
        return None
    return module


def _name(path: str) -> str:
    """Compare on the decoded, lower-cased file name: the agent cites what it
    saw, and the measured false findings were spelling, not absence."""
    return os.path.basename(unquote(path).replace("\\", "/")).lower()


def reads_in(log: str) -> tuple[int, set[str]]:
    """Number of `read_file` calls in the turn, and the names they read."""
    count = 0
    names: set[str] = set()
    try:
        with open(log, "rb") as handle:
            for raw in handle:
                if TOOL_CALL_HINT not in raw:
                    continue
                try:
                    span = json.loads(raw.decode("utf-8", "replace"))
                except (ValueError, UnicodeDecodeError):
                    continue
                if not isinstance(span, dict) or span.get("type") != "tool_call":
                    continue
                if span.get("name") not in READ_TOOLS:
                    continue
                count += 1
                attrs = span.get("attrs")
                args = attrs.get("args") if isinstance(attrs, dict) else None
                if isinstance(args, str):
                    try:
                        args = json.loads(args)
                    except ValueError:
                        args = None
                if isinstance(args, dict) and isinstance(args.get("filePath"), str):
                    names.add(_name(args["filePath"]))
    except OSError:
        return 0, set()
    return count, names


def citations(text: str) -> set[str]:
    return {_name(m.group(1)) for m in CITATION.finditer(text)}


def _judge_reads(text: str, read_count: int, read_names: set[str]) -> tuple[str, list[str]]:
    cited = citations(text)
    if cited and read_count == 0:
        return "fail", sorted(cited)
    return "pass", sorted(cited - read_names)


def judge(session_dir: str, agent: str = AGENT) -> tuple[str, list[str]]:
    """(`pass` | `fail` | `unavailable`, names) for the newest log of `agent`."""
    reader = _return_reader()
    log = find_own_log(session_dir, agent)
    if reader is None or log is None:
        return "unavailable", []
    status, text = reader.classify(reader.last_response(log))
    if status not in (reader.COMPLETE, reader.TRUNCATED):
        return "unavailable", []
    read_count, read_names = reads_in(log)
    return _judge_reads(text, read_count, read_names)


def _judge_native_reads(payload: dict, session_id: str, agent_id: str, response: str) -> tuple[str, list[str], int]:
    reader = _session_reader()
    if reader is None:
        return "unavailable", [], 0
    events_file = reader.session_events_path(payload)
    if events_file is None:
        return "unavailable", [], 0
    try:
        evidence = reader.checker_stop_evidence(events_file, session_id, agent_id, response)
    except (OSError, ValueError):
        return "unavailable", [], 0
    read_count, read_paths, earlier_stops = evidence
    status, names = _judge_reads(response, read_count, {_name(path) for path in read_paths})
    return status, names, earlier_stops


def is_native(payload: dict) -> bool:
    """Whether a SubagentStop payload comes from the Copilot harness.

    camelCase identity keys mark the ``subagentStop`` registration;
    ``last_assistant_message`` and ``agent_name`` mark its VS Code compatible
    ``SubagentStop`` form. The Local payload carries none of them. A bare
    ``response`` without Local identity is Copilot-shaped too.
    """
    if any(key in payload for key in NATIVE_MARKERS):
        return True
    return "response" in payload and not any(key in payload for key in LOCAL_IDENTITY)


def _native_field(payload: dict, aliases: tuple[str, ...]) -> str | None:
    """One non-empty string across spellings; absent or disagreeing is None."""
    values = [payload[key] for key in aliases if key in payload]
    if not values or any(value != values[0] for value in values):
        return None
    value = values[0]
    return value if isinstance(value, str) and value.strip() else None


def _native_note(response: str | None, text: str) -> str:
    """Report a non-blocking native verdict where the parent receives it.

    Copilot ignores ``systemMessage`` on subagentStop; ``modifiedResponse``
    replaces the result the parent receives, so the original text is kept and
    the verdict appended. Without one agreed original there is nothing safe
    to replace.
    """
    line = f"compliance-checker:Stop -- {text}"
    if response is None:
        return json.dumps({"systemMessage": line})
    return json.dumps({"modifiedResponse": f"{response}\n\n{line}"})


def _block_reason(names: list[str]) -> str:
    return (
        f"Your report quotes file content ({', '.join(names)}) but this turn made no file-reading call. "
        "A quotation without a read is not evidence (#174, #286). "
        "Read each file you cite and quote what it says, or remove the citation."
    )


def native_verdict(payload: dict) -> str:
    """The hook's JSON output for one Copilot-harness SubagentStop payload."""
    identities = [
        payload[key] for key in ("agentName", "agentType", "agent_name", "agent_type") if key in payload
    ]
    if not identities or any(identity != "compliance-checker" for identity in identities):
        return "{}"
    response = _native_field(payload, NATIVE_RESPONSE)
    if payload.get("stop_hook_active") is True or payload.get("stopHookActive") is True:
        return _native_note(
            response, "read check already reported on the first stop; retry not re-blocked and not re-checked"
        )
    session_id = _native_field(payload, NATIVE_SESSION)
    agent_id = _native_field(payload, NATIVE_AGENT)
    if response is None or session_id is None or agent_id is None:
        return _native_note(response, _unmeasured_text("native session, agent or response missing or ambiguous"))
    status, names, earlier_stops = _judge_native_reads(payload, session_id, agent_id, response)
    if status == "fail":
        if earlier_stops >= NATIVE_MAX_RETRIES:
            return _native_note(
                response,
                f"read check FAIL: quotes {', '.join(names)} with no file-reading call after {earlier_stops} earlier "
                "stop(s); not re-blocked -- the quotations are unverified",
            )
        return json.dumps({"decision": "block", "reason": _block_reason(names)})
    if status == "pass":
        note = f" -- ADVISORY: cited but not read via read_file/view: {', '.join(names)}" if names else ""
        return _native_note(response, f"read check PASS{note}")
    return _native_note(response, _unmeasured_text("no readable native read evidence"))


def _message(text: str) -> str:
    return json.dumps({"systemMessage": f"compliance-checker:Stop -- {text}"})


def _unmeasured_text(why: str) -> str:
    return f"read check not measurable ({why}); a report's quotations are unverified, not verified"


def _unmeasured(why: str) -> str:
    return _message(_unmeasured_text(why))


def verdict(payload: dict, mode: str = "") -> str:
    """The hook's JSON output for one SubagentStop payload."""
    if is_native(payload):
        return "{}" if mode == "--local-only" else native_verdict(payload)
    if mode == "--native-only":
        return "{}"
    if payload.get("stop_hook_active") is True or payload.get("stopHookActive") is True:
        # The retry a block demanded must not be blocked again (#298).
        return _message("read check already reported on the first stop; not re-blocking the retry")
    sid = payload.get("session_id")
    transcript = payload.get("transcript_path")
    if not isinstance(sid, str) or not isinstance(transcript, str) or not sid or not transcript:
        return _unmeasured("no session in hook input")
    # <ws>/GitHub.copilot-chat/transcripts/<sid>.jsonl -> .../debug-logs/<sid>
    session_dir = os.path.join(os.path.dirname(os.path.dirname(transcript)), "debug-logs", sid)
    if not os.path.isdir(session_dir):
        return _unmeasured("no debug log for this session")
    status, names = judge(session_dir)
    if status == "fail":
        block = {"hookEventName": "Stop", "decision": "block", "reason": _block_reason(names)}
        return json.dumps({"hookSpecificOutput": block})
    if status == "pass":
        note = f" -- ADVISORY: cited but not read via read_file: {', '.join(names)}" if names else ""
        return _message(f"read check PASS{note}")
    return _unmeasured("no readable return")


def main() -> int:
    try:
        payload = json.loads(sys.stdin.buffer.read().decode("utf-8-sig") or "{}")
    except ValueError:
        payload = {}
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    print(verdict(payload if isinstance(payload, dict) else {}, mode))
    return 0


if __name__ == "__main__":
    sys.exit(main())
