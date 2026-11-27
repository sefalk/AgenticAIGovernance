#!/usr/bin/env bash
# Shared resolution preamble for AF hooks (bash side).
#
# SOURCE this file, never execute it:
#
#     _AF_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
#     . "$_AF_DIR/_common.sh"
#
# Provides:
#   AF_SCRIPT_DIR   directory this file lives in
#   AF_MAIN_ROOT    checkout where .github/ is deployed
#   AF_CODE_ROOT    active worktree if the sentinel points at one, else MAIN
#   AF_CONF         config path: $AF_CONF_PATH if set, else .github/af-env.conf
#   AF_CONF_FOUND   1 if that file exists, 0 if it does not
#   AF_PYTHON       an interpreter that was proven to run, or ""
#   af_conf_get KEY [DEFAULT]
#
# Why this exists: every value is derived from this file's own location, never
# from the current working directory. A hook runs from wherever the agent
# process happens to sit, and a config read from the wrong place returns
# nothing -- which is indistinguishable from "the setting is not configured".
# The same failure shape applies to the interpreter, so it is resolved here
# too rather than re-rolled per hook.

# ${BASH_SOURCE[0]} and not $0: when sourced, $0 is the *caller*.
AF_SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
AF_MAIN_ROOT=$(dirname "$(dirname "$(dirname "$AF_SCRIPT_DIR")")")

AF_CODE_ROOT="$AF_MAIN_ROOT"
_af_sentinel="$AF_MAIN_ROOT/.github/.active-worktree"
if [ -f "$_af_sentinel" ]; then
    _af_wt=$(tr -d '[:space:]' < "$_af_sentinel" 2>/dev/null)
    if [ -n "$_af_wt" ] && [ -d "$_af_wt" ]; then
        AF_CODE_ROOT="$_af_wt"
    fi
fi
unset _af_sentinel _af_wt

# AF_CONF_PATH overrides the deployed config for this process (issue #108), so
# a test can state the policy it asserts under instead of inheriting whatever
# the consumer ships. A path that does not exist counts as NO config rather
# than falling back to the deployed one -- see _common.ps1 for the reasoning
# and for why this cannot lift a hard-deny.
if [ -n "${AF_CONF_PATH:-}" ]; then
    AF_CONF="$AF_CONF_PATH"
else
    AF_CONF="$AF_MAIN_ROOT/.github/af-env.conf"
fi
if [ -f "$AF_CONF" ]; then
    AF_CONF_FOUND=1
else
    AF_CONF_FOUND=0
fi

# af_conf_get KEY [DEFAULT]
#
# Always returns 0. Callers run under `set -e`/`set -o pipefail`, where a
# non-zero return from a lookup would kill the hook; a missing key is not an
# error, it is the default.
af_conf_get() {
    local _key="$1"
    local _default="${2:-}"
    local _val=""
    if [ "$AF_CONF_FOUND" -eq 1 ]; then
        _val=$(grep -E "^${_key}=" "$AF_CONF" 2>/dev/null | head -1 | cut -d= -f2-)
        _val=${_val%$'\r'}
        _val=$(printf '%s' "$_val" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    fi
    if [ -n "$_val" ]; then
        printf '%s\n' "$_val"
    else
        printf '%s\n' "$_default"
    fi
    return 0
}

af_is_shell_tool() {
    case "${1:-}" in
        *[Tt][Ee][Rr][Mm][Ii][Nn][Aa][Ll]*|[Bb][Aa][Ss][Hh]|[Pp][Oo][Ww][Ee][Rr][Ss][Hh][Ee][Ll][Ll])
            return 0 ;;
    esac
    return 1
}

# af_retro_dir
#
# The retro destination is configurable (issue #117), so every gate has to
# derive it the same way. A hook that kept the old path hardcoded would report
# a missing artifact the documenter had correctly written somewhere else --
# the gate would be wrong and the agent would be blamed.
#
# Normalised so `docs/retros/`, `docs\retros` and `docs/retros` are one value.
# A trailing slash yields `docs/retros//id.md`, which `test -f` accepts and
# string comparison does not, so the path a gate reports would stop matching
# the path it checked.
af_retro_dir() {
    local _dir
    _dir=$(af_conf_get RETRO_DIR '.github/retros/auto')
    _dir=$(printf '%s' "$_dir" | tr '\\' '/' | sed -e 's:/*$::')
    if [ -z "$_dir" ]; then
        _dir=".github/retros/auto"
    fi
    printf '%s\n' "$_dir"
    return 0
}

# af_retro_strays WORKFLOW_ID
#
# Retro copies at a known destination other than the configured one, joined by
# spaces (issue #239). "The configured file exists" cannot see a second copy,
# and comparing only against the legacy root switched itself off when RETRO_DIR
# WAS the legacy root -- so MP wrote twins to the default for weeks. Every
# candidate is checked, whichever one the configuration picked.
#
# With a second argument `kept`, it lists the opposite set instead: tracked
# copies beside a gitignored RETRO_DIR. Those are history, not strays --
# moving or deleting one takes a record out of git, invisibly to `git status`
# because the destination is ignored (issue #109). No gate may instruct that.
af_retro_strays() {
    local _configured _dir _out="" _kept _want=0
    if [ "${2:-}" = "kept" ]; then _want=1; fi
    _configured="$(af_retro_dir)/$1.md"
    for _dir in .github/retros/auto retros/auto; do
        if [ "$_dir/$1.md" != "$_configured" ] && [ -f "$_dir/$1.md" ]; then
            _kept=0
            if [ -n "$(git ls-files -- "$_dir/$1.md" 2>/dev/null)" ] \
                && git check-ignore -q -- "$_configured" 2>/dev/null; then
                _kept=1
            fi
            if [ "$_kept" = "$_want" ]; then
                _out="${_out:+$_out }$_dir/$1.md"
            fi
        fi
    done
    printf '%s' "$_out"
    return 0
}

# af_find_python CANDIDATE...
#
# A resolvable interpreter is not a working one. On Windows, `python3` is an
# App Execution Alias: 121 bytes, on PATH, prints a Microsoft Store advert to
# stderr and exits non-zero without running anything. Hooks that accepted it
# fell through to their `[ -z "$PYTHON" ] && echo '{}'` fail-open path and
# stopped gating anything. So probe each candidate before accepting it.
af_find_python() {
    local _c
    for _c in "$@"; do
        [ -n "$_c" ] || continue
        if command -v "$_c" >/dev/null 2>&1 && "$_c" -c '' >/dev/null 2>&1; then
            command -v "$_c"
            return 0
        fi
    done
    printf '%s\n' ""
    return 0
}

AF_PYTHON=$(af_find_python "${AF_PYTHON_OVERRIDE:-}" python3 python py)

# af_record_ask GATE REASON RAW
#
# Best-effort correlation for an existing ask verdict. Failure is reported on
# stderr and never changes the verdict the caller is about to emit.
af_record_ask() {
    local _gate="$1" _reason="$2" _raw="$3" _helper="$AF_SCRIPT_DIR/_ask_receipt.py"
    if [ -z "$AF_PYTHON" ] || [ ! -f "$_helper" ]; then
        printf '%s\n' 'AF ask receipt not recorded: Python or _ask_receipt.py is unavailable.' >&2
        return 1
    fi
    printf '%s' "$_raw" | AF_ASK_GATE="$_gate" AF_ASK_REASON="$_reason" "$AF_PYTHON" "$_helper" record
}

# af_project_python [ROOT] -- prints the project's venv interpreter, found
# exactly where the runners find it (.github/scripts/_venv.sh, #579):
# workspace, git toplevel, then the main checkout's venv for a worktree in
# shared mode. Never bootstraps -- a pip install cannot finish inside a hook's
# timeout. Returns 1 when there is none. Twin of Get-AfProjectPython.
af_project_python() {
    local _pp_root="${1:-$AF_CODE_ROOT}" _pp_resolver="$AF_MAIN_ROOT/.github/scripts/_venv.sh" _pp_rel
    [ -n "$_pp_root" ] || return 1
    if [ -f "$_pp_resolver" ]; then
        # shellcheck source=/dev/null
        . "$_pp_resolver"
        af_resolve_venv "$_pp_root" >/dev/null || return 1
        printf '%s\n' "$AF_VENV_PYTHON"
        return 0
    fi
    # A partial deployment without the resolver still finds the workspace venv.
    for _pp_rel in .venv/Scripts/python.exe .venv/bin/python; do
        [ -f "$_pp_root/$_pp_rel" ] && { printf '%s\n' "$_pp_root/$_pp_rel"; return 0; }
    done
    return 1
}

# af_resolve_pytest [ROOT] -- sets AF_PYTEST to the project's test runner
# (venv interpreter + "-m pytest", PATH pytest last); returns 1 when none
# imports pytest. Twin of Get-AfPytest: the extension host starts hooks
# without the venv on PATH, so `command -v pytest` alone skipped every
# producer test gate live (#473).
AF_PYTEST=()
af_resolve_pytest() {
    local _rp_py
    AF_PYTEST=()
    if _rp_py=$(af_project_python "${1:-$AF_CODE_ROOT}") && "$_rp_py" -c 'import pytest' >/dev/null 2>&1; then
        AF_PYTEST=("$_rp_py" -m pytest)
        return 0
    fi
    if command -v pytest >/dev/null 2>&1; then
        AF_PYTEST=(pytest)
        return 0
    fi
    return 1
}

# af_run_current SINCE PATHSPEC... -- true when nothing under PATHSPEC changed
# after the run that started at SINCE. Twin of Test-AfRunCurrent: the producer's
# edits are still uncommitted when it stops, so "uncommitted" cannot mean stale
# (#497). A commit after the start, or a dirty or untracked file written after
# it, can. Whole seconds; a deleted file does not count; a stamp that cannot be
# read (no GNU date, no interpreter) is not current.
af_run_current() {
    local _rc_since="$1" _rc_limit="" _rc_line _rc_rel _rc_mt
    shift
    _rc_limit=$(date -u -d "$_rc_since" +%s 2>/dev/null) || _rc_limit=""
    if [ -z "$_rc_limit" ] && [ -n "${AF_PYTHON:-}" ]; then
        _rc_limit=$("$AF_PYTHON" -c 'import sys,datetime as d; print(int(d.datetime.fromisoformat(sys.argv[1].replace("Z","+00:00")).timestamp()))' "$_rc_since" 2>/dev/null) || _rc_limit=""
    fi
    case "$_rc_limit" in ''|*[!0-9-]*) return 1 ;; esac
    [ -z "$(git log --oneline --after="$_rc_since" -- "$@" 2>/dev/null)" ] || return 1
    while IFS= read -r _rc_line; do
        [ "${#_rc_line}" -ge 4 ] || continue
        _rc_rel=${_rc_line:3}
        _rc_rel=${_rc_rel##* -> }
        _rc_rel=${_rc_rel#\"}; _rc_rel=${_rc_rel%\"}
        [ -e "$_rc_rel" ] || continue
        _rc_mt=$(stat -c %Y "$_rc_rel" 2>/dev/null || stat -f %m "$_rc_rel" 2>/dev/null) || return 1
        [ "$_rc_mt" -le "$_rc_limit" ] || return 1
    done <<<"$(git status --porcelain --untracked-files=all -- "$@" 2>/dev/null)"
    return 0
}

# af_tool_name_from_json RAW
#
# Prints the payload's tool_name. Returns 1 when it cannot be read with
# confidence -- "unreadable" is an answer callers must be able to act on,
# which is why it is not conflated with the empty string.
#
# Parameter expansion only: no cat, no grep, no interpreter. That is the
# entire point. This function exists to answer when the interpreter is gone,
# and one reason it can be gone is a PATH that takes every external binary
# with it.
#
# Parsing JSON by string surgery is normally a mistake, and it is defensible
# here only because of the single field it reads: tool names are bare
# identifiers, so the value cannot contain an escape or an embedded quote.
# Nothing else may be read this way -- tool_input.command certainly cannot.
#
# A command string cannot forge the key, because JSON requires the quotes
# inside a string to be escaped: `\"tool_name\"` in a command is not the token
# searched for here. A nested second key is possible, though, and that is
# reported unreadable rather than guessed at.
af_tool_name_from_json() {
    _tn_rest="$1"
    case "$_tn_rest" in
        *'"tool_name"'*) ;;
        *) return 1 ;;
    esac
    _tn_rest="${_tn_rest#*\"tool_name\"}"
    case "$_tn_rest" in
        *'"tool_name"'*) return 1 ;;
    esac
    _tn_rest="${_tn_rest#*:}"
    case "$_tn_rest" in
        *\"*) ;;
        *) return 1 ;;
    esac
    _tn_rest="${_tn_rest#*\"}"
    _tn_rest="${_tn_rest%%\"*}"
    [ -n "$_tn_rest" ] || return 1
    printf '%s\n' "$_tn_rest"
    return 0
}

# af_require_python RAW PREDICATE GATE
#
# The single answer every PreToolUse gate gives when it has no interpreter.
# Returns normally when one is available, so the caller's happy path is
# unchanged; otherwise it emits a verdict and exits.
#
# A missing interpreter used to mean `echo '{}'; exit 0` -- byte for byte the
# answer a gate gives to a call it has inspected and approved. The gate
# vanished and said nothing about it (issue #251). It refuses instead.
#
# The refusal is scoped by PREDICATE, the caller's own "do I judge this tool"
# test, because these hooks are registered for every tool call: refusing
# blindly would stop reads and edits too and take the session down with the
# gate. A tool the gate never judges is still allowed, which is a real
# verdict rather than a failure to reach one. A payload whose tool_name
# cannot be read is refused, because unreadable is not harmless.
#
# GATE names the gate in the refusal and must be a plain literal -- see
# af_deny_no_python.
af_require_python() {
    [ -n "${AF_PYTHON:-}" ] && return 0
    if _rq_tool=$(af_tool_name_from_json "$1"); then
        if ! "$2" "$_rq_tool"; then
            printf '{}\n'
            exit 0
        fi
    fi
    af_deny_no_python "$3"
}

# af_deny_no_python GATE
#
# Emits the PreToolUse refusal for a missing interpreter, then exits 0.
#
# The reason is fixed text and GATE must be a plain literal: this runs
# precisely when nothing can be trusted to escape anything correctly, and an
# unparsable verdict is indistinguishable from no verdict at all -- the gate
# would disarm itself exactly when it had something to say.
af_deny_no_python() {
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Policy hard-deny: the %s gate found no working Python interpreter (tried AF_PYTHON_OVERRIDE, python3, python, py) and cannot read the payload it exists to judge. A guard that cannot read its input refuses rather than waves through (issue #251). Install Python 3, or set AF_PYTHON_OVERRIDE to an interpreter that runs."}}\n' "$1"
    exit 0
}

# af_plan_lifecycle WORKFLOW_ID [ROOT]
#
# Prints "FOUND|STATUS|PATH" for the plan file belonging to this workflow:
# FOUND is 1 or 0, STATUS is upper-cased or empty, PATH is empty when not found.
# Always returns 0 -- "no plan" is an answer, not an error.
#
# Why a plan file: a Stop hook receives session_id and transcript_path, never
# the delegation prompt. Whether an agent was called mid-workflow or to
# finalise is therefore not knowable from stdin -- it has to be read off the
# repository. The plan file is the honest signal, because setting its status
# to COMPLETED IS the documenter's declaration that it finalised (issue #72).
#
# Two things this deliberately does not do:
#   * It does not match the raw text. templates/PLAN.md ships
#     `**Status:** <!-- DRAFT | APPROVED | IN_PROGRESS | COMPLETED -->`, so a
#     grep for COMPLETED calls an untouched template a finished workflow.
#     HTML comments are stripped first (awk, because sed has no non-greedy
#     match and `<!--[^>]*-->` stops at the first `>` inside a comment).
#   * It does not accept any plan in the directory. A plan speaks for one
#     workflow only, the one whose branch it names.
af_plan_lifecycle() {
    local wid="$1" root="${2:-.}" dir f text status esc
    dir="$root/docs/plans"
    [ -d "$dir" ] || dir="$root/docs"
    [ -d "$dir" ] || { printf '0||\n'; return 0; }

    esc=$(printf '%s' "$wid" | sed 's/[][\.^$*+?(){}|/]/\\&/g')

    while IFS= read -r f; do
        [ -n "$f" ] || continue
        [ "$(basename "$f")" = "WIP.md" ] && continue

        text=$(awk '{ buf = buf $0 "\n" }
            END {
                while ((i = index(buf, "<!--")) > 0) {
                    rest = substr(buf, i + 4)
                    j = index(rest, "-->")
                    if (j == 0) { buf = substr(buf, 1, i - 1); break }
                    buf = substr(buf, 1, i - 1) substr(rest, j + 3)
                }
                printf "%s", buf
            }' "$f" 2>/dev/null)

        # `agent/72-x` must not be satisfied by `agent/72-x-followup`.
        printf '%s' "$text" | grep -Eq "agent/${esc}([^[:alnum:]_-]|\$)" || continue

        status=$(printf '%s' "$text" \
            | grep -iEm1 '^[[:space:]]*[*_# ]*status[*_ ]*:' \
            | sed -E 's/^[^:]*:[[:space:]]*[*_`[:space:]]*//' \
            | grep -oE '^[A-Za-z_]+' \
            | tr '[:lower:]' '[:upper:]')

        printf '1|%s|%s\n' "$status" "$f"
        return 0
    done < <(find "$dir" -type f -name '*.md' 2>/dev/null | sort)

    printf '0||\n'
    return 0
}

# af_retro_required WORKFLOW_ID [ROOT]
# Prints "1|reason" when a retro snippet is owed, "0|reason" when it is not.
#
# The retro used to be unconditional, so a clean run produced a file recording
# that nothing happened — and the next workflow read it back as input.
#
# The condition is derived here, from the workflow log, and never from the
# documenter's account of its own run: "it was clean, so I skipped it" is the
# self-report channel #91 closed for timestamps.
#
# The default is REQUIRED. Skipping needs positive evidence — counters that
# actually read zero, a COMPLETED status, no adverse verdict. A log that is
# missing, unreadable, or still carrying the unfilled `retries: <number>`
# template establishes nothing, and absence of evidence is not evidence of a
# clean run.
#
# Every condition matches a FIELD, not a word: the log quotes the user request
# verbatim in `trigger:`, so "blocked" and "rejected" can appear as prose.
af_retro_required() {
    local wid="$1" root="${2:-.}" log=""

    if [ -f "$root/.github/logs/${wid}.yaml" ]; then
        log="$root/.github/logs/${wid}.yaml"
    elif [ -f "$root/.github/logs/${wid}.yml" ]; then
        log="$root/.github/logs/${wid}.yml"
    fi

    if [ -z "$log" ] || [ ! -s "$log" ]; then
        printf '1|the workflow log could not be read, so a clean run is not established\n'
        return 0
    fi

    grep -Eq '^[[:blank:]]*retries:[[:blank:]]*0[[:space:]]*$' "$log" || {
        printf '1|the log does not record `retries: 0`\n'; return 0; }
    grep -Eq '^[[:blank:]]*escalations:[[:blank:]]*0[[:space:]]*$' "$log" || {
        printf '1|the log does not record `escalations: 0`\n'; return 0; }
    grep -Eqi '^[[:blank:]]*status:[[:blank:]]*"?COMPLETED' "$log" || {
        printf '1|the workflow status is not COMPLETED\n'; return 0; }
    if grep -Eqi '^[[:blank:]]*verdict:[[:blank:]]*"?[[:blank:]]*(REJECTED|ESCALATE|BLOCKED)' "$log"; then
        printf '1|a step verdict was adverse\n'; return 0
    fi
    if grep -Eq '^escalation:[[:space:]]*$' "$log"; then
        printf '1|the log carries an escalation block\n'; return 0
    fi

    printf '0|retries 0, escalations 0, status COMPLETED, no adverse verdict\n'
    return 0
}

# af_is_write_tool TOOL_NAME
#
# True if the tool call modifies files or directories in the workspace.
#
# The names below were read out of captured PreToolUse payloads, not out of
# tool documentation (issue #69). The PowerShell gates used to match camelCase
# names -- editFiles, createFile -- that no client has ever sent, and the bash
# gates matched `*file*`, which caught every read as well. Both failure modes
# are invisible: a gate that never fires and a gate that approves look alike.
#
# Observed: create_file, replace_string_in_file, multi_replace_string_in_file.
# The camelCase spellings stay so a client that does send them is still judged.
af_is_write_tool() {
    case "$1" in
        create_file|replace_string_in_file|multi_replace_string_in_file) return 0 ;;
        create_directory|edit_notebook_file|create_new_jupyter_notebook) return 0 ;;
        editFiles|editFile|createFile|createDirectory|createDir) return 0 ;;
        editNotebook|writeFile|applyPatch|insertEdit) return 0 ;;
        # Copilot harness (#564): a native apply_patch reaches a PascalCase hook
        # as `Edit` (captured); create/edit are the native names, Write the
        # PascalCase counterpart of create.
        Edit|Write|create|edit|apply_patch) return 0 ;;
    esac
    # An exact list cannot recognise a tool that does not exist yet, and a gate
    # that has never heard of a tool fails open. A writing verb plus a file
    # noun is enough to take the call seriously: `read_file` carries no verb,
    # `create_and_run_task` carries no file noun, so neither is caught here.
    case "$1" in
        *create*|*write*|*edit*|*insert*|*apply*|*replace*|\
        *Create*|*Write*|*Edit*|*Insert*|*Apply*|*Replace*)
            case "$1" in
                *file*|*File*|*notebook*|*Notebook*|*dir*|*Dir*) return 0 ;;
            esac
            ;;
    esac
    return 1
}

# af_write_paths -- reads a raw hook payload on stdin, prints one path per line.
#
# Flat payloads keep their path in `filePath`. `multi_replace_string_in_file`
# keeps none at the top level: its paths sit in `replacements[].filePath`, the
# same one-level-down shape that made the researcher's URL gate inert in #64.
af_write_paths() {
    [ -n "$AF_PYTHON" ] || return 0
    "$AF_PYTHON" -c '
import json, re, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
tool_input = data.get("tool_input") or {}
found = []
# apply_patch keeps its paths in the patch text: the whole tool_input under
# the Copilot harness (#564), under `input` under Local.
patch = tool_input if isinstance(tool_input, str) else (tool_input.get("input") if isinstance(tool_input, dict) else None)
if isinstance(patch, str):
    found += [m.strip() for m in re.findall(r"(?m)^\*\*\* (?:(?:Add|Update|Delete) File|Move to): *(.+?)\r?$", patch)]
if not isinstance(tool_input, dict):
    tool_input = {}
for key in ("filePath", "path", "dirPath", "notebookUri", "uri"):
    value = tool_input.get(key)
    if isinstance(value, str) and value:
        found.append(value)
for entry in tool_input.get("replacements") or []:
    if isinstance(entry, dict):
        value = entry.get("filePath")
        if isinstance(value, str) and value:
            found.append(value)
seen = set()
for path in found:
    if path not in seen:
        seen.add(path)
        print(path)
' 2>/dev/null
}

# --- Repository of an edited file (issue #456) ------------------------------
#
# In a multi-root workspace the deployed hooks of one repository fire for edits
# in every other one. Proving the branch of the repository the hook script sits
# in then judges the wrong checkout, so a producer gate asks the repository the
# edited file lands in. See _common.ps1 for the full reasoning.

# af_file_repo PATH -- prints "ROOT<TAB>REL" for the repository PATH lands in,
# or nothing when it lies outside any repository. The file may not exist yet
# (create_file), so the nearest existing ancestor directory is asked, and the
# path inside the repository comes from git (--show-prefix) rather than from
# comparing two absolute spellings of it.
af_file_repo() {
    local _p="${1//\\//}" _dir _tail _parent _out _top _prefix
    case "$_p" in
        /*|[A-Za-z]:/*) ;;
        *) _p="$PWD/$_p" ;;
    esac
    while [ "${#_p}" -gt 1 ] && [ "${_p%/}" != "$_p" ]; do _p=${_p%/}; done
    _dir=$(dirname -- "$_p")
    _tail=$(basename -- "$_p")
    while [ ! -d "$_dir" ]; do
        _parent=$(dirname -- "$_dir")
        [ "$_parent" != "$_dir" ] || return 0
        _tail="$(basename -- "$_dir")/$_tail"
        _dir=$_parent
    done
    _out=$(git -C "$_dir" rev-parse --show-toplevel --show-prefix 2>/dev/null) || return 0
    _top=$(printf '%s\n' "$_out" | sed -n 1p)
    _prefix=$(printf '%s\n' "$_out" | sed -n 2p)
    [ -n "$_top" ] || return 0
    printf '%s\t%s%s\n' "$_top" "$_prefix" "$_tail"
    return 0
}

# af_is_deploying_repo ROOT -- status 0 if ROOT is the repository this hook is
# deployed in, or its active worktree. Both sides come from git, so they are
# spelled the same way.
af_is_deploying_repo() {
    local _root="$1" _base _top
    [ -n "$_root" ] || return 0
    for _base in "$AF_MAIN_ROOT" "$AF_CODE_ROOT"; do
        _top=$(git -C "$_base" rev-parse --show-toplevel 2>/dev/null) || continue
        [ "$_top" = "$_root" ] && return 0
    done
    return 1
}

# af_repo_conf_get ROOT KEY [DEFAULT]
#
# The deploying repository reads af_conf_get, so AF_CONF_PATH keeps its
# meaning. Any other repository reads its own .github/af-env.conf; one without
# a config inherits the deploying repository's, so a gate is never weaker in a
# second repository than it was before this lookup existed. Always returns 0.
af_repo_conf_get() {
    local _root="$1" _key="$2" _default="${3:-}" _conf _val
    _conf="$_root/.github/af-env.conf"
    if af_is_deploying_repo "$_root" || [ ! -f "$_conf" ]; then
        af_conf_get "$_key" "$_default"
        return 0
    fi
    _val=$(grep -E "^${_key}=" "$_conf" 2>/dev/null | head -1 | cut -d= -f2-)
    _val=${_val%$'\r'}
    _val=$(printf '%s' "$_val" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    if [ -n "$_val" ]; then
        printf '%s\n' "$_val"
    else
        printf '%s\n' "$_default"
    fi
    return 0
}

# af_branch_label ROOT -- current branch, "(detached HEAD)", or nothing outside
# a repository, where there is no branch to prove. Always returns 0.
af_branch_label() {
    local _branch
    _branch=$(git -C "$1" branch --show-current 2>/dev/null || true)
    if [ -z "$_branch" ] && [ "$(git -C "$1" rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ]; then
        _branch="(detached HEAD)"
    fi
    printf '%s' "$_branch"
    return 0
}

# --- Provenance marker detection -------------------------------------------
#
# instructions/provenance.instructions.md puts a Python marker *after* the
# module docstring, and the marker for a modified function *inside that
# function's docstring*. Every gate here used to read the first five lines, so
# a module docstring of four lines or more put the instructed placement out of
# reach and the function-level placement was unreachable by construction
# (issue #81). The block message quoted the instruction it contradicted.
#
# Two things this deliberately does not do:
#   * It does not judge *where* the marker sits. A marker's job is to be
#     found; prescribing its position is the instruction's job and checking it
#     is a reviewer's.
#   * It does not tighten what counts as a marker. The second argument narrows
#     which kinds satisfy the caller ("generated" for test-writer's new-file
#     gate, where copilot:modified must not count). It does not additionally
#     demand the full `kind | agent | date` triple -- widening where we look
#     must not quietly start blocking work the old window would have passed.
#
# Usage: af_has_provenance_marker <path> [any|generated]
# Exit status 0 = marked, 1 = unmarked. A missing or unreadable path is
# unmarked, never an error.
af_has_provenance_marker() {
    _prov_file="$1"
    _prov_kind="${2:-any}"

    [ -n "$_prov_file" ] || return 1
    [ -f "$_prov_file" ] || return 1

    if [ "$_prov_kind" = "generated" ]; then
        _prov_pattern='copilot:generated'
    else
        _prov_pattern='copilot:(generated|modified)'
    fi

    grep -qE "$_prov_pattern" "$_prov_file" 2>/dev/null
}

# af_json_escape VALUE
#
# Prints VALUE safe to paste between the quotes of a JSON string.
#
# The bash hooks build their JSON with printf and interpolate values straight
# in. A Windows path then emits `C:\Users\...`, whose `\U` is not a JSON escape
# -- the client cannot parse the object and the decision is discarded, so a
# correct deny reaches nobody (measured on the worktree gate, issue #200).
# Escaping quotes alone, as several call sites do, does not cover this.
#
# Backslash must be replaced first, or it would double the backslashes this
# function itself introduces. Control characters become spaces rather than
# JSON escapes: these values are single-line human-readable reasons, and
# deleting the character instead would run the words on either side together,
# turning a tab in tool output into a misquoted finding.
#
# Reads stdin when called with no argument, so a pipeline that already trims
# tool output can end in this function instead of nesting around it.
af_json_escape() {
    if [ $# -eq 0 ]; then cat; else printf '%s' "$1"; fi \
        | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\000-\037' ' '
}

# ── Files a concurrent peer agent edited (issue #101) ──────────────────
#
# Producer stop-hook gates scope themselves from `git diff`, which is global to
# the checkout. Two producers on one branch therefore see each other's in-flight
# edits, and the gate demands work on a file the agent was told not to touch --
# then the provenance gate makes it stamp an authorship marker recording the
# wrong agent.
#
# Echoes the files a DIFFERENT subagent edited while this one was running, one
# per line, so the caller can drop them from its own scope. Every failure path
# echoes nothing: no stdin, no session id, no session directory, no
# interpreter, a non-zero exit. Subtracting nothing is exactly today's
# behaviour, which is the only direction this may fail in -- a watchdog that
# fails a legitimate workflow gets switched off (issue #108).
#
# Usage: af_peer_edits "$stdin_raw" implementer
af_peer_edits() {
    _pe_stdin="${1:-}"
    _pe_agent="${2:-}"
    [ -n "$_pe_stdin" ] && [ -n "$_pe_agent" ] || return 0

    _pe_sid=$(printf '%s' "$_pe_stdin" | grep -o '"session_id"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
    _pe_transcript=$(printf '%s' "$_pe_stdin" | grep -o '"transcript_path"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
    [ -n "$_pe_sid" ] && [ -n "$_pe_transcript" ] || return 0

    # <ws>/GitHub.copilot-chat/transcripts/<sid>.jsonl -> .../debug-logs/<sid>
    _pe_chat_dir=$(dirname "$(dirname "$_pe_transcript")")
    _pe_session_dir="${_pe_chat_dir}/debug-logs/${_pe_sid}"
    [ -d "$_pe_session_dir" ] || return 0

    _pe_reader="${AF_MAIN_ROOT:-.}/.github/hooks/scripts/concurrent-agent-edits.py"
    [ -f "$_pe_reader" ] || return 0

    _pe_python=""
    for _pe_c in .venv/bin/python .venv/Scripts/python.exe; do
        [ -x "$_pe_c" ] && _pe_python="$_pe_c" && break
    done
    [ -n "$_pe_python" ] || _pe_python="${AF_PYTHON:-}"
    [ -n "$_pe_python" ] || return 0

    # agent_id names this invocation's own log exactly and its SubagentStart
    # baseline (see Get-AfPeerEdits in _common.ps1).
    _pe_aid=$(printf '%s' "$_pe_stdin" | grep -o '"agent_id"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
    if [ -n "$_pe_aid" ]; then
        "$_pe_python" "$_pe_reader" --session-dir "$_pe_session_dir" \
            --agent "$_pe_agent" --repo-root "${AF_CODE_ROOT:-.}" \
            --agent-id "$_pe_aid" --baseline-dir "${AF_BASELINE_DIR:-${AF_MAIN_ROOT:-.}/.github/logs/subagent-baseline}" \
            2>/dev/null || return 0
        return 0
    fi
    "$_pe_python" "$_pe_reader" --session-dir "$_pe_session_dir" \
        --agent "$_pe_agent" --repo-root "${AF_CODE_ROOT:-.}" 2>/dev/null || return 0
}

# ── Producer gates per edited repository (issue #456, phase 2) ─────────
#
# Twin of Invoke-AfRepoGates in _common.ps1. Call right after the loop guard:
#     af_repo_gates "$stdin_raw" "$AF_SCRIPT_DIR/implementer-stop.sh"
# Prints the merged verdict and exits when another repository was edited;
# returns otherwise, and the hook gates inline as before.
af_repo_gates() {
    [ -z "${AF_GATE_CHILD:-}" ] && [ -n "${1:-}" ] && [ -n "${AF_PYTHON:-}" ] || return 0
    [ -f "$AF_SCRIPT_DIR/repo-gates.py" ] || return 0
    # The core is Python: under Git Bash every path needs its Windows spelling.
    _rg_native() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi; }
    _rg_out=$(printf '%s' "$1" | "$AF_PYTHON" "$(_rg_native "$AF_SCRIPT_DIR/repo-gates.py")" \
        --hook-path "$(_rg_native "$2")" --shell "$(_rg_native "${BASH:-/bin/bash}")" \
        --main-root "$(_rg_native "$AF_MAIN_ROOT")" --code-root "$(_rg_native "$AF_CODE_ROOT")" 2>/dev/null) || return 0
    [ -n "$_rg_out" ] || return 0
    printf '%s\n' "$_rg_out"
    exit 0
}

# ── This agent's own final return text (issue #285) ────────────────────
#
# Echoes the status on line 1 -- `complete`, `truncated`, `empty` or
# `unavailable` -- and the recovered text from line 2 on.
#
# Note the inverted failure direction versus af_peer_edits above. That one
# stays silent when it cannot measure, because subtracting nothing is today's
# behaviour. This one must SAY it could not measure: a caller deciding on the
# absence of text would read silence as "the agent returned nothing" and fail
# the agent for the hook's own blind spot. Every failure path therefore prints
# `unavailable`, which callers report as BLOCKED rather than as a verdict.
#
# `empty` is the opposite case and never a failure path: the reader found the
# log, the record parsed, and there were no words in it (issue #175). It is
# passed through from the reader, so no failure path here can produce it.
#
# Usage: af_subagent_return "$stdin_raw" implementer
af_subagent_return() {
    _sr_stdin="${1:-}"
    _sr_agent="${2:-}"
    if [ -z "$_sr_stdin" ] || [ -z "$_sr_agent" ]; then
        printf 'unavailable\n'
        return 0
    fi

    _sr_sid=$(printf '%s' "$_sr_stdin" | grep -o '"session_id"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
    _sr_transcript=$(printf '%s' "$_sr_stdin" | grep -o '"transcript_path"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
    if [ -z "$_sr_sid" ] || [ -z "$_sr_transcript" ]; then
        printf 'unavailable\n'
        return 0
    fi

    # <ws>/GitHub.copilot-chat/transcripts/<sid>.jsonl -> .../debug-logs/<sid>
    _sr_chat_dir=$(dirname "$(dirname "$_sr_transcript")")
    _sr_session_dir="${_sr_chat_dir}/debug-logs/${_sr_sid}"
    _sr_reader="${AF_MAIN_ROOT:-.}/.github/hooks/scripts/subagent-return.py"
    if [ ! -d "$_sr_session_dir" ] || [ ! -f "$_sr_reader" ]; then
        printf 'unavailable\n'
        return 0
    fi

    _sr_python=""
    for _sr_c in .venv/bin/python .venv/Scripts/python.exe; do
        [ -x "$_sr_c" ] && _sr_python="$_sr_c" && break
    done
    [ -n "$_sr_python" ] || _sr_python="${AF_PYTHON:-}"
    if [ -z "$_sr_python" ]; then
        printf 'unavailable\n'
        return 0
    fi

    _sr_out=$("$_sr_python" "$_sr_reader" --session-dir "$_sr_session_dir" \
        --agent "$_sr_agent" 2>/dev/null)
    if [ $? -ne 0 ] || [ -z "$_sr_out" ]; then
        printf 'unavailable\n'
        return 0
    fi
    printf '%s\n' "$_sr_out"
}

# ── Undeclared files created at the repository root (issue #123) ───────
#
# Echoes the names of files this agent CREATED directly in the repository root
# that its own delegation prompt never mentions, one per line. Empty output
# means either "nothing to report" or "could not measure", and the caller must
# treat both as no finding.
#
# The failure direction is af_peer_edits', not af_subagent_return's: the caller
# blocks on positive output, so staying silent when the measurement is
# impossible leaves today's behaviour in place. A missing interpreter must
# never become an outage -- a watchdog that fails a legitimate workflow gets
# switched off (issue #108).
#
# Usage: af_undeclared_scratch "$stdin_raw" test-writer
af_undeclared_scratch() {
    _us_stdin="${1:-}"
    _us_agent="${2:-}"
    [ -n "$_us_stdin" ] && [ -n "$_us_agent" ] || return 0

    _us_sid=$(printf '%s' "$_us_stdin" | grep -o '"session_id"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
    _us_transcript=$(printf '%s' "$_us_stdin" | grep -o '"transcript_path"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
    [ -n "$_us_sid" ] && [ -n "$_us_transcript" ] || return 0

    # <ws>/GitHub.copilot-chat/transcripts/<sid>.jsonl -> .../debug-logs/<sid>
    _us_chat_dir=$(dirname "$(dirname "$_us_transcript")")
    _us_session_dir="${_us_chat_dir}/debug-logs/${_us_sid}"
    [ -d "$_us_session_dir" ] || return 0

    _us_reader="${AF_MAIN_ROOT:-.}/.github/hooks/scripts/undeclared-scratch.py"
    [ -f "$_us_reader" ] || return 0

    _us_python=""
    for _us_c in .venv/bin/python .venv/Scripts/python.exe; do
        [ -x "$_us_c" ] && _us_python="$_us_c" && break
    done
    [ -n "$_us_python" ] || _us_python="${AF_PYTHON:-}"
    [ -n "$_us_python" ] || return 0

    "$_us_python" "$_us_reader" --session-dir "$_us_session_dir" \
        --agent "$_us_agent" --repo-root "${AF_CODE_ROOT:-.}" 2>/dev/null || return 0
}

# Remove from a newline-separated list ($1) every line present in a second
# list ($2). Used to drop a concurrent peer's files from a gate scope (#101).
#
# The blank-line guard is not cosmetic: `grep -vxF` reads its pattern argument
# as one pattern PER LINE, so a single empty line in the drop list is an empty
# pattern, `-x` makes it match every line, and the entire scope would be
# filtered away -- a gate that silently checks nothing.
af_strip_lines() {
    _sl_list="${1:-}"
    _sl_drop=$(printf '%s\n' "${2:-}" | sed '/^[[:space:]]*$/d')
    if [ -z "$_sl_list" ] || [ -z "$_sl_drop" ]; then
        printf '%s' "$_sl_list"
        return 0
    fi
    printf '%s\n' "$_sl_list" | grep -vxF "$_sl_drop" || true
}

# af_stop_hook_active RAW
#
# Returns 0 when the hook input carries exactly one `stop_hook_active` set to
# `true`, 1 in every other case -- absent, false, unreadable.
#
# Read by string surgery, like af_tool_name_from_json, and for a stronger
# reason than there: the value is a JSON boolean literal, `true` or `false`,
# never a string, so no escape, quote or nesting can appear inside it. Parsing
# properly would mean an interpreter, and making Python a hard dependency of
# every stop hook is the defect #168 is already open about.
#
# Two occurrences mean a nested object carries the key as well, and this cannot
# say which one the editor meant -- unreadable, not guessed at.
af_stop_hook_active() {
    _sha_hits=$(printf '%s' "${1:-}" | grep -o '"stop_hook_active"[[:space:]]*:[[:space:]]*\(true\|false\)' || true)
    [ "$(printf '%s\n' "$_sha_hits" | grep -c .)" -eq 1 ] || return 1
    case "$_sha_hits" in
        *true) return 0 ;;
        *) return 1 ;;
    esac
}

# af_stop_loop_guard RAW AGENT GATES
#
# Returns control to the agent when a stop hook is already active, otherwise
# returns normally so the caller's gates run. Same contract as
# af_require_python: the happy path is a plain return, the unhappy path emits
# the verdict and exits.
#
# A blocking stop hook forces the agent to try again, and the editor re-invokes
# the hook on that attempt with `stop_hook_active: true`. Nothing read that
# field: implementer-stop.ps1 carried a comment describing this guard while 31
# blocking sites across four stop hooks ran without one, so a gate the retry
# cannot clear blocks the very retry it demanded.
#
# Two decisions worth stating, because neither is obvious:
#
#   * It speaks. A silent pass is indistinguishable from a gate that ran and
#     found nothing, and the only thing worse than a skipped gate is a skipped
#     gate nobody can see.
#   * An unreadable or absent field does NOT guard. The gates run exactly as
#     they do today. A loop is a cost; an unenforced gate is a defect, and the
#     rule here is to fail rather than pass on an unanswered question. Only a
#     single, explicit `true` turns the gates off.
#
# AGENT and GATES must be plain literals, for af_deny_no_python's reason.
af_stop_loop_guard() {
    af_stop_hook_active "${1:-}" || return 0
    printf '{"systemMessage":"%s:Stop -- gates NOT run: the input carries stop_hook_active true, so this is a re-invocation after a block and blocking again would loop. Skipped: %s. The verdict from the previous invocation stands -- act on it."}\n' "$2" "$3"
    exit 0
}
