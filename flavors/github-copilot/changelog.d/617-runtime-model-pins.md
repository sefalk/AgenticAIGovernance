### Changed

- **Model tier defaults are Copilot runtime model IDs (#617).** VS Code
  documents the runtime ID — the catalogue `id` — as Copilot's `model:` format
  and display names as the Local format. Display names still resolve under
  Copilot today, so this aligns the format rather than fixing a broken pin; the
  #617 canary confirmed that runtime IDs resolve and that an unresolvable list
  entry is skipped silently in favour of the next. `AF_MODEL_DEFAULT_*` in the
  framework `af-env.conf` now reads PREMIUM `claude-opus-5.5, gpt-6-astra`,
  BALANCED `claude-sonnet-5.5, gpt-6.1-sol`, EFFICIENT `claude-haiku-5.5,
  gpt-6-luna`; comma-separated entries still render as a YAML list in fallback
  order. The coordinator may now pass `model` on a `task` call per the tier
  table in `tdd-orchestration` § 3a (Deep raises planner, implementer,
  test-critic and test-writer one tier; a retry after REJECTED raises the
  retried worker one tier, once; Trivial runs code-critic at BALANCED; PREMIUM
  is the ceiling); `reasoning-effort` is unchanged by the override. The
  catalogue check (`check-model-tiers.py`) matches entries against catalogue
  `id`s; a project `AF_MODEL_TIER_*` override still in `Model Name (vendor)`
  form is accepted with a HINT naming the runtime ID, and deploy never rewrites
  project config. The VS Code Local agent mode documents display names as its
  format; whether it resolves runtime IDs was not measured. Local support is
  scheduled for removal in February 2027.
