"""AF deploy logic for the MCP PoC — a parity port of ``deploy.ps1`` / ``deploy.sh``.

Provides version status, the 3-way dry-run classification (including agent
model-tier resolution), and the guarded write path (apply with backups,
re-baseline, resolved-write, conflict diff, backup pruning). Covers both the
``.github/`` payload and manifest ``[vscode]`` files (deployed to ``.vscode/``).

Hash format matches the PowerShell deploy: SHA-256, uppercase hex. Tier files
are hashed over their resolved UTF-8 (no BOM) bytes, exactly like
``Get-StringHashUpper`` in ``deploy.ps1``. Path keys are normalized to forward
slashes so a baseline written by either the ``.ps1`` (Windows, backslashes) or
``.sh`` (POSIX, forward slashes) deploy compares consistently.
"""

from __future__ import annotations

import difflib
import hashlib
import importlib.util
import os
import re
import shutil
import subprocess
import tempfile
import time
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path

_TIER_TOKEN_RE = re.compile(r"__AF_TIER_(PREMIUM|BALANCED|EFFICIENT)__")


def _norm(rel: str) -> str:
    """Normalize a relative path key to forward slashes."""
    return rel.replace("\\", "/")


def get_af_env_value(af_env_path: Path, key: str) -> str:
    """Return the value of ``key`` in the target af-env.conf, or ''."""
    if not af_env_path.is_file():
        return ""
    pattern = re.compile(r"^\s*" + re.escape(key) + r"=(.*)$")
    for line in af_env_path.read_text(encoding="utf-8", errors="replace").splitlines():
        m = pattern.match(line)
        if m:
            return m.group(1).strip()
    return ""


def _tier_models(tier: str, af_env_path: Path, default_af_env: Path | None) -> list[str]:
    """Project override (target ``AF_MODEL_TIER_*``), else the framework default
    (``AF_MODEL_DEFAULT_*`` in the SOURCE af-env.conf, its only home -- #418)."""
    val = get_af_env_value(af_env_path, f"AF_MODEL_TIER_{tier}")
    if not val and default_af_env is not None:
        val = get_af_env_value(default_af_env, f"AF_MODEL_DEFAULT_{tier}")
    models = [m.strip() for m in val.split(",") if m.strip()]
    if not models:
        raise ValueError(f"no model list for tier {tier}: set AF_MODEL_DEFAULT_{tier} in the framework af-env.conf")
    return models


EFFORT_VALUES = ("low", "medium", "high", "xhigh", "max")
_OWN_EFFORT_RE = re.compile(r"(?m)^reasoning-effort:")


def _tier_effort(tier: str, af_env_path: Path, default_af_env: Path | None) -> str:
    """Project ``AF_EFFORT_TIER_*``, else framework ``AF_EFFORT_DEFAULT_*``; '' = inherit (#557)."""
    key = f"AF_EFFORT_TIER_{tier}"
    val = get_af_env_value(af_env_path, key)
    if not val and default_af_env is not None:
        key = f"AF_EFFORT_DEFAULT_{tier}"
        val = get_af_env_value(default_af_env, key)
    if val == "inherit":
        return ""
    if val and val not in EFFORT_VALUES:
        raise ValueError(
            f"{key}={val} is not a reasoning effort; use one of {', '.join(EFFORT_VALUES)}, inherit, or leave it blank"
        )
    return val


def resolve_tier_tokens(text: str, af_env_path: Path, default_af_env: Path | None = None) -> str:
    """Replace ``model: __AF_TIER_X__`` lines with the resolved model list.

    Byte-compatible with ``deploy.ps1`` Resolve-TierTokens: preserves the file's
    dominant newline, emits a single ``model: X`` for one entry or a YAML array
    for several, and never consumes the line break (lookahead). A
    ``reasoning-effort:`` line follows when the tier has one and the agent does
    not declare its own (#557).
    """
    nl = "\r\n" if "\r\n" in text else "\n"
    own_effort = bool(_OWN_EFFORT_RE.search(text))
    for tier in ("PREMIUM", "BALANCED", "EFFICIENT"):
        token = f"__AF_TIER_{tier}__"
        if token not in text:
            continue
        models = _tier_models(tier, af_env_path, default_af_env)
        effort = _tier_effort(tier, af_env_path, default_af_env)
        repl = f"model: {models[0]}" if len(models) <= 1 else "model:" + "".join(f"{nl}  - {m}" for m in models)
        if effort and not own_effort:
            repl += f"{nl}reasoning-effort: {effort}"
        pattern = re.compile(r"(?m)^model:[ \t]*" + re.escape(token) + r"[ \t]*(?=\r?\n|$)")
        text = pattern.sub(lambda _m, r=repl: r, text)
    return text


def _sha256_upper_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest().upper()


def file_hash(path: Path) -> str:
    """SHA-256 (uppercase) of raw file bytes — matches PowerShell Get-FileHash."""
    return _sha256_upper_bytes(path.read_bytes())


def _canonicalize_text(text: str) -> str:
    """Strip a leading UTF-8 BOM and normalize all line endings to LF."""
    if text.startswith("\ufeff"):
        text = text[1:]
    return text.replace("\r\n", "\n").replace("\r", "\n")


def resolved_source_bytes(path: Path, af_env_path: Path, default_af_env: Path | None = None) -> bytes:
    """The canonical bytes that would be deployed.

    Canonical = UTF-8 without BOM, LF line endings, with agent model-tier tokens
    resolved. Non-UTF-8 (binary) content is returned untouched. Canonicalizing
    here (not just for tier files) makes the deployed bytes byte-identical
    regardless of the source's EOL/BOM, so the two deploy paths (this and
    ``deploy.ps1``/``deploy.sh``) never disagree on otherwise-equal files.
    """
    raw = path.read_bytes()
    try:
        text = raw.decode("utf-8-sig")  # strips a leading UTF-8 BOM if present
    except UnicodeDecodeError:
        return raw  # binary -- never touch
    text = _canonicalize_text(text)
    if _TIER_TOKEN_RE.search(text):
        text = resolve_tier_tokens(text, af_env_path, default_af_env)
    return text.encode("utf-8")


_MANAGED_REGION_RE = re.compile(
    r"(?P<start>^[^\n]*AF:MANAGED:(?P<name>[\w.\-]+):START[^\n]*\n)"
    r"(?P<body>.*?)"
    r"(?P<end>^[^\n]*AF:MANAGED:(?P=name):END[^\n]*$)",
    re.MULTILINE | re.DOTALL,
)


def strip_managed_regions(text: str) -> str:
    """Empty every ``AF:MANAGED`` region body (keep the marker lines).

    Used for classification hashing so project-owned region content never counts
    as a framework change.
    """
    return _MANAGED_REGION_RE.sub(lambda m: m.group("start") + m.group("end"), text)


def _managed_region_bodies(text: str) -> dict[str, str]:
    return {m.group("name"): m.group("body") for m in _MANAGED_REGION_RE.finditer(text)}


def merge_managed_regions(base_text: str, overlay_text: str) -> str:
    """Return ``base_text`` with each region body replaced by ``overlay_text``'s
    same-named region body (transplant project content onto the framework base)."""
    overlay = _managed_region_bodies(overlay_text)

    def _repl(m: re.Match) -> str:
        body = overlay.get(m.group("name"), m.group("body"))
        return m.group("start") + body + m.group("end")

    return _MANAGED_REGION_RE.sub(_repl, base_text)


def _strip_bytes(data: bytes) -> bytes:
    """UTF-8 text with managed regions emptied; binary/region-less bytes unchanged."""
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return data
    stripped = strip_managed_regions(text)
    return stripped.encode("utf-8") if stripped != text else data


def _merge_target_regions(data: bytes, target: Path) -> bytes:
    """Transplant the existing target's managed-region content onto the framework
    base so project-owned regions survive an UPDATE. No-op without regions."""
    if not target.is_file():
        return data
    try:
        merged = merge_managed_regions(data.decode("utf-8"), target.read_text(encoding="utf-8"))
    except UnicodeDecodeError:
        return data
    return merged.encode("utf-8")


def source_hash_resolved(path: Path, af_env_path: Path, default_af_env: Path | None = None) -> str:
    """Classification hash of the deployed content: canonical + tier-resolved, with
    managed-region bodies stripped (region content is project-owned, not framework)."""
    return _sha256_upper_bytes(_strip_bytes(resolved_source_bytes(path, af_env_path, default_af_env)))


def _target_classify_hash(path: Path) -> str:
    """Classification hash of a deployed target file (managed regions stripped)."""
    return _sha256_upper_bytes(_strip_bytes(path.read_bytes()))


@dataclass
class Manifest:
    dirs: list[str] = field(default_factory=list)
    root_files: list[str] = field(default_factory=list)
    customizable: set[str] = field(default_factory=set)
    optional: set[str] = field(default_factory=set)
    vscode_files: list[str] = field(default_factory=list)


def parse_manifest(manifest_path: Path) -> Manifest:
    """Parse ``.af-manifest`` (path [ann1, ann2]) into a Manifest.

    Handles ``.github/`` dirs/files and ``[vscode]`` files (deployed to
    ``.vscode/``). Customizable vscode files are keyed ``vscode/<name>`` to match
    the ``.af-hashes`` key scheme used by ``deploy.ps1``.
    """
    m = Manifest()
    dirs: list[str] = []
    files: list[str] = []
    for raw in manifest_path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        annotations: list[str] = []
        entry = line
        am = re.match(r"^(.+?)\s+\[(.+)\]\s*$", line)
        if am:
            entry = am.group(1).strip()
            annotations = [a.strip().lower() for a in am.group(2).split(",")]
        is_vscode = "vscode" in annotations
        entry = _norm(entry)
        if entry.endswith("/"):
            dirs.append(entry.rstrip("/"))
        elif is_vscode:
            m.vscode_files.append(entry)
        else:
            files.append(entry)
        if "optional" in annotations:
            m.optional.add(entry)
        if "customizable" in annotations:
            m.customizable.add(f"vscode/{entry}" if is_vscode else entry)
    m.dirs = dirs
    # Root files = manifest files not inside any manifest directory.
    m.root_files = [f for f in files if not any(f.startswith(d + "/") for d in dirs)]
    return m


def _is_ignored_artifact(p: Path) -> bool:
    """Python bytecode caches regenerate on any hook/script test run and must
    never enter the deploy payload."""
    return "__pycache__" in p.parts or p.suffix in (".pyc", ".pyo")


def git_ignored_files(source_root: Path) -> set[str]:
    """Payload-relative paths git ignores under ``source_root`` (#454), or an empty set.

    Runtime files such as the foreign-work guard's ``.github/logs/.worktree-baseline-*``
    sit next to the payload and are ignored there; they are not payload. Same rule
    as ``source_commit``: only a payload whose ``VERSION`` is tracked is judged, because
    the wheel's copy under ``mcp-deploy/.venv`` is ignored as a whole.
    """

    def git(*args: str) -> subprocess.CompletedProcess[bytes] | None:
        try:
            return subprocess.run(["git", "-C", str(source_root), *args], capture_output=True, timeout=30, check=False)
        except (OSError, subprocess.SubprocessError):
            return None

    tracked = git("ls-files", "--error-unmatch", "--", "VERSION")
    if tracked is None or tracked.returncode != 0:
        return set()
    ignored = git("ls-files", "--others", "--ignored", "--exclude-standard", "-z", "--", ".github", ".vscode")
    if ignored is None or ignored.returncode != 0:
        return set()
    return {p for p in ignored.stdout.decode("utf-8", "surrogateescape").split("\0") if p}


def collect_source_files(source_github: Path, manifest: Manifest) -> list[str]:
    """All deployable .github-relative files (forward-slash keys)."""
    ignored = {p[len(".github/") :] for p in git_ignored_files(source_github.parent) if p.startswith(".github/")}
    rels: list[str] = []
    for d in manifest.dirs:
        src_dir = source_github / d
        if src_dir.is_dir():
            for p in sorted(src_dir.rglob("*")):
                if not p.is_file() or _is_ignored_artifact(p):
                    continue
                rel = _norm(str(p.relative_to(source_github)))
                if rel not in ignored:
                    rels.append(rel)
    for f in manifest.root_files:
        if (source_github / f).is_file():
            rels.append(f)
    return rels


@dataclass
class Unit:
    """One deployable file: its source, target, ``.af-hashes`` key and display path."""

    source: Path
    target: Path
    hash_key: str
    display: str
    is_custom: bool


def collect_units(source_root: Path, target_dir: Path, manifest: Manifest) -> list[Unit]:
    """All deployable units across ``.github/`` and manifest ``[vscode]`` files.

    Missing ``[vscode]`` source files (e.g. ``[optional]``) are silently skipped,
    mirroring ``deploy.ps1``.
    """
    source_github = source_root / ".github"
    target_github = target_dir / ".github"
    units: list[Unit] = [
        Unit(
            source=source_github / rel,
            target=target_github / rel,
            hash_key=rel,
            display=f".github/{rel}",
            is_custom=rel in manifest.customizable,
        )
        for rel in collect_source_files(source_github, manifest)
    ]
    source_vscode = source_root / ".vscode"
    target_vscode = target_dir / ".vscode"
    for f in manifest.vscode_files:
        src = source_vscode / f
        if not src.is_file():
            continue
        units.append(
            Unit(
                source=src,
                target=target_vscode / f,
                hash_key=f"vscode/{f}",
                display=f".vscode/{f}",
                is_custom=f"vscode/{f}" in manifest.customizable,
            )
        )
    return units


def read_baseline_hashes(target_github: Path) -> dict[str, str]:
    """Read ``.af-hashes`` into {normalized-key: HASH}."""
    hashes: dict[str, str] = {}
    hf = target_github / ".af-hashes"
    if hf.is_file():
        for line in hf.read_text(encoding="utf-8").splitlines():
            m = re.match(r"^([^#=]+)=(.+)$", line)
            if m:
                hashes[_norm(m.group(1).strip())] = m.group(2).strip()
    return hashes


def resolve_source_root(package_dir: Path | None = None) -> Path:
    """Resolve the framework payload root.

    Resolution order: the ``AF_SOURCE_ROOT`` env override (dev / tests), then a
    hash-pinned remote payload (``AF_PAYLOAD_URL`` + ``AF_PAYLOAD_SHA256``,
    governance mode), then a ``payload/`` directory bundled next to the package
    (installed wheel), then the in-repo flavor directory (source checkout).

    Parameters
    ----------
    package_dir:
        Directory of the installed package; defaults to this module's directory.
        Injectable for testing.

    Returns
    -------
    Path
        The resolved payload root (contains ``VERSION`` and ``.github/``).

    Raises
    ------
    ValueError
        If ``AF_PAYLOAD_URL`` is set without a mandatory ``AF_PAYLOAD_SHA256`` pin.
    """
    env = os.environ.get("AF_SOURCE_ROOT")
    if env:
        return Path(env).resolve()
    url = os.environ.get("AF_PAYLOAD_URL")
    if url:
        sha = os.environ.get("AF_PAYLOAD_SHA256")
        if not sha:
            raise ValueError(
                "AF_PAYLOAD_URL is set but AF_PAYLOAD_SHA256 is missing — refusing to fetch an unpinned payload."
            )
        from . import remote_payload

        cache = Path(os.environ.get("AF_PAYLOAD_CACHE") or (Path.home() / ".cache" / "af-deploy-mcp"))
        return remote_payload.fetch_payload(url, sha, cache)
    pkg = (package_dir or Path(__file__).resolve().parent).resolve()
    bundled = pkg / "payload"
    if (bundled / "VERSION").is_file():
        return bundled
    # Dev mode: the flavor directory two levels above the package (…/mcp-deploy/pkg).
    return pkg.parents[1]


def validate_payload(root: Path) -> str | None:
    """Return an error message if ``root`` is not a valid payload, else ``None``."""
    if not (root / "VERSION").is_file():
        return f"Payload invalid: VERSION not found under {root}"
    if not (root / ".github" / ".af-manifest").is_file():
        return f"Payload invalid: .github/.af-manifest not found under {root}"
    return None


def read_version(source_root: Path) -> str:
    vf = source_root / "VERSION"
    return vf.read_text(encoding="utf-8").strip() if vf.is_file() else ""


def _deployed_field(target_dir: Path, key: str) -> str:
    vf = target_dir / ".github" / ".af-version"
    if not vf.is_file():
        return ""
    for line in vf.read_text(encoding="utf-8").splitlines():
        m = re.match(rf"^\s*{key}:\s*(.+)$", line)
        if m:
            return m.group(1).strip()
    return ""


def read_deployed_version(target_dir: Path) -> str:
    return _deployed_field(target_dir, "version")


def read_deployed_commit(target_dir: Path) -> str:
    return _deployed_field(target_dir, "commit")


def source_commit(source_root: Path) -> str:
    """Commit the payload is read from: ``<sha12>``, ``<sha12>-dirty``, or ``""``.

    VERSION moves only at a release cut, so the commit is what identifies a
    deploy between releases (#426). Only a payload whose ``VERSION`` is tracked
    has one: the wheel's copy under ``mcp-deploy/.venv`` sits inside the
    framework checkout, and that checkout's HEAD is not where the copy came
    from. Untracked files do not count as dirty -- the payload is what git
    tracks.
    """

    def git(*args: str) -> subprocess.CompletedProcess[str] | None:
        try:
            return subprocess.run(
                ["git", "-C", str(source_root), *args], capture_output=True, text=True, timeout=30, check=False
            )
        except (OSError, subprocess.SubprocessError):
            return None

    tracked = git("ls-files", "--error-unmatch", "--", "VERSION")
    if tracked is None or tracked.returncode != 0:
        return bundled_commit(source_root)
    head = git("rev-parse", "--short=12", "HEAD")
    if head is None or head.returncode != 0 or not head.stdout.strip():
        return ""
    sha = head.stdout.strip()
    dirty = git("status", "--porcelain", "--untracked-files=no", "--", ".")
    return f"{sha}-dirty" if dirty is not None and dirty.stdout.strip() else sha


_COMMIT_STAMP = re.compile(r"^[0-9a-f]{12}(-dirty)?$")


def bundled_commit(source_root: Path) -> str:
    """The commit ``hatch_build.py`` stamped into a wheel's payload, or ``""`` (#429)."""
    stamp = source_root / "SOURCE_COMMIT"
    if not stamp.is_file():
        return ""
    value = stamp.read_text(encoding="utf-8", errors="replace").strip()
    return value if _COMMIT_STAMP.match(value) else ""


def repository_version(package_dir: Path | None = None) -> str:
    """VERSION of the source checkout this package sits in, or ``""`` if it sits in none.

    A wheel carries its payload as a copy taken at build time, so from inside it
    the repository is invisible. When the package runs from a checkout instead
    (editable install, or a direct run from source) the flavor directory two
    levels up *is* that repository and the two versions can be compared.
    """
    pkg = (package_dir or Path(__file__).resolve().parent).resolve()
    if len(pkg.parents) < 2:
        return ""
    vf = pkg.parents[1] / "VERSION"
    return vf.read_text(encoding="utf-8").strip() if vf.is_file() else ""


def payload_origin(source_root: Path, package_dir: Path | None = None) -> str:
    """Which branch of :func:`resolve_source_root` produced ``source_root``."""
    if os.environ.get("AF_SOURCE_ROOT"):
        return "env-override"
    if os.environ.get("AF_PAYLOAD_URL"):
        return "remote-pinned"
    pkg = (package_dir or Path(__file__).resolve().parent).resolve()
    if source_root == (pkg / "payload").resolve():
        return "bundled"
    return "in-repo"


def status(source_root: Path, target_dir: Path, package_dir: Path | None = None) -> dict:
    """Version comparison between the served payload and the target.

    Also reports whether the payload *being served* is itself behind the
    repository it was built from. A bundled payload cannot notice that the
    repository moved on, so without this a deploy reports success while
    shipping a version older than the fix it was run to deliver (#236).

    When both sides carry a commit, the commits decide: VERSION moves only at
    a release cut, so two deploys between releases share a version (#426).
    """
    src_v = read_version(source_root)
    dep_v = read_deployed_version(target_dir)
    src_c = source_commit(source_root)
    dep_c = read_deployed_commit(target_dir)
    if not dep_v:
        state = "not-deployed"
    elif src_c and dep_c:
        state = "up-to-date" if src_c == dep_c else "stale"
    elif dep_v == src_v:
        state = "up-to-date"
    else:
        state = "stale"

    origin = payload_origin(source_root, package_dir)
    repo_v = repository_version(package_dir) if origin == "bundled" else ""
    note = ""
    if origin != "bundled":
        payload_state = "not-applicable"
    elif not repo_v:
        payload_state = "unverifiable"
        note = (
            "The payload is a copy bundled into the installed wheel and no source checkout is "
            "visible from it, so whether it is current cannot be determined here. Rebuild and "
            "reinstall the wheel after a release cut."
        )
    elif repo_v == src_v:
        payload_state = "current"
    else:
        payload_state = "behind-repository"
        note = (
            f"The bundled payload is version {src_v} while the repository it was built from is at "
            f"{repo_v}. Rebuild and reinstall the wheel: until then this tool deploys the older "
            f"payload, and the target will read as up-to-date at the wrong version."
        )

    result = {
        "source_version": src_v,
        "deployed_version": dep_v,
        "source_commit": src_c,
        "deployed_commit": dep_c,
        "state": state,
        "payload_origin": origin,
        "payload_state": payload_state,
    }
    if repo_v:
        result["repository_version"] = repo_v
    if note:
        result["payload_note"] = note
    return result


# 3-way classification identical to deploy.ps1 Publish-SingleFile.
def _classify(is_custom: bool, src_h: str, tgt_h: str | None, baseline: str | None, has_baseline: bool) -> str:
    if tgt_h is None:
        return "CREATE"
    if src_h == tgt_h:
        return "UNCHANGED"
    if baseline:
        af_changed = src_h != baseline
        proj_changed = tgt_h != baseline
        # A customizable file still equal to its baseline was never customized,
        # so it takes the update like any other file (#106).
        if is_custom and proj_changed:
            return "CONFLICT" if af_changed else "PRESERVE"
        if af_changed and not proj_changed:
            return "UPDATE"
        if not af_changed and proj_changed:
            return "PRESERVE"
        return "CONFLICT"
    if has_baseline:
        return "PROTECT" if is_custom else "UPDATE"
    return "PROTECT" if is_custom else "CONFLICT"


def _is_deactivated_skill_unit(hash_key: str, target_github: Path) -> bool:
    """True if ``hash_key`` is an active-by-default skill file the project has
    deactivated by moving it to ``skills/_available/{name}/``.

    Measure #3: ``/af-curate-skills`` deactivates a skill by *moving* its folder
    into ``_available/`` rather than deleting it. When the framework still ships
    ``skills/{name}/`` but the target has ``skills/_available/{name}/``, the deploy
    treats the framework files as DEACTIVATED (suppressed) instead of re-CREATE-ing
    them on every run.
    """
    parts = _norm(hash_key).split("/")
    if len(parts) < 3 or parts[0] != "skills" or parts[1] == "_available":
        return False
    return (target_github / "skills" / "_available" / parts[1]).is_dir()


def _available_unit(u: Unit, target_github: Path) -> Unit:
    """The ``skills/_available/{name}/`` copy a deactivated skill unit is deployed to.

    Skipping it froze the copy at the version it was moved in, so re-activation
    restored a stale skill (#384). It is classified like any other file instead.
    """
    rel = "skills/_available/" + _norm(u.hash_key)[len("skills/") :]
    return Unit(
        source=u.source, target=target_github / rel, hash_key=rel, display=f".github/{rel}", is_custom=u.is_custom
    )


def _target_hash(target: Path) -> str | None:
    return _target_classify_hash(target) if target.is_file() else None


def _activated_unit(u: Unit, target_github: Path) -> Unit | None:
    """The ``skills/{name}/`` copy an activated library skill is deployed to, or None.

    Activation moves a skill out of ``skills/_available/``, and recreating it there
    left every activated skill twice while the active copy never got a fix (#110).
    The mirror of ``_available_unit`` (#384).
    """
    parts = _norm(u.hash_key).split("/")
    if len(parts) < 4 or parts[0] != "skills" or parts[1] != "_available":
        return None
    if not (target_github / "skills" / parts[2]).is_dir():
        return None
    rel = "skills/" + "/".join(parts[2:])
    return Unit(
        source=u.source, target=target_github / rel, hash_key=rel, display=f".github/{rel}", is_custom=u.is_custom
    )


def _effective_key(u: Unit, target_github: Path) -> str:
    active = _activated_unit(u, target_github)
    return active.hash_key if active is not None else u.hash_key


# ── Baseline content store and 3-way merge (#105) ───────────────────────────────
# ``.af-hashes`` records only hashes, so a file both sides changed was withheld
# whole: the common ancestor a merge needs was gone. The store keeps the bytes
# behind each recorded hash, named by that hash, so an object is verified before
# it is trusted. It is gitignored; without it a file stays CONFLICT, as before.

_STORE = ".af-baseline"


def _store_put(target_github: Path, data: bytes) -> None:
    store = target_github / _STORE
    obj = store / _sha256_upper_bytes(data)
    if not obj.is_file():
        _write_bytes(obj, data)
    ignore = store / ".gitignore"
    if not ignore.is_file():
        ignore.write_bytes(b"*\n")


def _store_get(target_github: Path, digest: str) -> bytes | None:
    obj = target_github / _STORE / digest
    if not obj.is_file():
        return None
    data = obj.read_bytes()
    return data if _sha256_upper_bytes(data) == digest else None


def _store_prune(target_github: Path, hashes: dict[str, str]) -> None:
    store = target_github / _STORE
    if not store.is_dir():
        return
    keep = set(hashes.values())
    for obj in store.iterdir():
        if obj.is_file() and obj.name != ".gitignore" and obj.name not in keep:
            obj.unlink()


def _git_merge(base: bytes, ours: bytes, theirs: bytes) -> bytes | None:
    """A clean ``git merge-file`` of three UTF-8 texts, or None on overlap, binary or no git."""
    git = shutil.which("git")
    if git is None:
        return None
    try:
        for data in (base, ours, theirs):
            data.decode("utf-8")
    except UnicodeDecodeError:
        return None
    with tempfile.TemporaryDirectory() as tmp:
        paths = []
        for name, data in (("ours", ours), ("base", base), ("theirs", theirs)):
            path = Path(tmp) / name
            path.write_bytes(data)
            paths.append(str(path))
        try:
            proc = subprocess.run([git, "merge-file", "-p", *paths], capture_output=True, timeout=30, check=False)
        except (OSError, subprocess.TimeoutExpired):
            return None
    return proc.stdout if proc.returncode == 0 else None


def _three_way(u: Unit, data: bytes, baseline_h: str | None, target_github: Path) -> bytes | None:
    """The bytes to deploy for a both-sides change that merges cleanly, else None.

    All three inputs are canonical LF with managed regions emptied, the form the
    hashes are taken over: a CRLF target fed in as-is conflicts on every line
    (#105). The project's region bodies are transplanted back afterwards.
    """
    if u.is_custom or not baseline_h or not u.target.is_file():
        return None
    base = _store_get(target_github, baseline_h)
    if base is None:
        return None
    try:
        ours = _canonicalize_text(u.target.read_bytes().decode("utf-8"))
    except UnicodeDecodeError:
        return None
    merged = _git_merge(base, _strip_bytes(ours.encode("utf-8")), _strip_bytes(data))
    if merged is None:
        return None
    return merge_managed_regions(merged.decode("utf-8"), ours).encode("utf-8")


def dry_run(source_root: Path, target_dir: Path) -> dict:
    """Classify every deployable file (read-only). Mirrors the deploy dry-run."""
    target_github = target_dir / ".github"
    target_af_env = target_github / "af-env.conf"
    manifest = parse_manifest(source_root / ".github" / ".af-manifest")
    baseline = read_baseline_hashes(target_github)
    has_baseline = len(baseline) > 0
    units = collect_units(source_root, target_dir, manifest)

    results: list[dict] = []
    counts: dict[str, int] = {}
    for u in units:
        data = resolved_source_bytes(u.source, target_af_env, source_root / ".github" / "af-env.conf")
        src_h = _sha256_upper_bytes(_strip_bytes(data))
        moved_from = None
        active = _activated_unit(u, target_github)
        if active is not None:
            counts["ACTIVATED"] = counts.get("ACTIVATED", 0) + 1
            results.append({"path": u.display, "classification": "ACTIVATED", "customizable": u.is_custom})
            moved_from, u = u.hash_key, active
        # A moved file keeps the baseline of the key it was moved from.
        base_h = baseline.get(u.hash_key) or (baseline.get(moved_from) if moved_from else None)
        cls = _classify(u.is_custom, src_h, _target_hash(u.target), base_h, has_baseline)
        if cls == "CREATE" and _is_deactivated_skill_unit(u.hash_key, target_github):
            counts["DEACTIVATED"] = counts.get("DEACTIVATED", 0) + 1
            results.append({"path": u.display, "classification": "DEACTIVATED", "customizable": u.is_custom})
            u = _available_unit(u, target_github)
            base_h = baseline.get(u.hash_key)
            cls = _classify(u.is_custom, src_h, _target_hash(u.target), base_h, has_baseline)
        if cls == "CONFLICT" and _three_way(u, data, base_h, target_github) is not None:
            cls = "MERGE"
        counts[cls] = counts.get(cls, 0) + 1
        results.append({"path": u.display, "classification": cls, "customizable": u.is_custom})

    return {
        "source_version": read_version(source_root),
        "deployed_version": read_deployed_version(target_dir),
        "total_files": len(units),
        "counts": counts,
        "files": results,
        "backup_ignore": backup_ignore_state(target_dir),
    }


# ── Backup ignore rule (#609) ───────────────────────────────────────────────
# Conflict backups are deploy scratch, never source. Left untracked, git status
# lists every file in them, and the foreign guard reported a pruned folder as
# 131 discarded paths. Twin of deploy.ps1 Add-BackupIgnoreRule.

BACKUP_IGNORE_RULE = ".af-backup-*/"


def backup_ignore_state(target_dir: Path) -> str:
    """``present`` if a rule ignores backup folders, ``missing`` if not, ``not-git`` outside a work tree."""
    try:
        inside = subprocess.run(
            ["git", "-C", str(target_dir), "rev-parse", "--is-inside-work-tree"],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
        if inside.returncode != 0:
            return "not-git"
        probe = subprocess.run(
            ["git", "-C", str(target_dir), "check-ignore", "-q", "--no-index", "--", ".af-backup-00000000000000/probe"],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return "not-git"
    return "present" if probe.returncode == 0 else "missing"


def ensure_backup_ignore(target_dir: Path) -> str:
    """Append ``.af-backup-*/`` to the target's .gitignore when no rule covers it; returns the state."""
    state = backup_ignore_state(target_dir)
    if state != "missing":
        return state
    ignore = target_dir / ".gitignore"
    existing = ignore.read_bytes() if ignore.is_file() else b""
    eol = b"\r\n" if b"\r\n" in existing else b"\n"
    prefix = eol if existing and not existing.endswith(b"\n") else b""
    with ignore.open("ab") as f:
        f.write(prefix + b"# AF deploy conflict backups (#609)" + eol + BACKUP_IGNORE_RULE.encode() + eol)
    return "added"


# ── Write path (Phase 1) ────────────────────────────────────────────────────
# All writes stay under the target's ``.github/``, plus the one .gitignore rule
# above; existing files are backed up
# before overwrite; CONFLICT / PROTECT / PRESERVE files, and [customizable] files
# the project changed, are never written by ``apply``.


def _write_bytes(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)


def _write_hashes(target_github: Path, hashes: dict[str, str], version: str) -> None:
    lines = [
        "# AF deployment baseline hashes",
        f"# Updated: {datetime.now().isoformat(timespec='seconds')}",
        f"# Version: {version}",
    ]
    lines += [f"{k}={hashes[k]}" for k in sorted(hashes)]
    _write_bytes(target_github / ".af-hashes", ("\n".join(lines) + "\n").encode("utf-8"))


def _write_version(target_dir: Path, version: str, commit: str = "") -> None:
    content = f"version: {version}\ndeployed: {datetime.now().isoformat(timespec='seconds')}\nsource: mcp:af-deploy\n"
    if commit:
        content += f"commit: {commit}\n"
    _write_bytes(target_dir / ".github" / ".af-version", content.encode("utf-8"))


def _safe_join(base: Path, rel: str) -> Path:
    """Join ``rel`` under ``base``, refusing any path traversal outside ``base``."""
    base = base.resolve()
    target = (base / rel).resolve()
    if base != target and base not in target.parents:
        raise ValueError(f"Refused: '{rel}' resolves outside the workspace.")
    return target


def apply(source_root: Path, target_dir: Path) -> dict:
    """Apply CREATE/UPDATE/MERGE files only. Backs up first; skips everything else.

    Read-only classes (CONFLICT / PROTECT / PRESERVE / UNCHANGED) are never
    written. Returns applied/merged/skipped lists and the backup directory.
    """
    source_github = source_root / ".github"
    target_github = target_dir / ".github"
    target_af_env = target_github / "af-env.conf"
    manifest = parse_manifest(source_github / ".af-manifest")
    baseline = read_baseline_hashes(target_github)
    has_baseline = len(baseline) > 0
    deployed: dict[str, str] = dict(baseline)
    version = read_version(source_root)
    backup_ignore = ensure_backup_ignore(target_dir)

    backup_dir = target_dir / f".af-backup-{datetime.now():%Y%m%d%H%M%S}"
    applied: list[str] = []
    merged: list[str] = []
    skipped: list[dict] = []
    made_backup = False

    for u in collect_units(source_root, target_dir, manifest):
        data = resolved_source_bytes(u.source, target_af_env, source_github / "af-env.conf")
        src_h = _sha256_upper_bytes(_strip_bytes(data))
        moved_from = None
        active = _activated_unit(u, target_github)
        if active is not None:
            skipped.append({"path": u.display, "classification": "ACTIVATED"})
            moved_from, u = u.hash_key, active
        base_h = baseline.get(u.hash_key) or (baseline.get(moved_from) if moved_from else None)
        cls = _classify(u.is_custom, src_h, _target_hash(u.target), base_h, has_baseline)
        if cls == "CREATE" and _is_deactivated_skill_unit(u.hash_key, target_github):
            skipped.append({"path": u.display, "classification": "DEACTIVATED"})
            u = _available_unit(u, target_github)
            base_h = baseline.get(u.hash_key)
            cls = _classify(u.is_custom, src_h, _target_hash(u.target), base_h, has_baseline)
        merge = _three_way(u, data, base_h, target_github) if cls == "CONFLICT" else None
        if merge is not None:
            cls = "MERGE"
        if cls in ("CREATE", "UPDATE", "MERGE"):
            if u.target.is_file():
                bpath = backup_dir / u.display
                bpath.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(u.target, bpath)
                made_backup = True
            _write_bytes(u.target, merge if merge is not None else _merge_target_regions(data, u.target))
            deployed[u.hash_key] = src_h
            _store_put(target_github, _strip_bytes(data))
            applied.append(u.display)
            if merge is not None:
                merged.append(u.display)
        elif cls == "UNCHANGED":
            deployed[u.hash_key] = src_h
            _store_put(target_github, _strip_bytes(data))
        else:
            skipped.append({"path": u.display, "classification": cls})
        # The moved-from key outlives the move only while a stale duplicate is on
        # disk, so that list_orphans can still find and prune it. Its baseline moves
        # to the active key, or a skipped CONFLICT reads as new-in-AF next run.
        if moved_from and not (target_github / moved_from).is_file():
            carried = deployed.pop(moved_from, None)
            if carried and u.hash_key not in deployed:
                deployed[u.hash_key] = carried

    _write_hashes(target_github, deployed, version)
    _store_prune(target_github, deployed)
    _write_version(target_dir, version, source_commit(source_root))
    return {
        "version": version,
        "applied_count": len(applied),
        "applied": applied,
        "merged": merged,
        "skipped": skipped,
        "backup_dir": str(backup_dir) if made_backup else None,
        "backup_ignore": backup_ignore,
        "model_check": model_check(source_root, target_af_env),
        "test_log_plugin": test_log_plugin_note(target_dir),
        "af_command": af_command_note(target_dir),
        "harness": list(HARNESS_NOTE),
    }


TEST_LOG_PLUGIN_NOTE = [
    "  NOTE    runTests / Test Explorer runs are not logged -- load the af_test_log plugin (#180):",
    '          pyproject.toml [tool.pytest.ini_options]: pythonpath = [".github/scripts"], addopts = "-p af_test_log"',
]


def test_log_plugin_note(target_dir: Path) -> list[str]:
    """The note a Python project gets while its pyproject.toml does not load the plugin."""
    pyproject = target_dir / "pyproject.toml"
    if not pyproject.is_file() or "af_test_log" in pyproject.read_text(encoding="utf-8", errors="replace"):
        return []
    return list(TEST_LOG_PLUGIN_NOTE)


HARNESS_NOTE = [
    "  NOTE    AF supports the VS Code Local harness only: in the Copilot harness its hooks and guards",
    "          are unverified (#443, #447). Pick Local in the chat's session target.",
]

AF_COMMAND_NOTE = [
    "  NOTE    af-command is not registered -- argument-bearing script runs have no route (#445, #60):",
    '          add "af-command": {"type": "stdio", "command": "<venv>/Scripts/af-command-mcp.exe"} under',
    "          servers in workspace .mcp.json (Copilot), .vscode/mcp.json, or",
    "          settings.mcp.servers in your .code-workspace",
    "          (a user-level registration is not visible from here)",
]

# The agent files reference `af-command/...`, so the key decides; JSONC rules out a parser.
_AF_COMMAND_KEY = re.compile(r'"af-command"\s*:\s*\{')


def af_command_note(target_dir: Path) -> list[str]:
    """The note a project gets while no file it is likely opened with registers af-command."""
    candidates = [target_dir / ".mcp.json", target_dir / ".vscode" / "mcp.json"]
    candidates += sorted(target_dir.glob("*.code-workspace")) + sorted(target_dir.parent.glob("*.code-workspace"))
    for path in candidates:
        if path.is_file() and _AF_COMMAND_KEY.search(path.read_text(encoding="utf-8", errors="replace")):
            return []
    return list(AF_COMMAND_NOTE)


def model_check(source_root: Path, target_af_env: Path) -> dict:
    """Tier models vs Copilot's catalogue (#421), via the payload's own checker
    so all three deploy paths share one implementation. Advisory, never fatal."""
    script = source_root / ".github" / "scripts" / "check-model-tiers.py"
    spec = importlib.util.spec_from_file_location("check_model_tiers", script)
    if not script.is_file() or spec is None or spec.loader is None:
        return {"exit": 2, "lines": ["  NOTE    tier models not checked -- check-model-tiers.py missing"]}
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    code, lines = module.check(source_root / ".github" / "af-env.conf", target_af_env, module.discover_catalogue())
    return {"exit": code, "lines": lines}


def update_hashes(source_root: Path, target_dir: Path) -> dict:
    """Re-baseline ``.af-hashes`` to the current resolved source (mirror -UpdateHashes)."""
    target_github = target_dir / ".github"
    target_af_env = target_github / "af-env.conf"
    manifest = parse_manifest(source_root / ".github" / ".af-manifest")
    version = read_version(source_root)
    hashes: dict[str, str] = {}
    for u in collect_units(source_root, target_dir, manifest):
        stripped = _strip_bytes(resolved_source_bytes(u.source, target_af_env, source_root / ".github" / "af-env.conf"))
        hashes[u.hash_key] = _sha256_upper_bytes(stripped)
        _store_put(target_github, stripped)
    _write_hashes(target_github, hashes, version)
    _store_prune(target_github, hashes)
    return {"entries": len(hashes), "version": version}


def write_resolved(target_dir: Path, rel: str, content: str) -> dict:
    """Write agent-merged content to a ``.github/`` (or ``.vscode/``) file.

    Workspace-scoped: paths escaping the target tree are refused. A bare path is
    ``.github``-relative; a ``.vscode/`` prefix targets the ``.vscode/`` tree.
    """
    p = _norm(rel)
    if p.startswith(".vscode/"):
        base, sub, prefix = target_dir / ".vscode", p[len(".vscode/") :], ".vscode"
    else:
        sub = p[len(".github/") :] if p.startswith(".github/") else p
        base, prefix = target_dir / ".github", ".github"
    path = _safe_join(base, sub)
    data = _canonicalize_text(content).encode("utf-8")
    _write_bytes(path, data)
    return {"path": f"{prefix}/{sub}", "bytes": len(data)}


def _resolve_pair(source_root: Path, target_dir: Path, path: str) -> tuple[Path, Path, str]:
    """Map a deploy path to (source_file, target_file, display).

    ``.vscode/``-prefixed paths map to the ``.vscode/`` trees; everything else is
    ``.github``-relative (an optional ``.github/`` prefix is accepted).
    """
    p = _norm(path)
    if p.startswith(".vscode/"):
        rel = p[len(".vscode/") :]
        return source_root / ".vscode" / rel, target_dir / ".vscode" / rel, f".vscode/{rel}"
    rel = p[len(".github/") :] if p.startswith(".github/") else p
    return source_root / ".github" / rel, target_dir / ".github" / rel, f".github/{rel}"


def conflict_diff(source_root: Path, target_dir: Path, path: str) -> str:
    """Unified diff between the deployed file (project) and the resolved source.

    ``path`` may be ``.github``-relative (default) or carry a ``.vscode/`` prefix.
    """
    src_path, tgt_path, display = _resolve_pair(source_root, target_dir, path)
    target_af_env = target_dir / ".github" / "af-env.conf"
    src_text = (
        resolved_source_bytes(src_path, target_af_env, source_root / ".github" / "af-env.conf").decode(
            "utf-8", "replace"
        )
        if src_path.is_file()
        else ""
    )
    tgt_text = tgt_path.read_text(encoding="utf-8", errors="replace") if tgt_path.is_file() else ""
    return "".join(
        difflib.unified_diff(
            tgt_text.splitlines(keepends=True),
            src_text.splitlines(keepends=True),
            fromfile=f"project/{display}",
            tofile=f"framework/{display}",
        )
    )


def prune_backups(target_dir: Path, days: int) -> dict:
    """Remove ``.af-backup-*`` directories older than ``days``."""
    removed: list[str] = []
    if days > 0:
        cutoff = time.time() - days * 86400
        for p in sorted(target_dir.glob(".af-backup-*")):
            if p.is_dir() and p.stat().st_mtime < cutoff:
                shutil.rmtree(p, ignore_errors=True)
                removed.append(p.name)
    return {"removed": removed}


# ── Orphan detection (framework files left behind by a manifest change) ──────
# An orphan is a path recorded in the target ``.af-hashes`` baseline (so it was
# delivered by a previous deploy) that is no longer a current deployable unit
# — e.g. after a rename or a manifest removal — and still exists on disk.
# Project-created files are never orphans: they are not in the baseline. The
# deploy scripts never remove these; this closes that gap safely.


def _orphan_paths(target_dir: Path, key: str) -> tuple[Path, str]:
    """Map a baseline key to its on-disk path and display path."""
    if key.startswith("vscode/"):
        rel = key[len("vscode/") :]
        return target_dir / ".vscode" / rel, f".vscode/{rel}"
    return target_dir / ".github" / key, f".github/{key}"


def list_orphans(source_root: Path, target_dir: Path) -> list[dict]:
    """List baselined framework files that are no longer deployable and still on disk."""
    target_github = target_dir / ".github"
    manifest = parse_manifest(source_root / ".github" / ".af-manifest")
    current = {_effective_key(u, target_github) for u in collect_units(source_root, target_dir, manifest)}
    baseline = read_baseline_hashes(target_github)
    orphans: list[dict] = []
    for key in sorted(baseline):
        if key in current:
            continue
        disk, display = _orphan_paths(target_dir, key)
        if disk.is_file():
            orphans.append({"path": display, "key": key})
    return orphans


def prune_orphans(source_root: Path, target_dir: Path) -> dict:
    """Back up and delete orphaned framework files, then drop them from ``.af-hashes``."""
    orphans = list_orphans(source_root, target_dir)
    if not orphans:
        return {"removed": [], "backup_dir": None}
    target_github = target_dir / ".github"
    backup_dir = target_dir / f".af-backup-{datetime.now():%Y%m%d%H%M%S}"
    removed: list[str] = []
    for orphan in orphans:
        disk, _ = _orphan_paths(target_dir, orphan["key"])
        bpath = backup_dir / orphan["path"]
        bpath.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(disk, bpath)
        disk.unlink()
        removed.append(orphan["path"])
    orphan_keys = {orphan["key"] for orphan in orphans}
    remaining = {k: v for k, v in read_baseline_hashes(target_github).items() if k not in orphan_keys}
    _write_hashes(target_github, remaining, read_version(source_root))
    return {"removed": removed, "backup_dir": str(backup_dir)}
