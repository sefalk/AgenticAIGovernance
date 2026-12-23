"""Tier model defaults have exactly one home: the framework's af-env.conf (#418).

The line-up used to live in three hardcoded copies (`deploy.ps1`, `deploy.sh`,
`deploy_core.py`), so every model change touched three scripts and two tests.
Now the framework's own `af-env.conf` carries `AF_MODEL_DEFAULT_*`, every deploy
path reads it from the SOURCE payload, and a project overrides a tier with
`AF_MODEL_TIER_*` in its own copy (blank = framework default).
"""

# copilot:generated | coordinator | 2026-10-20
# copilot:modified | test-writer | 2026-12-23 | #617 runtime-ID defaults, no ID literals in deploy paths, § 3a drift test

from __future__ import annotations

import fnmatch
import re
from pathlib import Path

import pytest

from af_deploy_mcp import deploy_core

FLAVOR = Path(__file__).resolve().parents[2]
SOURCE_ENV = FLAVOR / ".github" / "af-env.conf"
AGENTS_DIR = FLAVOR / ".github" / "agents"
ORCHESTRATION_SKILL = FLAVOR / ".github" / "skills" / "tdd-orchestration" / "SKILL.md"
TIERS = ("PREMIUM", "BALANCED", "EFFICIENT")
PLANNER = "---\nname: planner\nmodel: __AF_TIER_BALANCED__\n---\n"

# The Claude 4.x line and older is no longer offered in Copilot (owner, 2026-10-20).
# Entries are runtime IDs (#617), e.g. `claude-opus-5.5`, not display names.
WITHDRAWN = re.compile(r"claude-(opus|sonnet|haiku)-[1-4]([.-]|$)")
RUNTIME_ID = re.compile(r"^[a-z0-9][a-z0-9.\-]*$")
MODEL_ID_LITERAL = re.compile(r"(claude-|gpt-)", re.IGNORECASE)
TIER_TOKEN = re.compile(r"^model:\s*__AF_TIER_(PREMIUM|BALANCED|EFFICIENT)__\s*$", re.MULTILINE)


def _defaults() -> dict[str, list[str]]:
    out = {}
    for tier in TIERS:
        raw = deploy_core.get_af_env_value(SOURCE_ENV, f"AF_MODEL_DEFAULT_{tier}")
        out[tier] = [m.strip() for m in raw.split(",") if m.strip()]
    return out


def test_framework_config_carries_a_default_for_every_tier():
    assert all(_defaults()[t] for t in TIERS), _defaults()


def test_no_default_names_a_withdrawn_model():
    for tier, models in _defaults().items():
        stale = [m for m in models if WITHDRAWN.search(m.lower())]
        assert not stale, f"{tier}: {stale}"


@pytest.mark.parametrize(
    "model",
    ["claude-opus-4.1", "claude-sonnet-4", "claude-haiku-3-5", "claude-sonnet-4-5"],
)
def test_withdrawn_pattern_matches_old_runtime_ids(model):
    assert WITHDRAWN.search(model)


@pytest.mark.parametrize("model", ["claude-opus-5.5", "claude-sonnet-5.5", "claude-haiku-5.5", "gpt-6-luna"])
def test_withdrawn_pattern_spares_current_runtime_ids(model):
    assert not WITHDRAWN.search(model)


def test_every_default_entry_is_a_runtime_id():
    bad = {t: [m for m in models if not RUNTIME_ID.match(m)] for t, models in _defaults().items()}
    assert not any(bad.values()), f"display names or malformed IDs: {bad}"


@pytest.mark.parametrize("entry", ["Claude Opus 5.5 (copilot)", "gpt 6", "Opus", "-lead", "a(b)"])
def test_runtime_id_pattern_rejects_display_names(entry):
    assert not RUNTIME_ID.match(entry)


@pytest.mark.parametrize("script", ["deploy.ps1", "deploy.sh", "mcp-deploy/af_deploy_mcp/deploy_core.py"])
def test_no_deploy_path_hardcodes_a_model(script):
    text = (FLAVOR / script).read_text(encoding="utf-8")
    assert "(copilot)" not in text
    assert not MODEL_ID_LITERAL.search(text)
    assert "AF_MODEL_DEFAULT_" in text


def test_blank_project_tier_takes_the_framework_default(tmp_path):
    target = tmp_path / "af-env.conf"
    target.write_text("AF_MODEL_TIER_BALANCED=\n", encoding="utf-8")
    resolved = deploy_core.resolve_tier_tokens(PLANNER, target, SOURCE_ENV)
    assert resolved == (
        "---\nname: planner\nmodel:\n"
        + "".join(f"  - {m}\n" for m in _defaults()["BALANCED"])
        + "reasoning-effort: medium\n---\n"
    )


def test_project_tier_overrides_the_default(tmp_path):
    target = tmp_path / "af-env.conf"
    target.write_text("AF_MODEL_TIER_BALANCED=Only One (copilot)\n", encoding="utf-8")
    assert "model: Only One (copilot)\n" in deploy_core.resolve_tier_tokens(PLANNER, target, SOURCE_ENV)


# --- § 3a drift: the coordinator's tier table vs the agents' pinned tiers (#617) ---


def _pinned_agents() -> dict[str, str]:
    """Agent name -> tier, from `model: __AF_TIER_X__` in each agent file."""
    out = {}
    for path in sorted(AGENTS_DIR.glob("*.agent.md")):
        match = TIER_TOKEN.search(path.read_text(encoding="utf-8"))
        if match:
            out[path.name.removesuffix(".agent.md")] = match.group(1)
    return out


def _section_3a(text: str) -> list[str]:
    """Lines of the heading containing `3a`, up to the next heading of equal or higher level."""
    lines = text.splitlines()
    start = next((i for i, ln in enumerate(lines) if re.match(r"^#{2,6}\s.*\b3a\b", ln)), None)
    assert start is not None, "tdd-orchestration SKILL.md has no heading containing '3a'"
    level = len(lines[start]) - len(lines[start].lstrip("#"))
    body = []
    for ln in lines[start + 1 :]:
        heading = re.match(r"^(#+)\s", ln)
        if heading and len(heading.group(1)) <= level:
            break
        body.append(ln)
    return body


def _table_roles(section: list[str], agents: list[str]) -> dict[str, set[str]]:
    """Tier -> role names listed in the § 3a table.

    Expected shape: a Markdown table under the `3a` heading. Each row has one
    cell that is exactly a tier name (PREMIUM / BALANCED / EFFICIENT, any case,
    bold allowed); column order is free and extra columns are fine, but only
    the roles pinned to that tier may be written in backticks on the row.
    Roles are backticked agent names; `ado-*` and `gh-*` wildcards stand for
    every matching `ado-*.agent.md` / `gh-*.agent.md`.

    A row with more than one exact tier cell is rejected (AssertionError).
    Write adjustments in a form that is not an exact tier cell, e.g.
    `+1 tier` or `→ PREMIUM`.
    """
    found: dict[str, set[str]] = {}
    for line in section:
        if not line.lstrip().startswith("|"):
            continue
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        tier_cells = [c.strip("*_ ").upper() for c in cells if c.strip("*_ ").upper() in TIERS]
        assert len(tier_cells) <= 1, (
            f"§ 3a row has more than one exact tier cell {tier_cells}: {line.strip()!r}; "
            "write adjustments as e.g. '+1 tier' or '→ PREMIUM'"
        )
        if not tier_cells:
            continue
        tier = tier_cells[0]
        names: set[str] = set()
        for token in re.findall(r"`([^`]+)`", " ".join(cells)):
            names.update(fnmatch.filter(agents, token) if "*" in token else [token])
        found.setdefault(tier, set()).update(names)
    return found


def test_agents_pin_a_tier_token():
    pinned = _pinned_agents()
    assert pinned["arbiter"] == "PREMIUM"
    assert pinned["implementer"] == "BALANCED"
    assert pinned["documenter"] == "EFFICIENT"
    assert "coordinator" not in pinned


def test_tier_table_lists_every_pinned_role_under_its_own_tier():
    pinned = _pinned_agents()
    all_agents = [p.name.removesuffix(".agent.md") for p in AGENTS_DIR.glob("*.agent.md")]
    table = _table_roles(_section_3a(ORCHESTRATION_SKILL.read_text(encoding="utf-8")), all_agents)
    assert set(table) == set(TIERS), f"tiers with a row: {sorted(table)}"
    for tier in TIERS:
        expected = {a for a, t in pinned.items() if t == tier}
        assert table[tier] == expected, (
            f"{tier}: missing {sorted(expected - table[tier])}, unexpected {sorted(table[tier] - expected)}"
        )


def test_tier_table_never_lists_the_coordinator():
    all_agents = [p.name.removesuffix(".agent.md") for p in AGENTS_DIR.glob("*.agent.md")]
    table = _table_roles(_section_3a(ORCHESTRATION_SKILL.read_text(encoding="utf-8")), all_agents)
    assert table, "no tier rows found in § 3a"
    assert all("coordinator" not in roles for roles in table.values())


def test_table_parser_expands_provider_wildcards():
    section = ["| BALANCED | `planner`, `gh-*` |", "| x | y |"]
    parsed = _table_roles(section, ["planner", "gh-pr-manager", "ado-wiki-manager"])
    assert parsed == {"BALANCED": {"planner", "gh-pr-manager"}}


def test_table_parser_rejects_a_row_with_two_exact_tier_cells():
    section = ["| BALANCED | `planner` | PREMIUM |"]
    with pytest.raises(AssertionError, match="more than one exact tier cell"):
        _table_roles(section, ["planner"])


def test_no_list_anywhere_fails_loudly(tmp_path):
    with pytest.raises(ValueError, match="AF_MODEL_DEFAULT_BALANCED"):
        deploy_core.resolve_tier_tokens(PLANNER, tmp_path / "none.conf", tmp_path / "none.conf")
