#!/usr/bin/env bash
# Agent-scoped Stop hook for the test-writer agent.
#
# RED PHASE GATE (HARD — blocks test-writer if new tests do NOT fail)
#
# The Red phase requires that all newly written tests FAIL against the
# existing production code. If tests pass, the test-writer has not
# expressed a genuine requirement gap.
#
# Also checks provenance markers on newly created test files (H5).
#
# Frontmatter is retained for the selected-agent path. The native workspace
# dispatcher template is inactive until live role-policy acceptance (#586).

set -uo pipefail

# Root resolution AND the shared provenance detector both come from here.
# Without it af_has_provenance_marker exits 127, which `if !` reads as "no
# marker" -- Gate 2 flagged every new test file, marked or not (issue #175).
. "$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

# Read stdin (hook input JSON — required by protocol, and Gate 0 needs it)
stdin_raw=$(cat)

# Before Gate 0, because Gate 0 blocks too (issue #298).
af_stop_loop_guard "$stdin_raw" test-writer 'undeclared root files, red phase, provenance, no production code'
af_repo_gates "$stdin_raw" "$AF_SCRIPT_DIR/test-writer-stop.sh"

# ---------- Gate 0: no undeclared files at the repository root (#123) ----------
#
# Runs before the Red gate on purpose. The Red gate is skipped when no runner
# or no tests are found, and a scratch file left in the root is
# a mess whether or not the suite ran.
scratch=$(af_undeclared_scratch "$stdin_raw" test-writer | sed '/^[[:space:]]*$/d')
if [ -n "$scratch" ]; then
    scratch_list=$(printf '%s' "$scratch" | tr '\n' ',' | sed 's/,$//; s/,/, /g')
    echo "{\"hookSpecificOutput\": {\"hookEventName\": \"Stop\", \"decision\": \"block\", \"reason\": \"Undeclared files at the repository root: ${scratch_list}. You created these, and the task you were given never mentions them. Throwaway runners and verification scripts do not belong in the repository -- delete them, or put them under the system temp directory. If one of them really is a requested deliverable, it belongs in the directory its kind lives in (tests/ for tests, docs/ for documents), not the root.\"}}"
    exit 0
fi

# A missing runner, tests/ directory or collected test disables the Red gate
# only; provenance still runs (#473, the #12 rule).
red_not_run=""
output=""
exit_code=1
if ! af_resolve_pytest "$AF_CODE_ROOT"; then
    red_not_run="no pytest in the code root .venv or on PATH"
elif [ ! -d "tests/" ]; then
    red_not_run="no tests/ directory"
fi

# The NEW tests must fail, so only they run: `tests/` took hours in a Stop hook
# and any old red test anywhere satisfied the gate (#507).
red_files=()
while IFS= read -r _rf_line; do
    [ "${#_rf_line}" -gt 3 ] || continue
    case "$_rf_line" in 'D '*|' D'*) continue ;; esac
    _rf=${_rf_line:3}; _rf=${_rf##* -> }; _rf=${_rf#\"}; _rf=${_rf%\"}
    case "${_rf##*/}" in test_*.py|*_test.py) [ -f "$_rf" ] && red_files+=("$_rf") ;; esac
done <<<"$(git status --porcelain --untracked-files=all -- tests/ 2>/dev/null)"
if [ -z "$red_not_run" ] && [ "${#red_files[@]}" -eq 0 ]; then
    red_not_run="no changed test files"
fi

# ---------- Gate 1: Red phase — new tests must FAIL ----------

# The exit code has to be read from pytest itself. `output=$(pytest ...) || true`
# followed by `exit_code=$?` reads the status of `true`, which is 0 on every
# path — so this gate always took the "all tests PASS" branch and blocked every
# legitimate Red phase. Same bug, same fix as scan-secrets.sh (issue #123).
if [ -z "$red_not_run" ]; then
    output=$("${AF_PYTEST[@]}" "${red_files[@]}" -q --tb=line --no-header 2>&1)
    exit_code=$?

    # Exit code 0 = all tests pass → Red phase violation
    if [ "$exit_code" -eq 0 ]; then
        echo '{"hookSpecificOutput": {"hookEventName": "Stop", "decision": "block", "reason": "Red phase violation: all tests PASS. New tests must FAIL against the existing production code to express a genuine requirement gap. Ensure your tests assert behaviour that is not yet implemented."}}'
        exit 0
    fi

    # Exit code 5 = no tests collected → skip
    if [ "$exit_code" -eq 5 ]; then
        red_not_run="no tests collected"
    fi
fi

# Not every red is a red. A file that cannot be imported (exit 2) or a test that
# errors before it runs — missing fixture, fixture raising — never reaches the
# behaviour it claims to guard, and it stays red after a perfect implementation.
# Counting it as a satisfied Red phase sends the Green phase hunting for a defect
# that does not exist (issue #123, finding 2).
#
# Read off the summary line rather than the exit code: a missing fixture reports
# `1 error` and still exits 1, which is indistinguishable from a genuine failure
# by exit code alone. Measured 2026-08-24.
summary_line=$(printf '%s' "$output" | grep -v '^[[:space:]]*$' | tail -1)
if [ -z "$red_not_run" ] && { [ "$exit_code" -eq 2 ] || printf '%s' "$summary_line" | grep -qE '[0-9]+ error'; }; then
    detail=$(af_json_escape "$summary_line")
    echo "{\"hookSpecificOutput\": {\"hookEventName\": \"Stop\", \"decision\": \"block\", \"reason\": \"Red phase invalid: the suite reported collection or setup ERRORS, not test failures. A test that cannot be collected or set up never reaches the behaviour it claims to guard, and it stays red after a correct implementation. Fix the test construction — imports, syntax, fixtures, schema-less DataFrames — so the red comes from an assertion. Summary: ${detail}\"}}"
    exit 0
fi

# Tests are failing — Red phase satisfied. Now check provenance.

# ---------- Gate 2: Provenance markers on new test files (H5) ----------

# `git status` is global to the checkout, so a producer running alongside this
# one puts its new test files in this scope. Clearing the block below means
# writing `copilot:generated` -- "this agent produced the whole file" -- into a
# file this agent never opened (issue #101). Same subtraction the implementer
# and refactorer already make; the marker is the stronger claim of the two.
peer_edits=$(af_peer_edits "$stdin_raw" test-writer)

missing=""
while IFS= read -r line; do
    # Extract filename from git status (untracked ?? or added A)
    file=$(echo "$line" | sed 's/^.. //' | tr -d '"')
    if [ -n "$peer_edits" ] && printf '%s\n' "$peer_edits" | grep -qxF "$file"; then
        continue
    fi
    if [[ "$file" == *.py ]] && [ -f "$file" ]; then
        if ! af_has_provenance_marker "$file" generated; then
            missing="${missing}${file}, "
        fi
    fi
done < <(git status --porcelain --untracked-files=all "tests/" 2>/dev/null | grep -E '^\?\? |^A ')

if [ -n "$missing" ]; then
    missing="${missing%, }"  # trim trailing comma
    echo "{\"hookSpecificOutput\": {\"hookEventName\": \"Stop\", \"decision\": \"block\", \"reason\": \"Provenance violation: these new test files carry no copilot:generated marker anywhere: $(af_json_escape "$missing"). See instructions/provenance.instructions.md for where to put it.\"}}"
    exit 0
fi

# All gates passed
if [ -n "$red_not_run" ]; then
    echo "{\"systemMessage\": \"test-writer:Stop — Red gate NOT RUN (${red_not_run}); provenance OK\"}"
    exit 0
fi
summary=$(echo "$output" | tail -1)
echo "{\"systemMessage\": \"test-writer:Stop — Red gate PASS: tests are failing as expected. Provenance OK. Summary: ${summary}\"}"
exit 0
