# Workflow Logs

Structured YAML logs for agent workflows. One file per workflow.

## Schema

See the [documenter agent](../agents/documenter.agent.md) for the full YAML schema.

## Conventions

- **Filename:** `<workflow-id>.yaml`
- **Format:** YAML with 2-space indentation
- **Timestamps:** ISO 8601 in UTC, `Z` suffix (e.g., `2025-01-15T14:30:00Z`).
  A local offset is valid ISO 8601 and still wrong here: `started:` and
  `completed:` are stamped by two producers, and once they disagree a consumer
  subtracting them reports a workflow that finished before it began (#240).
  `check-workflow-log.py` rejects a log whose two stamps disagree.
- **`af_version`:** a semantic version or an explicit `null`, stamped by
  `documenter-stop` from `.github/.af-version` — never written by hand. It was
  the last header field a model transcribed, and 23 of 68 logs carried no value
  while 7 carried something that was not a version, which left the corpus
  unattributable to a framework release (#309). No version file means `null`: a
  source checkout is not a deployment. Anything you want to say *about* the
  version goes in the free-text `af_version_note:`, which nothing parses.
- **Retention:** 30 days locally, archive if long-term audit needed
- **Coverage:** `AF_WORKFLOW_LOG_COVERAGE` (`af-env.conf`) decides which
  workflows write one. At the default `all`, every workflow does — Review Only
  and Plan Only get a log-only documenter pass — so the cost series below has
  no holes. A missing log then means a workflow that was never recorded, which
  is a defect, not a cheap run.

## Measured, inferred, lower bound (#477)

Every field an AF report emits is one of four kinds, so an estimate never
reads as a fact:

| Kind | Meaning |
|---|---|
| `measured` | read from a machine-written record (billing attribute, hook log line, token count) |
| `inferred` | derived by a stated rule; the report names the rule id below |
| `lower_bound` | measured, but known to be incomplete: "at least", never "total" |
| `meta` | not a figure: versions, identifiers, paths, the declaration itself |

A field built on an inferred verdict is inferred, even when the numbers it sums
are measured: `credits_complete` is exact only if each session's `coverage` is.

Each report script declares the kind of every top-level field in `FIELD_KINDS`,
and its suite fails on an emitted field without one. The `cost:` block names its
inferred and lower-bound fields in its `kinds:` line (the rest are measured or
meta); the gate health report (`scripts/gate-health.py --json`) carries the full
map in `kinds` and a `rule` on every finding.

Rule ids:

- `log-head`: `coverage`. `full` only when `main.jsonl` opens with its
  `session_start` (after SessionStart hook spans) and, with `--store`, no line
  was lost past the last one read; see `coverage` below.
- `price-tier-fit`: `credits_by_kind`. Each request is priced at the cheapest
  tier whose `max_prompt_tokens` holds its prompt, a rule fitted on billed
  requests (#451), not specified by the vendor.
- `chars-per-token`: `by_entity`. Token footprints are characters / 4,
  request-weighted; the vendor tokenizer is not ours to run.
- `first-request`: `context_floor` (`--report`) and the context floor in the
  flight report. The input tokens of a log's first agent request, read as what
  every turn carries before any work: system prompt, catalogue, first message.
  A log that lost its head has no floor.
- `not-run-half`: gate health `not-run`. At least half of at least `--min-runs`
  runs reported NOT RUN, skipped or not measurable.
- `quiet-gate`: gate health `never-decided`. A gate able to block, deny or ask
  did none of them in at least `--quiet-runs` runs. Often fine.
- `declared-unseen`: gate health `never-ran`. Declared in `agent-hooks.json` or
  agent frontmatter, absent from every log read. A log opened mid-session can
  miss a hook that did run.

## Skill size versus usage (#549, #556)

The static context checker measures agent preloads and declared conditional
skill bodies separately. Its conditional total is the unique inventory across
agents (shared skills once), not a simultaneous per-request load. Its per-agent
declared upper bound assumes all that agent's declared conditional skills load;
it excludes tools, conversation, references and undeclared skill loads.

Neither that size estimate nor `by_entity.classes.skill` measures native
Copilot skill activation frequency: the latter describes catalogue entries.
The legacy `report-skill-reads.py` counts workflow-level file-read evidence, not
native `skill` tool calls. The Local debug-log collector does not provide that
Copilot-native activation report. This remains #556: report skill/agent counts
from session events with explicit coverage. Do not treat missing telemetry as
zero usage or infer per-skill credits from request-level billing. Body size
times activations can estimate newly loaded text, but not repeated context
delivery after loading, cache behavior, or billed cost.

## Flight report (#476)

`scripts/flight-report.py --session-dir <debug-log dir>` writes one
self-contained HTML page, `flight-<session>.html` in this directory, with five
panels:
- subagent lanes on one time axis;
- the context per request of each lane (input tokens, uncached + cached; not
  cost), with floor, median and max, and drops of more than half marked as
  inferred compactions (#479);
- a strip of this session's hook verdicts, from the `hook` spans in its own
  debug logs (#492);
- cost by agent × model;
- a log of starts, ends and non-silent verdicts.

It reads only the session's debug logs, loads nothing from the
network, and copies no prompt or argument text. The cost panel is `measured`
only at coverage `full`; otherwise it is a `lower_bound`.

## Tool-catalogue report (#221)

`scripts/tool-catalogue-report.py <debug-logs dir> [...]` prints, per MCP
server, the tokens its tool schemas add to every request next to how often its
tools were called, over the sessions of the last `--window-days` (default 30).
It states corpus size and date range, prints `BLOCKED` (exit 2) when there is
no session data or fewer than `--min-sessions` (default 10) in the window, and
never disables anything: `candidate` means delivered and never called, and the
decision stays with a human. A server dated outside the window is reported as
`not delivered in window` with its last-seen date.

Requests are also split by agent mode (share, mean catalogue tokens). An
agent's `tools:` frontmatter is the reviewed enablement for that agent, so the
server verdicts judge only the unrestricted catalogue (no agent); a server seen
only in an agent's list is `agent tools only`.

## The `cost:` block (ADVISORY)

Appended automatically by the documenter Stop hook
(`hooks/scripts/documenter-stop.ps1`/`.sh`), which runs
[`scripts/collect-session-cost.py`](../scripts/collect-session-cost.py) against
the chat debug log of the current session:

```yaml
cost:
  schema_version: 9
  collector: "collect-session-cost.py@9"
  kinds: { inferred: { coverage: log-head, credits_by_kind: price-tier-fit, by_entity: chars-per-token } }
  available: true
  coverage: full            # full | partial | truncated | gapped
  sessions: ["<session-id>"]
  requests: 205             # billed requests only
  unbilled_requests: 9
  no_usage_requests: 2      # no tokens and no billing: nothing to account for
  drift: { records: 1, of: 216, fields: [outputTokens] }   # omitted when none
  tokens: { input_uncached: 1259777, cached: 21963581, output: 234002 }
  credits: 2385.082
  rate_card: "models.json"  # null when the dump is absent or unusable
  credits_by_kind: { input_uncached: 852.1, cache_read: 602.7, output: 480.2, unexplained: 450.082 }
  by_model:
    claude-opus-5: { requests: 188, credits: 2363.735 }
  by_purpose:              # what the request was for, not who made it
    agent_work: { requests: 199, unbilled: 0, credits: 2290.082 }
    compaction: { requests: 6, unbilled: 0, credits: 95.0 }
    background: { requests: 0, unbilled: 9, credits: 0.0 }
  by_agent:                 # most expensive first; null when truncated
    main:
      totals: { invocations: 1, requests: 150, unbilled_requests: 9, input_uncached: 900000, cached: 18000000, output: 190000, credits: 2100.0 }
      by_model:
        claude-opus-5: { requests: 150, credits: 2100.0 }
      by_purpose:
        agent_work: { requests: 144, unbilled: 0, credits: 2005.0 }
        compaction: { requests: 6, unbilled: 0, credits: 95.0 }
        background: { requests: 0, unbilled: 9, credits: 0.0 }
    implementer:
      totals: { invocations: 3, requests: 55, unbilled_requests: 0, input_uncached: 359777, cached: 3963581, output: 44002, credits: 285.082 }
      by_model:
        claude-sonnet-5: { requests: 55, credits: 285.082 }
      by_purpose:
        agent_work: { requests: 55, unbilled: 0, credits: 285.082 }
  by_entity:                # what the payload carried, not what it cost
    available: true
    credits_attributable: false
    payloads: { system_prompt: 57, tools: 4, unreadable: 0 }
    classes:
      tool: { entities: 197, tokens_est_per_request: 61651 }
      instruction_attached: { entities: 4, tokens_est_per_request: 5062 }
      skill: { entities: 30, tokens_est_per_request: 3631 }
    tools_by_group:
      mcp:azure: { entities: 40, tokens_est_per_request: 17614, invoked: 3 }
      mcp:pylance: { entities: 19, tokens_est_per_request: 9926, invoked: 0 }
    customizations:
      testing.instructions.md: { applying: 0, skipped: 61, listed: 0, reason: "applyTo '**/test_*.py' did not match any attached files" }
      git-workflow.instructions.md: { applying: 61, skipped: 0, listed: 0 }
    rows: "<path>"          # .github/logs/cost/{workflow-id}.entities.ndjson
  facts: "<path>"           # .github/logs/cost/{workflow-id}.facts.ndjson
  environment: { vscode: "1.131.0", copilot_chat: "0.59.0" }
```

Reading it:

- **It is ADVISORY and always will be.** The source is
  `github.copilot.chat.agentDebugLog.fileLogging.enabled`, an experiment-flagged
  vendor setting Microsoft can switch off remotely. A missing block is normal and
  gates on it are forbidden.
- **`available: false` carries a `reason`** (`session_dir_missing`,
  `main_log_missing`, `log_unparseable`, `schema_drift`) and is never an error.
  `schema_drift` now means *every* request was unreadable. A record that drifts
  while others parse is subtracted, not fatal: the total stands and `drift`
  names the field, the log it came from, the count and the base, so the reader
  can judge the hole. A session is many logs — `main.jsonl` plus one per
  subagent — so drift confined to a single subagent's log is a different
  finding from drift in the main one, and `logs` is what tells them apart.
- **`no_usage_requests` is not `unbilled_requests`.** Unbilled requests spent
  tokens that were not charged; a no-usage request reported no tokens and no
  billing at all — an aborted or failed call. Counting the second as the first
  would put a failure inside a normal category.
- **`coverage` qualifies the number.** `truncated` means the log lost its own
  start — the rows begin mid-session, so the plan and Red phases are missing —
  and no total is emitted at all: a total would look complete while being
  biased downward. What removes the start is not established. An editor-side
  100 MB cap was assumed and does not hold: measured across 610 debug logs on
  one machine, only three exceeded 95 MB (231, 160 and 138 MB) and the 138 MB
  one still carried its first entry, written four days earlier. The detection
  does not depend on the mechanism, so the claim is dropped rather than
  replaced with another guess. `partial` means the session began after the
  workflow did, so earlier phases were never logged.
  Truncation is judged on `main.jsonl` alone: its first line must parse and be
  a `session_start` (#450), after any leading `hook`/`SessionStart` spans — the
  editor writes one per SessionStart hook before `session_start`, so every
  intact log of a hooked deployment begins with them (#467). Every subagent log
  carries its own `session_start`
  and a window reload writes another one mid-log, so a later one certifies
  nothing; measured, a 163 MB log began with a 469,188-character fragment and
  was reported `full`. A truncated block adds `earliest_ts`, the epoch-ms
  timestamp of the first event that survived, so the withheld total can be dated.
- **Withheld is never empty (#457).** Under `truncated` or `gapped`, `credits`,
  `credits_by_kind`, `by_model`, `by_purpose`, `by_agent` and `by_entity` are
  all `null`. `{}` would read as "cost nothing". What the requests that did
  survive add up to is still a fact, and it is rendered under a name that says
  what it is: `surviving: { requests, unbilled_requests, credits }`, a lower
  bound, never `totals`.
- **`gapped` is a store verdict.** With `--store` (below) the block aggregates
  everything the session store has read, not the log as it is now, so a log
  that lost its head *after* a snapshot is still `full`. `gapped` means the cut
  went past the last line the store had read: the lines in between are lost,
  and `gaps` dates each hole with `after_ts` (last request read) and
  `resumed_ts` (first one after the cut). `truncated` under `--store` means the
  head was already gone when the store first saw the log.
- **The block is a snapshot taken when the documenter finishes.** The
  coordinator's closing turns are not in it.
- **`requests` counts billed requests only**; requests without the billing
  attribute are counted separately as `unbilled_requests`, never as zero.
- **`input_uncached` excludes cached tokens** — the raw `inputTokens` field
  already includes them, so the two must never be added.
- **`by_agent` says which log each request came from**, keyed by the agent name
  in the filename; `main` is the parent session, deliberately not called
  `coordinator` — the file records where a request was made, not who authored
  it. The buckets reconcile against the totals, and `invocations` counts the
  log files, so an agent that ran and billed nothing still appears. It is
  `null`, not `{}`, when coverage is `truncated`: the split inherits the same
  downward bias as the totals.
- **The nested `by_model` resolves both axes on a joint key.** "The coordinator
  is expensive" and "opus is expensive" are different findings, and only the
  crossing distinguishes them — an agent that is costly *because of its model*
  is a routing decision, an agent that is costly on a cheap model is a prompt
  problem. Tokens and credits carry independent signals here too: a bucket can
  read far more tokens than another and still cost a fraction of it.
- **`by_purpose` says what a request was *for*, which is not the same question
  as who made it.** Compaction (`summarizeConversationHistory`) is the price of
  the session having grown too long, not of the agent whose turn happened to
  trigger it — measured at 292 of 6764 credits, 4.3%, on one real session, all
  of it inside the `main` bucket where it read as coordinator spend. The lever
  that reduces it is splitting the session or trimming context, not rewriting
  that agent's prompt. The split is rendered inside every agent bucket as well,
  including the buckets where it is uniform: an absent split must not mean both
  "uniform" and "not computed". `background` is always unbilled and is listed
  anyway, with its request count under `unbilled` — "it happened and cost
  nothing" is a different statement from "it did not happen". An unrecognised
  `debugName` lands in `other` and is never sorted into a known bucket; the
  block names only the bucket, and the raw `debugName` stays in the facts rows
  where it can be looked at without widening the block for every vendor string.
- **`credits_by_kind` splits the bill the way it is charged.** A cached token
  costs a tenth of an uncached one and an output token ten times it, so the
  three token counts and the single credit scalar cannot be crossed after the
  fact. The split is computed from the `models.json` price dump the editor
  writes next to the log, named in `rate_card`; without it the kinds are not
  guessed — everything lands in `unexplained` and `rate_card` is `null`.
  A model can carry several price tiers. Each request is priced at the
  cheapest tier whose `max_prompt_tokens` holds its prompt (uncached + cached
  input), and the facts row names it in `price_tier` (#451). On one model
  `long_context` cost five times `default`; pricing everything at `default`
  had put 82% of that model's long-prompt bill into `unexplained`. The rule is
  inferred from a fit on billed requests, not from a specification — which is
  why the tier is recorded.
- **`unexplained` is a named field, never a rounding.** Cache-*write* tokens are
  billed and never reported, so on models that charge for them the known kinds
  do not reach the invoice — measured at roughly 19% of a real session. That
  gap is stated rather than distributed across the kinds that *are* known,
  because a plausible total is worse than an honest one. The four kinds always
  sum to `credits`.
- **`by_entity` answers a different question from every block above it: not who
  spent the credits, but which *definitions* were in the payload they paid
  for.** The other blocks can only ever say "the coordinator on opus is
  expensive"; none of them can say *why* its prompt is large. This one names
  the tools, skills, agents and instruction files that were actually delivered,
  measured from the dumps the editor wrote next to the log — not from the
  source files on disk, which is the difference between what shipped and what
  exists.
- **`classes` is a closed set:** `tool`, `instruction_attached`,
  `skill`, `agent`, `instruction`. The example above shows only the three a
  particular session happened to carry; a session with no agent descriptions in
  its prompt emits no `agent` row. The set is pinned against the collector's
  own taxonomy by `test-session-cost.ps1`, because this document fell three
  schema versions behind unnoticed once already (issue #227).
- **`credits_attributable: false` is rendered in the block, not only here.** An
  entity's tokens are inside a request's `inputTokens`, and a request-level
  billing record cannot be split by which span of the prompt produced it. A
  per-entity credit figure could only be invented by dividing, so none is
  emitted at any grain — not in the block, not in the rows. What is honest is
  the footprint, how many requests carried it, and how often it was used.
- **`tokens_est_per_request` is an estimate and says so in its name.** It is
  characters over four, the usual English rule of thumb; the vendor's tokenizer
  is not ours to run. It is a *request-weighted mean*, because the payload
  changes during a session — picking one payload would be a choice, averaging
  over the requests that carried each one is a measure.
- **`invoked` appears only where it is complete.** Tool calls are logged, so
  tool groups carry a count and a group with `invoked: 0` is the finding the
  block exists for: definitions shipped on every request and called on none. A
  skill or an agent description is *read* by the model, not called — a zero
  next to its token count would read as "never used" when it means "not
  measurable", so none is emitted.
- **`tools_by_group` can merge two MCP servers, never split one.** VS Code
  prefixes MCP tools `mcp_{server}_{tool}` and server names contain underscores
  themselves, so the boundary is not recoverable from the name; grouping on the
  first token is deliberate. The direction of the error matters: the question
  is whether a whole server earns its place in the payload, and a merge keeps
  that answerable while a split would not.
- **`customizations` reports instruction and chat-mode resolutions, never-applied
  first, with the skip reason.** The reason is the actionable half — it says
  whether the fix is to narrow the `applyTo` pattern or to remove the file.
  Measured on one real session: four of seven instruction files were skipped on
  all 61 resolutions, every one of them for `applyTo` patterns that matched no
  attached file. Note the denominator: only resolutions are counted, not
  requests, so `61` is not a share of that session's 808 requests.
- **The payload *kind* comes from which attribute named the file**
  (`systemPromptFile` vs `toolsFile`), never from the filename. `payloads`
  counts how many of each were read and how many could not be; an unreadable
  dump is counted there rather than dropping the block, so a session with one
  bad payload still attributes the rest.
- **It degrades like everything else.** `available: false` with
  `payload_not_named` (no request named a dump) or `payload_dumps_unreadable`
  (named but gone or unparseable — dumps expire with the log); `by_entity: null`
  under `coverage: truncated`, where each row is still accurate but the request
  set behind the weighting is not.
- **`rows` names the entity artifact** (`--entities-out`, NDJSON) and it is a
  **different grain from the facts file: one row is one definition inside one
  delivered payload, not one request.** The two must never be joined and summed.
  `requests` on a row is a *multiplier*, not something the row did: adding it up
  counts each request once per definition it carried — on a real session, 158300
  against 808 requests actually made. The fan-out is left visible as a column
  rather than materialised as duplicate rows, the header states the grain
  and `credits_attributable: false`, and there is no credit column to sum.
- **`facts` names the per-request artifact** (`--facts-out`, NDJSON, one row per
  request). The debug log expires with the session store; a row that was never
  extracted while it existed answers no question ever again. The aggregates
  above are computed *from* those rows, so the block cannot disagree with them.
  The rows carry dimensions the block does not render — request purpose (agent
  work, compaction, background), the parent span, the prompt and tool payload
  files, reasoning effort — and contain numbers and identifiers only: no prompt
  text is ever extracted, which is what makes the file keepable at all. The rows
  are
  still written under `coverage: truncated`, where the aggregates are withheld:
  each row is individually accurate, only the *set* is incomplete, and the
  header row records the coverage so nobody re-aggregates them as a total.
- **Both artifacts are written to `.github/logs/cost/`**, named after the
  workflow, by `documenter-stop` on every finalising call. They sit under this
  directory's `.gitignore`, whose `*` covers subdirectories, so they are never
  committed — the same rule, for the same lineage of data, as the workflow logs
  themselves.
- **They accumulate; they are never replaced.** A workflow can span several
  chat sessions while the collector reads one at a time, so a later call adds
  only the rows the file does not already carry: keyed on the request for
  facts, on the payload and definition for entities. Overwriting would make the
  last session the only one that ever existed, and by then the log the earlier
  rows came from is gone. Each session contributes one header, because the
  coverage and the rate card the rows were priced under belong to the session,
  not to the file. Re-running a session already in the file adds nothing, which
  is why the collector can run on every finalising call while the YAML block —
  which cannot carry a duplicate key — is still written once.
- **The numbers never pass through a language model.** The hook appends the
  script's output verbatim; no agent reads the debug log (a session log reaches
  tens of megabytes and contains every prompt verbatim).

### The session store (#457)

Extracted once, when a workflow finishes, a long session was gone before anyone
read it: the log loses its head at a moment nobody controls, and 18 of 43 logs
on one machine no longer started with `session_start`, at sizes from 1 to 231 MB.
No safe interval follows from the size, so the store is refreshed as often as
the session gives a chance to:

- **`cost-snapshot`** runs on every `Stop` and `SubagentStop` (global hooks in
  `agent-hooks.json`). It starts the collector with `--store
  .github/logs/cost/sessions --snapshot` in the background and answers `{}` at
  once, so no turn waits for it. `documenter-stop` passes `--store` too: its
  block is the union, and its `--facts-out` rows include what the log has
  since lost.
- **Incremental.** A log whose first 4 KB still hash the same was only
  appended to, so only the bytes past the stored offset are read. A full pass
  over a 92 MB log took 2.8 s; a tail takes milliseconds. A line without its
  newline is still being written and is left for the next run.
- **Continuity is proven, not assumed.** When a log's head changed, the last
  line read is looked for in the new file, by hash. Found, nothing in between
  was lost and reading resumes after it; a cut that landed inside that line is
  recognised by the hash of its last 256 bytes. Not found, the store records a
  gap. Only hashes are kept: a line is a prompt. Measured on a live session:
  its log was cut from 99.8 MB to 81.7 MB between two snapshots, the last line
  read survived, and the next snapshot read only the 23 MB after it, no gap.
- **One store per session**, `{session}.facts.ndjson` beside
  `{session}.state.json` (offsets, hashes, gaps, coverage). Rows are keyed on
  the request, as in the workflow artifact, so a re-read adds nothing. A lock
  file keeps two hooks firing at once from both appending; a lock older than
  five minutes belongs to a crashed run and is taken over.
- **The total across sessions** comes from the store, not from the workflow
  artifacts, which overlap when two workflows share a chat session:

  ```
  python .github/scripts/collect-session-cost.py --report .github/logs/cost/sessions
  ```

  (VS Code task `metrics: session cost`.)

  `credits_complete` sums only sessions whose every request is in the store;
  `credits_lower_bound` sums every row held, including sessions with a gap or a
  lost head. The two are never merged into one number. Its `kinds:` line marks
  `requests`, `unbilled_requests` and `by_model` as lower bounds too: they sum
  the same rows. `context_floor` gives min, median and max of the first request's
  input tokens over the complete sessions (#479): what an empty turn reads, the
  direct measure #221 estimated.

Regression tests: `scripts/test-session-cost.ps1`.

## Copilot-native usage block (#587)

The documenter Stop hook appends a separate `copilot_usage:` block when the
Agent Host event store is available. It reads the exact session's incremental
SQLite snapshot written by `cost-snapshot`; it does not search for a recent
session or use the legacy debug-log cost as a substitute when native events
exist.

```yaml
copilot_usage: {"available":true,"coverage":"full","unit":"nano-AIU","nano_aiu_total":123456789,"nano_aiu_lower_bound":123456789,"retention":"unknown","otel":"unknown"}
```

`totalNanoAiu` is GitHub's reported Nano-AIU value; it is not converted to
credits or currency. `nano_aiu_total` is present only with full event coverage;
otherwise it is withheld and any surviving amount is explicitly a lower bound.
Missing events, incomplete usage records, and unknown retention or OTel
configuration remain explicit. Hook success is never interpreted as a gate
PASS. The block contains a one-way session hash rather than a raw session ID
and no prompt or hook output text.

## The `agent_invocations:` block

Also appended by `documenter-stop`, from the filenames the editor writes for
each subagent call (`runSubagent-{agent}-{id}.jsonl`):

```yaml
agent_invocations:
  observed:
    implementer: 2
    test-writer: 1
  claimed_without_invocation:
    - arbiter
```

Reading it:

- **`observed` is a lower bound.** It counts one chat session. A workflow
  resumed in a later window records only the session that finalised it.
- **`claimed_without_invocation` lists agents named in `steps[]` with no
  invocation log.** For a workflow that ran in a single session, that list is
  the set of steps that did not happen. A log once carried a complete
  `agent: arbiter` step — action, verdict, review findings — for an arbiter
  nobody called (issue #173).
- **Nothing gates on it, deliberately.** A multi-session workflow would fail a
  block it did not deserve, and a hook that fails honest work gets switched off.
  The contradiction is written down instead, where a reader meets it without
  having to reconstruct anything.
- **The names never pass through a language model.** They come from a
  directory listing.

Regression tests: `scripts/test-agent-invocations.ps1`.

## Never committed

The `.gitignore` in this directory keeps every log out of version control. It is
part of the deployed payload, so the rule arrives with the framework instead of
relying on someone adding it to the project's own `.gitignore` — and being
directory-scoped, it cannot clobber that file.

Two independent reasons, either sufficient on its own:

1. **Sensitivity.** `trigger:` holds the user request verbatim. Anything pasted
   into a prompt — a token, a customer name, an internal path — would be
   committed with it.
2. **Irrelevance.** These logs describe how the framework worked, not what the
   project does. They are neither source, nor documentation, nor audit evidence
   for the product.

A `.gitignore` does not untrack files that were committed before it existed.
If `git ls-files .github/logs` returns anything, removing it is a deliberate,
human-owned step — the framework will not do it for you.

## Generating Summaries

Use the workflow-summary prompt:

```
/af-workflow-summary <workflow-id>
```

Or ask the documenter agent directly.
