"""Session scratch directory with an audited, ownership-bound delete (#560).

`block-dangerous` hard-denies recursive deletes everywhere. That is right for
project trees, but it also left every throwaway fixture an agent made under the
OS temp directory behind for good. This module gives each session one
disposable directory and exactly one sanctioned way to delete inside it.

Four commands, one module, so the PowerShell and bash hooks cannot disagree:

  init       SessionStart. Creates `<temp>/af-scratch/<key>/` for AF_SCRATCH_SESSION,
             moves session directories idle longer than SCRATCH_RETENTION_DAYS to
             the trash, purges trash older than SCRATCH_TRASH_HOURS and warns
             above SCRATCH_WARN_MB. Prints one context line, or nothing.
  link       SubagentStart. Reads the payload on stdin and records that the
             subagent (`agent_id`) belongs to the spawning session, because the
             subagent's own PreToolUse carries its `agent_id` as `session_id`.
  authorize  PreToolUse. Reads AF_SCRATCH_COMMAND, AF_SCRATCH_SESSION and
             AF_SCRATCH_AGENT. Prints nothing unless the command is exactly
             `python <this file> remove <absolute path>`; then prints an allow
             or a deny verdict.
  remove P   Run by the agent. Validates P again and moves it to the trash.

The agent never chooses the scope. The root is fixed, the key is a hash of the
host session id that only the hooks see, and the agent supplies a path and
nothing else. `authorize` binds that path to the caller's own session directory;
`remove` re-checks everything except the session, which it cannot know, so a
manual run is still confined to the scratch root. Every outcome is appended to
`.github/logs/scratch-audit.jsonl`, outside the scratch root, so a delete cannot
remove its own record.

Role scoping is defence in depth only: a subagent's PreToolUse payload carries a
host-set `agent_type`, a main-agent payload carries none (#447). Containment is
the boundary, for every caller.
"""

from __future__ import annotations

import contextlib
import hashlib
import json
import os
import re
import shutil
import stat
import sys
import tempfile
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path

KEY_LEN = 16
KEY_RE = re.compile(rf"[0-9a-f]{{{KEY_LEN}}}\Z")
TRASH = ".trash"
MARKER = ".af-session"
LINKS = ".links"
MAX_LINK_DEPTH = 4
WRITE_ROLES = frozenset({"implementer", "test-writer", "refactorer", "coordinator"})
SCRATCH_DEFAULTS = {"SCRATCH_RETENTION_DAYS": 7, "SCRATCH_TRASH_HOURS": 24, "SCRATCH_WARN_MB": 1000}
# Bounds the SessionStart walk: the hook shares a 15 s budget (#588).
WALK_LIMIT = 50_000
STAMP = "%Y%m%dT%H%M%SZ"

SCRIPT = Path(__file__).resolve()
AUDIT = SCRIPT.parents[3] / ".github" / "logs" / "scratch-audit.jsonl"

# `python <script> remove <arg>` and nothing else: no second statement, no
# redirect, no expansion. `$`, backtick and `%` expand inside double quotes in
# PowerShell, bash or cmd, so they are refused in every spelling of the argument.
_ARG = r"""(?:"(?P<dq>[^"$`%]+)"|'(?P<sq>[^'$`%]+)'|(?P<bare>[^\s"'$`%;|&<>(){}]+))"""
_SCRIPT_ARG = r"""(?:"(?P<sdq>[^"$`%]+)"|'(?P<ssq>[^'$`%]+)'|(?P<sbare>[^\s"'$`%;|&<>(){}]+))"""
EXACT = re.compile(
    r"\A\s*(?:&\s*)?(?:python3?|py)(?:\.exe)?\s+" + _SCRIPT_ARG + r"\s+remove\s+" + _ARG + r"\s*\Z",
    re.IGNORECASE,
)


class ScratchError(Exception):
    """A path that this module refuses to touch, with the reason."""


def scratch_root() -> Path:
    return Path(tempfile.gettempdir()) / "af-scratch"


def session_key(session_id: str) -> str:
    return hashlib.sha256(session_id.encode("utf-8")).hexdigest()[:KEY_LEN]


def owner_key(session_id: str) -> str:
    """Scratch key of the top-level session a (possibly nested) subagent runs under.

    A subagent's PreToolUse carries its own `agent_id` as `session_id`, not the
    parent's (probe of 2026-12-18, #560). `link` records child -> parent at
    SubagentStart; this follows that chain.
    """
    key = session_key(session_id)
    links = scratch_root() / LINKS
    for _ in range(MAX_LINK_DEPTH):
        try:
            parent = (links / key).read_text(encoding="ascii").strip()
        except (OSError, UnicodeDecodeError):
            break
        if not KEY_RE.fullmatch(parent) or parent == key:
            break
        key = parent
    return key


def link(payload: dict[str, object]) -> None:
    """SubagentStart: map the subagent's key to the key of the session that spawned it.

    Measured Copilot-harness payload (2026-12-18): `sessionId` (camelCase) and
    `parent_agent_id` name the parent, `agent_id` the subagent; no `session_id`.
    """
    parent = str(payload.get("parent_agent_id") or payload.get("session_id") or payload.get("sessionId") or "")
    child = str(payload.get("agent_id") or "")
    if not parent or not child or parent == child:
        return
    root = scratch_root()
    if _is_link(root):
        return
    links = root / LINKS
    links.mkdir(parents=True, exist_ok=True)
    (links / session_key(child)).write_text(session_key(parent), encoding="ascii")


def _canon(p: str | Path) -> str:
    return os.path.normcase(os.path.abspath(str(p)))


def _is_link(p: Path) -> bool:
    """Symlink, junction or any other reparse point; never follows it."""
    try:
        st = os.lstat(p)
    except OSError:
        return False
    if stat.S_ISLNK(st.st_mode):
        return True
    attrs = getattr(st, "st_file_attributes", 0)
    return bool(attrs & getattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT", 0x400))


def _conf() -> dict[str, int]:
    values = dict(SCRATCH_DEFAULTS)
    conf = os.environ.get("AF_CONF_RESOLVED", "")
    if not conf or not os.path.isfile(conf):
        return values
    with open(conf, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            key, sep, raw = line.strip().partition("=")
            if sep and key in values:
                with contextlib.suppress(ValueError):
                    values[key] = max(0, int(raw.strip()))
    return values


def audit(record: dict[str, object]) -> None:
    record = {"ts": datetime.now(timezone.utc).isoformat(timespec="seconds"), **record}
    try:
        AUDIT.parent.mkdir(parents=True, exist_ok=True)
        with open(AUDIT, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(record, ensure_ascii=False) + "\n")
    except OSError:
        pass


def _walk(path: Path, limit: int = WALK_LIMIT) -> tuple[int, int]:
    """(files, bytes) under path. Raises ScratchError on a link, a `.git` entry or the limit."""
    if path.name == ".git":
        raise ScratchError(f"'{path}' is a .git entry")
    if not path.is_dir():
        return 1, os.lstat(path).st_size
    files = size = seen = 0
    stack = [path]
    while stack:
        current = stack.pop()
        with os.scandir(current) as it:
            for entry in it:
                seen += 1
                if seen > limit:
                    raise ScratchError(f"'{path}' has more than {limit} entries")
                child = Path(entry.path)
                if entry.name == ".git":
                    raise ScratchError(f"'{child}' is a .git entry: this looks like a repository")
                if _is_link(child):
                    raise ScratchError(f"'{child}' is a symlink, junction or mount point")
                if entry.is_dir(follow_symlinks=False):
                    stack.append(child)
                else:
                    files += 1
                    size += entry.stat(follow_symlinks=False).st_size
    return files, size


def resolve_target(raw: str, root: Path) -> tuple[str, Path]:
    """Validate an agent-supplied path; return (session key, canonical path).

    The path must be absolute, free of wildcards and `..`, link-free from the
    root down, and lie strictly below a session directory. The session directory
    itself, the trash and the root are never targets.
    """
    if not raw or not os.path.isabs(raw):
        raise ScratchError("the path must be absolute")
    if any(c in raw for c in "*?[]"):
        raise ScratchError("wildcards are not accepted")
    if ".." in re.split(r"[\\/]+", raw):
        raise ScratchError("'..' segments are not accepted")
    if _is_link(root):
        raise ScratchError(f"the scratch root '{root}' is itself a link")
    # Canonical on both sides: %TEMP% may be an 8.3 short name. A link below the
    # root resolves out of it here, or is caught by the per-component walk below.
    root = Path(os.path.realpath(root))
    real = os.path.realpath(raw)
    if not _canon(real).startswith(_canon(root) + os.sep):
        raise ScratchError(f"the path is not inside the scratch root '{root}'")
    parts = Path(os.path.relpath(real, root)).parts
    if len(parts) < 2 or not KEY_RE.fullmatch(parts[0].lower()):
        raise ScratchError("only content inside a session directory can be removed, never the directory itself")
    key = parts[0].lower()
    # Walk the path as given, bottom-up to the root: realpath has already
    # followed any link, so only the unresolved spelling still shows one.
    probe = Path(os.path.abspath(raw))
    while _canon(os.path.realpath(probe)) != _canon(root):
        if _is_link(probe):
            raise ScratchError(f"'{probe}' is a symlink, junction or mount point")
        if probe.parent == probe:
            break
        probe = probe.parent
    if parts[1:] == (MARKER,):
        raise ScratchError("the session marker is not removable")
    return key, Path(real)


def _scratch_verdict(decision: str, reason: str) -> str:
    return json.dumps(
        {
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": decision,
                "permissionDecisionReason": reason,
            }
        }
    )


def authorize(command: str, session_id: str, agent: str, cwd: str) -> str:
    """Verdict JSON for an exact `remove` invocation, '' for anything else."""
    m = EXACT.match(command or "")
    if not m:
        return ""
    script = m.group("sdq") or m.group("ssq") or m.group("sbare")
    script_path = script if os.path.isabs(script) else os.path.join(cwd or os.getcwd(), script)
    if _canon(os.path.realpath(script_path)) != _canon(SCRIPT):
        # Some other file of that name: not the reviewed command, so no opinion.
        return ""
    raw = m.group("dq") or m.group("sq") or m.group("bare")
    entry: dict[str, object] = {"event": "authorize", "agent": agent or "main", "path": raw}
    tail = " Scratch deletes are limited to your own session directory (#560)."
    if agent and agent not in WRITE_ROLES:
        entry.update(outcome="denied", reason="role")
        audit(entry)
        return _scratch_verdict(
            "deny",
            f"Policy hard-deny: agent '{agent}' may not delete scratch content; "
            f"only {', '.join(sorted(WRITE_ROLES))} may.{tail}",
        )
    if not session_id:
        entry.update(outcome="denied", reason="no-session")
        audit(entry)
        return _scratch_verdict(
            "deny", f"Policy hard-deny: the payload carries no session id, so the session directory is unknown.{tail}"
        )
    own = owner_key(session_id)
    entry["session"] = own
    if own != session_key(session_id):
        entry["via"] = session_key(session_id)
    try:
        key, _ = resolve_target(raw, scratch_root())
    except ScratchError as exc:
        entry.update(outcome="denied", reason=str(exc))
        audit(entry)
        return _scratch_verdict("deny", f"Policy hard-deny: {exc}.{tail}")
    if key != own:
        entry.update(outcome="denied", reason="foreign-session")
        audit(entry)
        return _scratch_verdict(
            "deny", f"Policy hard-deny: the path belongs to another session's scratch directory.{tail}"
        )
    entry["outcome"] = "allowed"
    audit(entry)
    return _scratch_verdict("allow", "Scratch delete inside this session's own directory (#560); soft delete, audited.")


def _trash_name(key: str, name: str) -> str:
    stamp = datetime.now(timezone.utc).strftime(STAMP)
    return f"{stamp}-{key}-{uuid.uuid4().hex[:6]}-{name}"


def remove(raw: str) -> int:
    root = scratch_root()
    entry: dict[str, object] = {"event": "remove", "path": raw}
    try:
        key, target = resolve_target(raw, root)
        entry["session"] = key
        if not os.path.lexists(target):
            raise ScratchError("the path does not exist")
        files, size = _walk(target)
        trash = Path(os.path.realpath(root)) / TRASH
        trash.mkdir(parents=True, exist_ok=True)
        dest = trash / _trash_name(key, target.name)
        os.replace(target, dest)
    except (ScratchError, OSError) as exc:
        entry.update(outcome="refused", reason=str(exc))
        audit(entry)
        print(f"af-scratch: refused: {exc}", file=sys.stderr)
        return 1
    entry.update(outcome="trashed", files=files, bytes=size, trash=dest.name)
    audit(entry)
    hours = _conf()["SCRATCH_TRASH_HOURS"]
    print(f"af-scratch: moved {files} file(s), {size} bytes to the trash; purged after {hours} h.")
    return 0


def _rmtree(path: Path) -> None:
    def _retry(func, p, _exc):  # noqa: ANN001 - shutil callback signature
        os.chmod(p, stat.S_IWRITE)
        func(p)

    if path.is_dir() and not _is_link(path):
        if sys.version_info >= (3, 12):
            shutil.rmtree(path, onexc=_retry)
        else:
            shutil.rmtree(path, onerror=_retry)
    else:
        os.chmod(path, stat.S_IWRITE)
        os.unlink(path)


def _age(path: Path) -> float:
    newest = os.lstat(path).st_mtime
    marker = path / MARKER
    if marker.exists():
        newest = max(newest, os.lstat(marker).st_mtime)
    return datetime.now(timezone.utc).timestamp() - newest


def init(session_id: str) -> str:
    root = scratch_root()
    conf = _conf()
    notes: list[str] = []
    if _is_link(root):
        return f"AF WARNING: scratch root '{root}' is a symlink or junction; no scratch directory was created (#560)."
    own = session_key(session_id) if session_id else ""
    root.mkdir(parents=True, exist_ok=True)
    root = Path(os.path.realpath(root))
    trash = root / TRASH

    retired = skipped = 0
    for child in root.iterdir():
        if not KEY_RE.fullmatch(child.name) or child.name == own or _is_link(child):
            continue
        try:
            if _age(child) < conf["SCRATCH_RETENTION_DAYS"] * 86400:
                continue
            files, size = _walk(child)
            trash.mkdir(exist_ok=True)
            dest = trash / _trash_name(child.name, "session")
            os.replace(child, dest)
            retired += 1
            audit(
                {
                    "event": "retention",
                    "session": child.name,
                    "outcome": "trashed",
                    "files": files,
                    "bytes": size,
                    "trash": dest.name,
                }
            )
        except (ScratchError, OSError) as exc:
            skipped += 1
            audit({"event": "retention", "session": child.name, "outcome": "skipped", "reason": str(exc)})

    links = root / LINKS
    if links.is_dir() and not _is_link(links):
        horizon = datetime.now(timezone.utc).timestamp() - conf["SCRATCH_RETENTION_DAYS"] * 86400
        for item in links.iterdir():
            with contextlib.suppress(OSError):
                if item.is_file() and os.lstat(item).st_mtime < horizon:
                    item.unlink()

    purged = 0
    if trash.is_dir():
        cutoff = datetime.now(timezone.utc) - timedelta(hours=conf["SCRATCH_TRASH_HOURS"])
        for item in trash.iterdir():
            try:
                stamp = datetime.strptime(item.name[: len("YYYYmmddTHHMMSSZ")], STAMP).replace(tzinfo=timezone.utc)
            except ValueError:
                continue
            if stamp > cutoff:
                continue
            try:
                files, size = _walk(item)
                _rmtree(item)
                purged += 1
                audit({"event": "purge", "trash": item.name, "outcome": "deleted", "files": files, "bytes": size})
            except (ScratchError, OSError) as exc:
                skipped += 1
                audit({"event": "purge", "trash": item.name, "outcome": "skipped", "reason": str(exc)})

    total = 0
    seen = 0
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if not _is_link(Path(dirpath) / d)]
        for name in filenames:
            seen += 1
            with contextlib.suppress(OSError):
                total += os.lstat(os.path.join(dirpath, name)).st_size
        if seen > WALK_LIMIT:
            break
    if total > conf["SCRATCH_WARN_MB"] * 1024 * 1024:
        notes.append(
            f"AF WARNING: scratch root holds {total // (1024 * 1024)} MB, "
            f"above SCRATCH_WARN_MB={conf['SCRATCH_WARN_MB']}"
        )
    if skipped:
        notes.append(
            f"AF WARNING: {skipped} scratch item(s) could not be cleaned automatically "
            "(link, .git or error); see .github/logs/scratch-audit.jsonl"
        )
    if retired or purged:
        notes.append(f"scratch cleanup: {retired} session dir(s) to trash, {purged} trash item(s) purged")

    if own:
        mine = root / own
        mine.mkdir(exist_ok=True)
        (mine / MARKER).touch()
        rel = SCRIPT.relative_to(SCRIPT.parents[3]).as_posix()
        notes.insert(
            0,
            f"Scratch dir: {mine} -- delete inside it only with: "
            f"python {rel} remove <absolute path> (soft delete, audited, #560)",
        )
    return " | ".join(notes)


def main(argv: list[str]) -> int:
    if not argv:
        print("usage: af-scratch.py init | authorize | remove <absolute path>", file=sys.stderr)
        return 2
    cmd = argv[0]
    if cmd == "remove":
        if len(argv) != 2:
            print("usage: af-scratch.py remove <absolute path>", file=sys.stderr)
            return 2
        return remove(argv[1])
    try:
        if cmd == "link":
            with contextlib.suppress(ValueError):
                payload = json.loads(sys.stdin.read() or "{}")
                if isinstance(payload, dict):
                    link(payload)
            return 0
        if cmd == "init":
            out = init(os.environ.get("AF_SCRATCH_SESSION", ""))
        elif cmd == "authorize":
            out = authorize(
                os.environ.get("AF_SCRATCH_COMMAND", ""),
                os.environ.get("AF_SCRATCH_SESSION", ""),
                os.environ.get("AF_SCRATCH_AGENT", ""),
                os.environ.get("AF_SCRATCH_CWD", ""),
            )
        else:
            print(f"af-scratch: unknown command '{cmd}'", file=sys.stderr)
            return 2
    except Exception:  # noqa: BLE001 - a hook helper must degrade to silence, never block
        return 0
    if out:
        print(out)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
