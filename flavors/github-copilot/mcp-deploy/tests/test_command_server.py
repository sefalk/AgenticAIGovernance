"""Tests for the command server's MCP tools (#60, slice 3)."""

# copilot:generated | coordinator | 2026-12-18

from __future__ import annotations

import json
from pathlib import Path
from types import SimpleNamespace

import anyio
import pytest
import tomllib

pytest.importorskip("mcp")

from mcp.server.context import ServerRequestContext  # noqa: E402
from mcp.server.mcpserver.context import Context as MCPContext  # noqa: E402
from mcp.shared.exceptions import MCPError  # noqa: E402
from mcp.types import (  # noqa: E402
    ClientCapabilities,
    ElicitationCapability,
    ElicitResult,
    InputRequiredResult,
    InputResponseRequestParams,
)

from af_deploy_mcp import command_server as cs  # noqa: E402

AGENT_DIR = ".github/scripts/agent"
MCP_DEPLOY = Path(__file__).resolve().parents[1]
ALLOW_HOOK_PS1 = "$null = [Console]::In.ReadToEnd()\n'{}'\n"
ALLOW_HOOK_SH = "#!/usr/bin/env bash\ncat >/dev/null\necho '{}'\n"


@pytest.fixture
def ws(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    root = tmp_path / "ws"
    (root / AGENT_DIR).mkdir(parents=True)
    hooks = root / ".github" / "hooks" / "scripts"
    hooks.mkdir(parents=True)
    (hooks / "block-dangerous.ps1").write_text(ALLOW_HOOK_PS1, encoding="utf-8")
    (hooks / "block-dangerous.sh").write_text(ALLOW_HOOK_SH, encoding="utf-8")
    monkeypatch.setenv("AF_COMMAND_TRUST_DIR", str(tmp_path / "trust"))
    return root


def _conf(root: Path, text: str) -> None:
    (root / ".github" / "af-env.conf").write_text(text, encoding="utf-8")


def _script(root: Path, rel: str, body: str = "print('ok')\n") -> None:
    p = root / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(body, encoding="utf-8")


def _call(fn, *args, **kwargs):
    return anyio.run(lambda: fn(*args, **kwargs))


def _protocol_context(
    *,
    session: SimpleNamespace | None = None,
    input_params: InputResponseRequestParams | None = None,
) -> MCPContext:
    if session is None:
        session = SimpleNamespace(
            client_capabilities=ClientCapabilities(elicitation=ElicitationCapability()),
            progress=[],
        )

        async def report_progress(progress: float, total: float | None = None, message: str | None = None) -> None:
            session.progress.append((progress, message))

        session.report_progress = report_progress

    request = ServerRequestContext(
        session=session,
        lifespan_context={},
        protocol_version="2026-07-28",
        method="tools/call",
        request_id="af612-test",
    )
    return MCPContext(request_context=request, mcp_server=cs.mcp, input_params=input_params)


def _round_trip(
    root: Path,
    path: str,
    pending: InputRequiredResult,
    *,
    action: str,
    session: SimpleNamespace | None = None,
) -> object:
    key = next(iter(pending.input_requests))
    content = {"approve": True} if action == "accept" else None
    response = ElicitResult(action=action, content=content)
    params = InputResponseRequestParams(
        input_responses={key: response},
        request_state=pending.request_state,
    )
    return _call(
        cs.mcp.call_tool,
        "run_script",
        {"workspace_root": str(root), "path": path},
        _protocol_context(session=session, input_params=params),
    )


def _run_tool(
    root: Path,
    path: str,
    args: list[str] | None = None,
    walltime_s: int | None = None,
    *,
    answer: bool | None = True,
    elicitation: bool = True,
) -> tuple[object, SimpleNamespace, int]:
    caps = ClientCapabilities(elicitation=ElicitationCapability() if elicitation else None)
    session = SimpleNamespace(client_capabilities=caps, progress=[])

    async def report_progress(progress: float, total: float | None = None, message: str | None = None) -> None:
        session.progress.append((progress, message))

    session.report_progress = report_progress
    arguments = {
        "workspace_root": str(root),
        "path": path,
        "args": args,
        "walltime_s": walltime_s,
    }
    initial = _call(cs.mcp.call_tool, "run_script", arguments, _protocol_context(session=session))
    if not isinstance(initial, InputRequiredResult) or answer is None:
        return initial, session, int(isinstance(initial, InputRequiredResult))
    result = _round_trip(
        root,
        path,
        initial,
        action="accept" if answer else "decline",
        session=session,
    )
    return result, session, 1


def _payload(result: object) -> dict:
    return json.loads(result.content[0].text)


RESULT_KEYS = {"verdict", "exit_code", "duration_s", "walltime_s", "walltime_source", "tail", "log_path", "reason"}


def test_run_script_returns_the_documented_shape(ws: Path) -> None:
    _conf(ws, "AF_SCRIPT_APPROVAL=autonomous\n")
    _script(ws, f"{AGENT_DIR}/ok.py", "import sys\nprint('args', *sys.argv[1:])\n")
    result, _, _ = _run_tool(ws, f"{AGENT_DIR}/ok.py", ["x", "y z"])
    result = _payload(result)
    assert set(result) == RESULT_KEYS
    assert result["verdict"] == "PASS"
    assert "args x y z" in result["tail"]


def test_ask_elicits_once_then_runs_freely(ws: Path) -> None:
    _script(ws, f"{AGENT_DIR}/ok.py")
    first, _, first_prompts = _run_tool(ws, f"{AGENT_DIR}/ok.py")
    second, _, second_prompts = _run_tool(ws, f"{AGENT_DIR}/ok.py", ["other"])
    first = _payload(first)
    second = _payload(second)
    assert (first["verdict"], second["verdict"]) == ("PASS", "PASS")
    assert first_prompts + second_prompts == 1


def test_ask_requires_elicitation_capability(ws: Path, tmp_path: Path) -> None:
    marker = tmp_path / "ran"
    path = f"{AGENT_DIR}/ok.py"
    _script(ws, path, f"open(r'{marker}', 'w').close()\n")
    with pytest.raises(MCPError):
        _run_tool(ws, path, elicitation=False)
    assert not marker.exists()


def test_ask_cancel_remains_pending_and_does_not_run(ws: Path, tmp_path: Path) -> None:
    marker = tmp_path / "ran"
    path = f"{AGENT_DIR}/ok.py"
    _script(ws, path, f"open(r'{marker}', 'w').close()\n")
    result, _, prompts = _run_tool(ws, path, answer=None)
    assert isinstance(result, InputRequiredResult)
    assert prompts == 1
    assert not marker.exists()


def test_ask_decline_refuses_without_running(ws: Path, tmp_path: Path) -> None:
    marker = tmp_path / "ran"
    path = f"{AGENT_DIR}/ok.py"
    _script(ws, path, f"open(r'{marker}', 'w').close()\n")
    result, _, _ = _run_tool(ws, path, answer=False)
    result = _payload(result)
    assert result["verdict"] == "REFUSED"
    assert "declined" in result["reason"]
    assert not marker.exists()


def test_ask_uses_input_required_round_trip(ws: Path, tmp_path: Path) -> None:
    marker = tmp_path / "ran"
    path = f"{AGENT_DIR}/ok.py"
    _script(ws, path, f"open(r'{marker}', 'w').close()\n")
    session = SimpleNamespace(client_capabilities=ClientCapabilities(elicitation=ElicitationCapability()), progress=[])

    pending = _call(
        cs.mcp.call_tool,
        "run_script",
        {"workspace_root": str(ws), "path": path},
        _protocol_context(session=session),
    )

    assert isinstance(pending, InputRequiredResult)
    assert f"{AGENT_DIR}/ok.py" in str(next(iter(pending.input_requests.values())))
    assert not marker.exists()

    result = _round_trip(ws, path, pending, action="accept", session=session)

    assert _payload(result)["verdict"] == "PASS"
    assert marker.exists()


def test_ask_decline_round_trip_refuses_without_running(ws: Path, tmp_path: Path) -> None:
    marker = tmp_path / "ran"
    path = f"{AGENT_DIR}/ok.py"
    _script(ws, path, f"open(r'{marker}', 'w').close()\n")
    session = SimpleNamespace(client_capabilities=ClientCapabilities(elicitation=ElicitationCapability()), progress=[])
    pending = _call(
        cs.mcp.call_tool,
        "run_script",
        {"workspace_root": str(ws), "path": path},
        _protocol_context(session=session),
    )

    result = _round_trip(ws, path, pending, action="decline", session=session)

    assert _payload(result)["verdict"] == "REFUSED"
    assert "declined" in _payload(result)["reason"]
    assert not marker.exists()


def test_ask_does_not_accept_approval_for_changed_script(ws: Path, tmp_path: Path) -> None:
    marker = tmp_path / "ran"
    path = f"{AGENT_DIR}/ok.py"
    script = ws / path
    _script(ws, path, f"open(r'{marker}', 'w').close()\n")
    session = SimpleNamespace(client_capabilities=ClientCapabilities(elicitation=ElicitationCapability()), progress=[])
    pending = _call(
        cs.mcp.call_tool,
        "run_script",
        {"workspace_root": str(ws), "path": path},
        _protocol_context(session=session),
    )
    script.write_text("print('changed')\n", encoding="utf-8")

    result = _round_trip(ws, path, pending, action="accept", session=session)

    assert isinstance(result, InputRequiredResult)
    assert not marker.exists()


def test_long_runs_report_progress(ws: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(cs, "PROGRESS_TICK_S", 0.3)
    _conf(ws, "AF_SCRIPT_APPROVAL=autonomous\n")
    _script(ws, f"{AGENT_DIR}/slow.py", "import time\nprint('working', flush=True)\ntime.sleep(1.5)\n")
    result, ctx, _ = _run_tool(ws, f"{AGENT_DIR}/slow.py")
    assert _payload(result)["verdict"] == "PASS"
    assert ctx.progress
    assert any(msg and "working" in msg for _, msg in ctx.progress)


def test_progress_names_start_time_and_walltime_bound(ws: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    # #508: "hh:mm:ss - <elapsed>s/<walltime>s max: <last line>", start = script start (local time).
    import re
    from datetime import datetime, timedelta

    monkeypatch.setattr(cs, "PROGRESS_TICK_S", 0.3)
    _conf(ws, "AF_SCRIPT_APPROVAL=autonomous\n")
    _script(ws, f"{AGENT_DIR}/slow.py", "import time\nprint('working', flush=True)\ntime.sleep(1.5)\n")
    before = datetime.now().replace(microsecond=0)
    result, ctx, _ = _run_tool(ws, f"{AGENT_DIR}/slow.py", walltime_s=60)
    assert _payload(result)["verdict"] == "PASS"
    messages = [msg for _, msg in ctx.progress if msg]
    assert messages
    match = re.match(r"^(\d\d):(\d\d):(\d\d) - (\d+)s/60s max: working$", messages[-1])
    assert match, messages[-1]
    start = before.replace(hour=int(match[1]), minute=int(match[2]), second=int(match[3]))
    assert timedelta(0) <= start - before <= timedelta(seconds=3)


def test_an_explicit_walltime_is_honoured(ws: Path) -> None:
    _conf(ws, "AF_SCRIPT_APPROVAL=autonomous\n")
    _script(ws, f"{AGENT_DIR}/hang.py", "import time\ntime.sleep(30)\n")
    result, _, _ = _run_tool(ws, f"{AGENT_DIR}/hang.py", walltime_s=2)
    result = _payload(result)
    assert (result["verdict"], result["walltime_s"], result["walltime_source"]) == ("TIMEOUT", 2, "explicit")


def test_a_missing_workspace_is_an_error_not_a_crash(tmp_path: Path) -> None:
    result, _, _ = _run_tool(tmp_path / "nope", "x.py")
    result = _payload(result)
    assert result["verdict"] == "REFUSED"
    assert "not a directory" in result["reason"]


def test_list_scripts_groups_scripts_by_folder_and_mode(ws: Path) -> None:
    _conf(ws, f"AF_SCRIPT_DIRS={AGENT_DIR},tools:autonomous\n")
    _script(ws, f"{AGENT_DIR}/a.py")
    _script(ws, f"{AGENT_DIR}/README.md", "# not a script\n")
    _script(ws, "tools/b.ps1", "")
    _script(ws, ".github/scripts/c.py")
    listing = cs.list_scripts(str(ws))
    folders = {f["folder"]: f for f in listing["folders"]}
    assert folders[AGENT_DIR]["mode"] == "ask"
    assert folders["tools"]["mode"] == "autonomous"
    assert folders[".github/scripts"]["mode"] == "reviewed"
    assert [s["path"] for s in folders[AGENT_DIR]["scripts"]] == [f"{AGENT_DIR}/a.py"]
    assert [s["path"] for s in folders[".github/scripts"]["scripts"]] == [".github/scripts/c.py"]
    assert folders["tools"]["scripts"][0]["default_walltime_s"] == 600


def test_list_scripts_publishes_the_header_schema(ws: Path) -> None:
    _script(ws, f"{AGENT_DIR}/lint.py", "# af-command: Lint files.\n# af-arg: FILE...  Files\n# af-arg: [--fix]  Fix\n")
    _script(ws, f"{AGENT_DIR}/bad.py", "# af-arg: FILE\n")
    _script(ws, f"{AGENT_DIR}/plain.py")
    scripts = {s["path"]: s for s in cs.list_scripts(str(ws))["folders"][0]["scripts"]}
    lint = scripts[f"{AGENT_DIR}/lint.py"]
    assert lint["description"] == "Lint files."
    assert lint["usage"] == "FILE... [--fix]"
    assert [a["name"] for a in lint["args"]] == ["FILE", "--fix"]
    assert "help" in scripts[f"{AGENT_DIR}/bad.py"]["header_error"]
    assert "usage" not in scripts[f"{AGENT_DIR}/plain.py"]


def test_only_list_scripts_claims_to_be_read_only() -> None:
    tools = {t.name: t for t in anyio.run(cs.mcp.list_tools)}
    assert set(tools) == {"run_script", "list_scripts"}
    assert tools["list_scripts"].annotations.read_only_hint is True
    run = tools["run_script"].annotations
    assert run is None or not run.read_only_hint


def test_a_trust_dir_inside_the_workspace_is_ignored(ws: Path, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("AF_COMMAND_TRUST_DIR", str(ws / ".github" / "trust"))
    assert cs._trust_base(ws.resolve()) is None
    monkeypatch.setenv("AF_COMMAND_TRUST_DIR", str(tmp_path / "elsewhere"))
    assert cs._trust_base(ws.resolve()) == (tmp_path / "elsewhere").resolve()


def test_the_console_script_is_declared() -> None:
    scripts = tomllib.loads((MCP_DEPLOY / "pyproject.toml").read_text(encoding="utf-8"))["project"]["scripts"]
    assert scripts["af-command-mcp"] == "af_deploy_mcp.command_server:main"
    assert callable(cs.main)
