#!/usr/bin/env bash
# Agent-scoped Stop hook for the documenter agent.
#
# DOCUMENTATION ARTIFACT GATE (HARD — blocks documenter FINALISATION if
# required artifacts are missing)
#
# Verifies the documenter has produced the required workflow artifacts:
#   1. YAML workflow log in .github/logs/{workflow-id}.yaml
#   2. Retro snippet in $RETRO_DIR/{workflow-id}.md (default
#      .github/retros/auto/) -- but only when
#      the workflow log shows there was something to learn (issue #27)
#
# The gate applies only to finalisation, which is recognised by the plan file
# being marked COMPLETED. Any documenter call made before the workflow ends
# terminates without these artifacts — see Gate 0.
#
# Frontmatter is retained for the selected-agent path. The native workspace
# dispatcher template is inactive until live role-policy acceptance (#586).

set -uo pipefail

# Root, config and interpreter come from this script's location, never from
# the cwd the agent happens to run in (issue #54).
. "$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/_common.sh"
# Read stdin (hook input JSON — required by protocol).
# It carries session_id and transcript_path, which is how the cost block below
# locates the debug log; both name the PARENT session even inside a subagent
# (measured 2026-08-03), so no session has to be guessed.
stdin_raw=$(cat)

# The artifact gates below block, and re-running them on an unchanged tree
# reaches the same verdict (issue #298).
af_stop_loop_guard "$stdin_raw" documenter 'workflow artifacts, retro'

# Derive workflow-id from current branch
branch=$(git branch --show-current 2>/dev/null || echo "")
if [[ ! "$branch" =~ ^agent/(.+)$ ]]; then
    echo '{"systemMessage": "documenter:Stop — not on agent/ branch, artifact gate skipped"}'
    exit 0
fi

workflow_id="${BASH_REMATCH[1]}"
missing=()

BASE_BRANCH=$(af_conf_get BASE_BRANCH dev)

# ---------- Gate 0: Which lifecycle is this? ----------
#
# The documenter can be called before the workflow ends as well as to finalise
# it. This gate used to fire on both, so a mid-workflow call
# could only terminate by inventing a COMPLETED workflow log and retro for a
# workflow still running — the hook mechanically compelled the false artifact
# it existed to guarantee (issue #72).
#
# Intent is not on stdin, so it is read off the artifacts: a plan marked
# COMPLETED is the documenter's own claim that it finalised, and a workflow log
# reporting a terminal status is the same claim in the other file.

plan_info=$(af_plan_lifecycle "$workflow_id" "$AF_CODE_ROOT")
plan_found="${plan_info%%|*}"
plan_rest="${plan_info#*|}"
plan_status="${plan_rest%%|*}"

if [ "$plan_found" != "1" ]; then
    # Unclassifiable is not the same as fine, and saying nothing would repeat
    # the defect this gate is meant to prevent. Completeness is still enforced
    # once, by the compliance-checker post-flight gate.
    #
    # Review Only and Plan Only never write a plan file, so this branch is the
    # only place their log-only documenter call is observable at all. The
    # notice below is advisory on purpose: a mid-workflow documenter call has
    # no log yet and must not be blocked for it (issue #210).
    coverage=$(af_conf_get AF_WORKFLOW_LOG_COVERAGE all)
    coverage_note=""
    if [ "$coverage" = "all" ] &&
       [ ! -f ".github/logs/${workflow_id}.yaml" ] &&
       [ ! -f ".github/logs/${workflow_id}.yml" ]; then
        coverage_note=" NOTE: AF_WORKFLOW_LOG_COVERAGE=all and .github/logs/${workflow_id}.yaml does not exist — if this call is finalising the workflow, write the log now; a run without one is indistinguishable from a cheap run."
    fi
    echo "{\"systemMessage\": \"documenter:Stop — no plan file names 'agent/${workflow_id}', so a mid-workflow call cannot be told from finalisation; artifact gate not applied. Completeness is enforced by the compliance-checker post-flight gate.${coverage_note}\"}"
    exit 0
fi

# The plan status is a word an agent maintains by hand; the workflow log is an
# artifact the run produced. Requiring the plan alone let one unset word silence
# the schema check, the timestamps, the cost block and the invocation census at
# once — the gate's own failure disabled every measurement behind it (issue
# #252). Either source asserting an end is now enough.
#
# The match is deliberately looser than the schema's closed set: a status of
# COMPLETED-WITH-ISSUES is invalid and must reach the checker that says so,
# rather than exit here and take the measurements with it.

lifecycle_note=""

if [ "$plan_status" != "COMPLETED" ]; then
    log_status=""
    for candidate in ".github/logs/${workflow_id}.yaml" ".github/logs/${workflow_id}.yml"; do
        [ -f "$candidate" ] || continue
        log_status=$(sed -n 's/^status:[^A-Za-z]*\([A-Za-z][A-Za-z0-9_-]*\).*/\1/p' "$candidate" |
                     head -n 1 | tr '[:lower:]' '[:upper:]')
        [ -n "$log_status" ] && break
    done
    case "$log_status" in
        COMPLETED*|FAILED*|ESCALATED*)
            lifecycle_note=" — NOTE: plan status is ${plan_status:-unset} but the workflow log reports ${log_status}, so this call was treated as finalisation; one of the two is wrong and should be corrected"
            ;;
        *)
            echo "{\"systemMessage\": \"documenter:Stop — plan status is ${plan_status:-unset}, not COMPLETED: treated as a mid-workflow documenter call, artifact gate not applied.\"}"
            exit 0
            ;;
    esac
fi

# ---------- Gate 1: Workflow log YAML ----------

if [ ! -f ".github/logs/${workflow_id}.yaml" ] && [ ! -f ".github/logs/${workflow_id}.yml" ]; then
    missing+=("workflow log (.github/logs/${workflow_id}.yaml)")
fi

# ---------- Gate 2: Retro snippet ----------
#
# One destination. The bare root path used to be accepted too, which did not
# resolve the ambiguity but preserved it: a documenter writing to the wrong
# place was indistinguishable from one writing to the right place (issue #98).
# A legacy file is named rather than silently ignored.
#
# Whether a retro is owed at all is decided from the log, not from the
# documenter's account of its own run (issue #27). WHERE it is owed comes from
# `RETRO_DIR`, because the default destination is gitignored and a project that
# wants retros as reviewable history must be able to say so (issue #117).

retro_dir=$(af_retro_dir)
retro_note=""
retro_strays=$(af_retro_strays "$workflow_id")
retro_kept=$(af_retro_strays "$workflow_id" kept)
kept_note=""
if [ -n "$retro_kept" ]; then
    kept_note=" -- left '${retro_kept}' in place: it is tracked and RETRO_DIR is gitignored, so moving or deleting it would take it out of version control (#109)"
fi
if [ -f "${retro_dir}/${workflow_id}.md" ]; then
    if [ -n "$retro_strays" ]; then
        missing+=("a single retro -- it was written twice, also at '${retro_strays}'; delete the copy outside RETRO_DIR, ${retro_dir}/${workflow_id}.md is the one that counts")
    fi
else
    retro_verdict=$(af_retro_required "$workflow_id")
    retro_reason="${retro_verdict#*|}"
    # A misplaced retro is a defect whether or not one was owed: the default
    # location is gitignored, so it would be written, counted and lost (#176).
    if [ -n "$retro_strays" ]; then
        missing+=("retro snippet at its configured path -- found '${retro_strays%% *}', which is not the configured destination; move it to ${retro_dir}/${workflow_id}.md")
    elif [ "${retro_verdict%%|*}" = "1" ]; then
        missing+=("retro snippet (${retro_dir}/${workflow_id}.md), required because ${retro_reason}${kept_note}")
    else
        retro_note=" -- no retro required (${retro_reason})"
    fi
fi
retro_note="${retro_note}${kept_note}"

# ---------- Verdict ----------

if [ ${#missing[@]} -gt 0 ]; then
    list=$(IFS='; '; echo "${missing[*]}")
    echo "{\"hookSpecificOutput\": {\"hookEventName\": \"Stop\", \"decision\": \"block\", \"reason\": \"Documentation phase violation: required artifacts missing for workflow '${workflow_id}': $(af_json_escape "$list"). Create these files before completing.${lifecycle_note}\"}}"
    exit 0
fi

# ---------- Gate 3: Workflow log schema (issue #137) ----------
#
# The log has had a schema in documenter.agent.md all along and nothing ever
# read a log against it, so the schema recorded an intention while the corpus
# recorded a habit: measured over 55 logs, 16 use a `status` or a `verdict`
# outside the vocabulary they were given and two are not valid YAML at all.
#
# Vocabulary blocks, because it is a choice the documenter can correct.
# `summary.retries` and `summary.escalations` are NOT checked here — they are
# derived from the steps and rewritten, on the same principle that stamps the
# timestamps below (issue #91).

schema_note=""
log_path=".github/logs/${workflow_id}.yaml"
[ -f "$log_path" ] || log_path=".github/logs/${workflow_id}.yml"
schema_checker=".github/hooks/scripts/check-workflow-log.py"
if [ -f "$schema_checker" ]; then
    schema_py=""
    for c in .venv/bin/python .venv/Scripts/python.exe; do
        [ -x "$c" ] && schema_py="$c" && break
    done
    [ -z "$schema_py" ] && schema_py="$AF_PYTHON"

    if [ -n "$schema_py" ]; then
        schema_out=$("$schema_py" "$schema_checker" --log "$log_path" --fix-counters 2>&1)
        schema_code=$?
        if echo "$schema_out" | grep -q 'derived '; then
            schema_note=" + counters derived from steps"
        fi
        if [ "$schema_code" -eq 1 ]; then
            detail=$(echo "$schema_out" | grep -v 'derived ' | af_json_escape)
            echo "{\"hookSpecificOutput\": {\"hookEventName\": \"Stop\", \"decision\": \"block\", \"reason\": \"Workflow log schema violation for '${workflow_id}': ${detail}. Fix the log, then finish. Use the vocabulary in your Workflow Log Schema: status is COMPLETED, FAILED or ESCALATED; a step verdict is APPROVED, REJECTED, ESCALATE, RESOLVED, COMPROMISE, NEEDS_CLARIFICATION or null. Do not invent a value to describe a state the schema has no word for — say it in 'action:' instead.\"}}"
            exit 0
        fi
    fi
fi

# ---------- Stamped header fields (ADVISORY — never blocks, never fails the hook) ----------
#
# Stamped here rather than written by the documenter so the values never pass
# through a language model. Measured: a documenter wrote a `completed:` six and
# a half hours into the future, in the same output that declared "zero
# fabricated data" — and every gate downstream accepted it, because they check
# that the field is present, and an invented value is present (issue #91).
#
# `completed:` is now: this hook fires when the documenter finishes. `started:`
# is the branch's oldest commit, the same approximation the cost collector
# already uses for --workflow-start. Anything the documenter left behind is
# replaced rather than joined — two `completed:` keys is a YAML file whose
# meaning depends on which one the parser reaches last.
#
# Both are UTC. `%ct` is asked for rather than `%cI` because `%cI` carries the
# committer's local offset, so the two fields arrived in different
# representations and a reader subtracting them got a negative duration
# (issue #240).
#
# `af_version:` joined them for the same reason (issue #309). It was the last
# header field a model transcribed by hand, out of a file with three lines it
# had to pick one of, and across 68 logs 23 carried no value and 7 carried
# something that was not a version — `n/a`, `not measured`, and in one case the
# instruction "read from .github/.af-version" written into the field verbatim.
# No readable version file stamps `null`: a source checkout is not a deployment
# and has no version to claim, and a recorded absence is analysable where a
# missing key is not.

stamp_note=""
log_path=".github/logs/${workflow_id}.yaml"
[ -f "$log_path" ] || log_path=".github/logs/${workflow_id}.yml"

if [ -f "$log_path" ]; then
    completed_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    started_epoch=$(git log --format=%ct "${BASE_BRANCH}..HEAD" 2>/dev/null | tail -1)
    started_at=""
    if [ -n "$started_epoch" ]; then
        # GNU date takes @epoch, BSD/macOS date takes -r epoch.
        started_at=$(date -u -d "@${started_epoch}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
            || date -u -r "${started_epoch}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
    fi
    [ -n "$started_at" ] || started_at="$completed_at"

    af_version="null"
    if [ -f ".github/.af-version" ]; then
        version_value=$(sed -n 's/^[[:space:]]*version:[[:space:]]*\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)[[:space:]]*$/\1/p' \
            ".github/.af-version" 2>/dev/null | head -1)
        [ -n "$version_value" ] && af_version="\"${version_value}\""
    fi
    # Between release cuts the commit is what identifies a deploy (#426, #429).
    af_commit="null"
    if [ -f ".github/.af-version" ]; then
        commit_value=$(sed -n 's/^[[:space:]]*commit:[[:space:]]*\([0-9a-f]\{12\}\(-dirty\)\{0,1\}\)[[:space:]]*$/\1/p' \
            ".github/.af-version" 2>/dev/null | head -1)
        [ -n "$commit_value" ] && af_commit="\"${commit_value}\""
    fi

    stamp_tmp=$(mktemp)
    # Top-level keys only: a `started:` indented inside a step belongs to that
    # step and is none of this hook's business. `af_version_note:` is the
    # documenter's own field and is deliberately not matched here.
    if awk -v s="started: \"${started_at}\"" -v c="completed: \"${completed_at}\"" -v v="af_version: ${af_version}" -v k="af_commit: ${af_commit}" '
        /^(started|completed|af_version|af_commit):/ { next }
        { print }
        /^workflow_id:/ && !ins { print s; print c; print v; print k; ins = 1 }
        END { if (!ins) { print s; print c; print v; print k } }
    ' "$log_path" > "$stamp_tmp" 2>/dev/null && [ -s "$stamp_tmp" ]; then
        mv "$stamp_tmp" "$log_path"
        stamp_note=" + header fields stamped"
    else
        rm -f "$stamp_tmp"
    fi
fi

# ---------- Cost block (ADVISORY — never blocks, never fails the hook) ----------
#
# Appended here rather than written by the documenter so the numbers never pass
# through a language model. A vendor setting being off is not a framework
# failure, so every path below degrades silently.

cost_note=""
log_path=".github/logs/${workflow_id}.yaml"
[ -f "$log_path" ] || log_path=".github/logs/${workflow_id}.yml"

sid=$(printf '%s' "$stdin_raw" | grep -o '"session_id"[[:space:]]*:[[:space:]]*"[^"]*"\|"sessionId"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
transcript=$(printf '%s' "$stdin_raw" | grep -o '"transcript_path"[[:space:]]*:[[:space:]]*"[^"]*"\|"transcriptPath"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')

if [[ "$sid" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    python_exe=""
    for c in .venv/bin/python .venv/Scripts/python.exe; do
        [ -x "$c" ] && python_exe="$c" && break
    done
    if [ -z "$python_exe" ]; then
        # AF_PYTHON is already validated, not merely resolved: on Windows
        # `python3` is the Store stub -- present on PATH, executes nothing.
        python_exe="$AF_PYTHON"
    fi

    if [ -n "$python_exe" ]; then
        cost_dir="$(dirname "$log_path")/cost"
        native_store="${cost_dir}/copilot-sessions"
        events_root="${AF_SESSION_EVENTS_ROOT:-${HOME}/.copilot/session-state}"
        events_file="${events_root}/${sid}/events.jsonl"
        if [ -n "$transcript" ] && [ "$(basename "$transcript")" = "events.jsonl" ] &&
            [ "$(basename "$(dirname "$transcript")")" = "$sid" ]; then
            events_file="$transcript"
        fi

        chat_dir=""
        session_dir=""
        legacy_log=""
        if [ -n "$transcript" ]; then
            chat_dir=$(dirname "$(dirname "$transcript")")
            session_dir="${chat_dir}/debug-logs/${sid}"
            legacy_log="${session_dir}/main.jsonl"
        fi
        native_collector=".github/scripts/copilot_session_events.py"
        native_database="${native_store}/${sid}.sqlite3"

        if [ -f "$events_file" ] || [ -f "$native_database" ] || [ ! -f "$legacy_log" ]; then
            if [ -f "$native_collector" ]; then
                report_args=(--session-id "$sid" --store "$native_store" --report)
                if block=$("$python_exe" "$native_collector" "${report_args[@]}" 2>/dev/null) && [ -n "$block" ]; then
                    if grep -q '^copilot_usage:' "$log_path" 2>/dev/null; then
                        cost_note=" + Copilot usage already recorded"
                    else
                        printf '\n%s\n' "$block" >> "$log_path"
                        cost_note=" + Copilot usage block appended"
                    fi
                fi
            fi
        elif [ -f ".github/scripts/collect-session-cost.py" ]; then
            # Legacy debug-log reader remains for sessions that actually provide that source.
            collector=".github/scripts/collect-session-cost.py"
            args=(--session-dir "$session_dir")
            oldest=$(git log --format=%ct "${BASE_BRANCH}..HEAD" 2>/dev/null | tail -1)
            if [ -n "$oldest" ]; then
                args+=(--workflow-start "$((oldest * 1000))")
            fi
            args+=(--facts-out "${cost_dir}/${workflow_id}.facts.ndjson")
            args+=(--entities-out "${cost_dir}/${workflow_id}.entities.ndjson")
            args+=(--store "${cost_dir}/sessions")

            if block=$("$python_exe" "$collector" "${args[@]}" 2>/dev/null) && [ -n "$block" ]; then
                if grep -q '^cost:' "$log_path" 2>/dev/null; then
                    cost_note=" + cost artifacts updated"
                else
                    printf '\n%s\n' "$block" >> "$log_path"
                    cost_note=" + cost block appended"
                fi
            fi
        fi
    fi
fi

# ---------- Agent invocations (ADVISORY — never blocks) ----------
#
# Which subagents actually ran, read from the editor's own subagent log
# filenames so the record never passes through a language model. Measured: a
# Deep-tier workflow log carried a complete `agent: arbiter` step — action,
# verdict, review findings — for an arbiter that was never invoked, and only
# the coordinator's cross-check caught it (issue #173).
#
# Advisory rather than blocking, on purpose. The count covers one chat session,
# so a workflow resumed in a later window would fail a gate it did not deserve,
# and a hook that fails honest work is a hook that gets switched off (#108).
# The contradiction is written into the log instead, where any reader meets it.

invocation_note=""
log_path=".github/logs/${workflow_id}.yaml"
[ -f "$log_path" ] || log_path=".github/logs/${workflow_id}.yml"

# Appending twice would produce a duplicate YAML key; first write wins.
if ! grep -q '^agent_invocations:' "$log_path" 2>/dev/null; then
    sid=$(printf '%s' "$stdin_raw" | grep -o '"session_id"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
    transcript=$(printf '%s' "$stdin_raw" | grep -o '"transcript_path"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')

    if [ -n "$sid" ] && [ -n "$transcript" ]; then
        chat_dir=$(dirname "$(dirname "$transcript")")
        session_dir="${chat_dir}/debug-logs/${sid}"

        recorder=".github/hooks/scripts/collect-agent-invocations.py"
        inv_python=""
        for c in .venv/bin/python .venv/Scripts/python.exe; do
            [ -x "$c" ] && inv_python="$c" && break
        done
        if [ -z "$inv_python" ]; then
            inv_python="$AF_PYTHON"
        fi

        if [ -n "$inv_python" ] && [ -f "$recorder" ]; then
            if block=$("$inv_python" "$recorder" --session-dir "$session_dir" --log "$log_path" 2>/dev/null) && [ -n "$block" ]; then
                printf '\n%s\n' "$block" >> "$log_path"
                invocation_note=" + agent invocations measured"
                case "$block" in
                    *claimed_without_invocation*)
                        invocation_note="${invocation_note} (steps name agents with no invocation log — check them)"
                        ;;
                esac
            fi
        fi
    fi
fi

# ---------- Scratch task audit (ADVISORY — never blocks) ----------
#
# createAndRunTask writes its payload into .vscode/tasks.json, so every one-off
# invocation becomes a permanent entry. Report the leftovers at workflow end;
# the human decides whether to keep or prune them.

scratch_note=""
checker=".github/hooks/scripts/check-scratch-tasks.py"
if [ -f "$checker" ] && [ -f ".vscode/tasks.json" ]; then
    scratch_py=""
    for c in .venv/bin/python .venv/Scripts/python.exe; do
        [ -x "$c" ] && scratch_py="$c" && break
    done
    if [ -z "$scratch_py" ]; then
        scratch_py="$AF_PYTHON"
    fi
    if [ -n "$scratch_py" ]; then
        found=$("$scratch_py" "$checker" ".vscode/tasks.json" 2>/dev/null)
        if [ -n "$found" ]; then
            count=$(printf '%s\n' "$found" | grep -c .)
            joined=$(printf '%s' "$found" | tr '\n' ';' | sed 's/;$//')
            scratch_note=" + scratch tasks to prune (${count}): ${joined}"
        fi
    fi
fi

# The plan-status HARD gate in documenter.agent.md had no checker but its maker
# (#252 remainder). This is the checker. It runs LAST: the stamps, cost block
# and invocation census above are already written, so blocking here loses no
# measurement. FAILED/ESCALATED logs stay a note -- the plan has no such status.
if [ "$plan_status" != "COMPLETED" ] && [ "${log_status:-}" = "COMPLETED" ]; then
    reason="Plan status gate: plan status is ${plan_status:-unset} but the workflow log reports COMPLETED -- set the plan's Status line to COMPLETED (or correct the log if the workflow did not finish). Measurements were already written.${retro_note}${schema_note}${stamp_note}${cost_note}${invocation_note}"
    echo "{\"hookSpecificOutput\": {\"hookEventName\": \"Stop\", \"decision\": \"block\", \"reason\": \"$(af_json_escape "$reason")\"}}"
    exit 0
fi

echo "{\"systemMessage\": \"documenter:Stop — artifact gate PASS for '${workflow_id}'${lifecycle_note}${retro_note}${schema_note}${stamp_note}${cost_note}${invocation_note}${scratch_note}\"}"
exit 0
