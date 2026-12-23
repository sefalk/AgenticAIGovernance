#!/usr/bin/env python3
"""Are the tier models ones Copilot actually serves? (#421)

VS Code greys out an unknown `model:` entry ("Unknown model ... will be
ignored") but reports it as neither error nor warning, so no agent sees it, and
a tier whose every entry is unknown silently falls back to the picker model.

Copilot Chat writes its `/models` catalogue to `models.json` in each debug-log
session directory (needs `github.copilot.chat.agentDebugLog.fileLogging.enabled`).
This compares the effective tier lists -- the project's `AF_MODEL_TIER_*`
override, else the framework's `AF_MODEL_DEFAULT_*` (#418) -- against the newest
copy. The catalogue is a snapshot from the last time Copilot Chat loaded it, so
"unknown" is a finding and "known" is not a guarantee; its age is always shown.

Runtime IDs vs Local display names (#617): a catalogue entry has a runtime ID
(`id`, e.g. `claude-sonnet-5.5`) and a display name (`name`, e.g.
`Claude Sonnet 5.5`). Copilot resolves a pin by its runtime ID; VS Code Local
also accepts the display name, optionally with a vendor suffix
(`Claude Sonnet 5.5 (copilot)`). A tier entry is matched as-is against the IDs
first, then -- vendor suffix stripped -- against the display names. A display-name
match still passes, but prints a `HINT` naming the runtime ID from that same
catalogue entry: display names resolved under Copilot when #556 measured them,
but the runtime ID is Copilot's documented format.
Only chat entries count -- an embeddings model is never a valid tier model.

Exit: 0 all known, 1 unknown model(s), 2 no catalogue (not checked -- never a pass).
Hints never change the exit code. Stdlib only.
"""

# copilot:generated | coordinator | 2026-10-20

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import sys
import time
from pathlib import Path

TIERS = ("PREMIUM", "BALANCED", "EFFICIENT")
VENDOR = re.compile(r"\s*\([^()]*\)\s*$")


def _env_value(path: Path | None, key: str) -> str:
    if path is None or not path.is_file():
        return ""
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        if line.startswith(key + "="):
            return line.split("=", 1)[1].strip()
    return ""


def tier_models(source_env: Path | None, target_env: Path | None) -> dict[str, list[str]]:
    out = {}
    for tier in TIERS:
        raw = _env_value(target_env, f"AF_MODEL_TIER_{tier}") or _env_value(source_env, f"AF_MODEL_DEFAULT_{tier}")
        out[tier] = [m.strip() for m in raw.split(",") if m.strip()]
    return out


def discover_catalogue() -> Path | None:
    """The newest models.json, found the way the cost analysis finds it."""
    explicit = os.environ.get("AF_MODELS_JSON")
    if explicit:
        return Path(explicit)
    here = Path(__file__).resolve().parent / "analyze-copilot-usage.py"
    spec = importlib.util.spec_from_file_location("analyze_copilot_usage", here)
    if spec is None or spec.loader is None:
        return None
    module = importlib.util.module_from_spec(spec)
    # @dataclass in that module looks itself up in sys.modules.
    sys.modules[spec.name] = module
    try:
        spec.loader.exec_module(module)
    except (OSError, ImportError, SyntaxError, AttributeError):
        return None
    return module.discover_models_json(None)


def _is_chat(entry: object) -> bool:
    return isinstance(entry, dict) and (entry.get("capabilities") or {}).get("type") == "chat"


def catalogue_index(path: Path) -> tuple[set[str], dict[str, str | None]]:
    """Read the runtime IDs and display names of the catalogue's chat models.

    Args:
        path: a Copilot `models.json`, either a bare list or `{"data": [...]}`.

    Returns:
        The set of runtime IDs (entries without a string `id` are skipped), and
        a map from display name to the runtime ID of the same entry (`None` when
        that entry has no `id`). When several chat entries share a display name,
        the first entry with an `id` wins. Non-chat entries appear in neither.

    Raises:
        OSError: the file cannot be read.
        ValueError: the file is not valid JSON.
    """
    entries = json.loads(path.read_text(encoding="utf-8"))
    if isinstance(entries, dict):
        entries = entries.get("data", [])
    ids: set[str] = set()
    names: dict[str, str | None] = {}
    for entry in filter(_is_chat, entries):
        model_id = entry.get("id") if isinstance(entry.get("id"), str) else None
        if model_id:
            ids.add(model_id)
        name = entry.get("name")
        if isinstance(name, str) and names.get(name) is None:
            names[name] = model_id
    return ids, names


def _hint(model: str, model_id: str | None) -> str:
    if model_id is None:
        return f"  HINT    '{model}' is a Local display name; its runtime ID is unknown (catalogue entry has no id)"
    return f"  HINT    '{model}' is a Local display name; Copilot expects runtime ID '{model_id}'"


def _review(tiers: dict[str, list[str]], ids: set[str], names: dict[str, str | None]) -> tuple[list[str], list[str]]:
    """Split the tier entries into WARN lines (unknown) and HINT lines (display names)."""
    warns: list[str] = []
    hints: list[str] = []
    for tier, models in tiers.items():
        for model in models:
            if model in ids:
                continue
            name = VENDOR.sub("", model)
            if name in names:
                hints.append(_hint(model, names[name]))
            else:
                warns.append(f"  WARN    unknown model '{model}' in tier {tier} -- Copilot will ignore it")
    return warns, hints


def check(source_env: Path | None, target_env: Path | None, models_json: Path | None) -> tuple[int, list[str]]:
    """Compare the effective tier lists with the Copilot catalogue.

    Args:
        source_env: framework af-env.conf (`AF_MODEL_DEFAULT_*`).
        target_env: project af-env.conf (`AF_MODEL_TIER_*` overrides).
        models_json: the catalogue, or None when none was found.

    Returns:
        The exit code (0 all known, 1 unknown model(s), 2 not checked) and the
        report lines. Display-name entries add HINT lines but never change the code.
    """
    if models_json is None or not models_json.is_file():
        return 2, [
            "  NOTE    tier models not checked -- no Copilot models.json found"
            " (enable github.copilot.chat.agentDebugLog.fileLogging.enabled)"
        ]
    try:
        ids, names = catalogue_index(models_json)
    except (OSError, ValueError):
        return 2, [f"  NOTE    tier models not checked -- unreadable catalogue {models_json}"]
    age_h = (time.time() - models_json.stat().st_mtime) / 3600
    source = f"catalogue {models_json} ({age_h:.0f} h old)"
    warns, hints = _review(tier_models(source_env, target_env), ids, names)
    if warns:
        return 1, [*warns, *hints, f"          {source}"]
    return 0, [*hints, f"  OK      every tier model is in the {source}"]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--source-env", type=Path, help="framework af-env.conf (AF_MODEL_DEFAULT_*)")
    parser.add_argument("--target-env", type=Path, help="project af-env.conf (AF_MODEL_TIER_*)")
    parser.add_argument("--models-json", type=Path, help="catalogue; default: $AF_MODELS_JSON, else the newest copy")
    args = parser.parse_args()
    code, lines = check(args.source_env, args.target_env, args.models_json or discover_catalogue())
    print("\n".join(lines))
    return code


if __name__ == "__main__":
    sys.exit(main())
