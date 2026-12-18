#!/usr/bin/env bash
set -euo pipefail

# ── Usage ──────────────────────────────────────────────────────────────────
usage() {
    cat <<'EOF'
Usage: $(basename "$0") [OPTIONS]

Deploy the Agent Framework (AF) into a target project.

Supports two use cases:
  UC1 (one-time): Run once to install AF into a project.
  UC2 (coupled):  Re-run to sync updates from AF source to project.

The .af-manifest supports annotations:
  [customizable] -- file contains project-specific content; protected once the project changes it
  [optional]     -- directory may not exist in AF source; no warning if missing
  [vscode]       -- file deployed to .vscode/ instead of .github/

A customizable file the project changed is never overwritten unless --force
is used: an AF change to it is a CONFLICT. One still identical to its
baseline was never customized and takes the AF update (#106). A
customizable file with no baseline entry is reported PROTECT.

An ephemeral backup directory (.af-backup-{timestamp}) is created before
files are overwritten. If no conflicts remain after deploy, the backup is
automatically deleted. If conflicts exist, the backup persists for manual
recovery. In a git work tree, .af-backup-*/ is added to the project's
.gitignore once (#609).

Backup prune retention precedence:
    CLI flag --backup-prune-days > af-env.conf BACKUP_PRUNE_DAYS > default 14.

Options:
  -t, --target DIR       Project root (default: parent of AF directory)
  -n, --dry-run          Show what would be copied without making changes
  -d, --diff             Compare AF source against deployed copy
  -f, --force            Overwrite customizable files
  -u, --update-hashes    Write baseline hashes from current AF source
    -p, --preflight        Run integrity preflight checks (non-blocking)
    -r, --require-preflight Run integrity preflight checks and block on failure
    -m, --preflight-mode MODE  quick|full (default: quick)
    -b, --backup-prune-days DAYS  Delete stale .af-backup-* older than DAYS (default: 14, 0=off)
  -h, --help             Show this help
EOF
    exit 0
}

# ── Parse arguments ────────────────────────────────────────────────────────
TARGET_DIR=""
DRY_RUN=false
DIFF_MODE=false
FORCE=false
UPDATE_HASHES=false
PREFLIGHT=false
REQUIRE_PREFLIGHT=false
PREFLIGHT_MODE="quick"
BACKUP_PRUNE_DAYS=""
BACKUP_PRUNE_DAYS_CLI=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        -t|--target)        TARGET_DIR="$2"; shift 2 ;;
        -n|--dry-run)       DRY_RUN=true; shift ;;
        -d|--diff)          DIFF_MODE=true; shift ;;
        -f|--force)         FORCE=true; shift ;;
        -u|--update-hashes) UPDATE_HASHES=true; shift ;;
        -p|--preflight)     PREFLIGHT=true; shift ;;
        -r|--require-preflight) REQUIRE_PREFLIGHT=true; shift ;;
        -m|--preflight-mode) PREFLIGHT_MODE="$2"; shift 2 ;;
        -b|--backup-prune-days) BACKUP_PRUNE_DAYS="$2"; BACKUP_PRUNE_DAYS_CLI=true; shift 2 ;;
        -h|--help)          usage ;;
        *)                  echo "Unknown option: $1" >&2; usage ;;
    esac
done

case "$PREFLIGHT_MODE" in
    quick|full) ;;
    *) echo "Error: --preflight-mode must be quick|full" >&2; exit 1 ;;
esac

# ── Configuration ──────────────────────────────────────────────────────────
AF_ROOT="$(cd "$(dirname "$0")" && pwd)"
SOURCE_GITHUB="$AF_ROOT/.github"
SOURCE_VSCODE="$AF_ROOT/.vscode"
MANIFEST_PATH="$SOURCE_GITHUB/.af-manifest"
VERSION_PATH="$AF_ROOT/VERSION"

# ── Resolve paths ──────────────────────────────────────────────────────────
if [[ -z "$TARGET_DIR" ]]; then
    TARGET_DIR="$(dirname "$AF_ROOT")"
fi
if [[ ! -d "$TARGET_DIR" ]]; then
    echo "Error: Target directory not found: $TARGET_DIR" >&2
    exit 1
fi
TARGET_DIR="$(cd "$TARGET_DIR" && pwd)"

TARGET_GITHUB="$TARGET_DIR/.github"
TARGET_VSCODE="$TARGET_DIR/.vscode"
TARGET_AF_ENV="$TARGET_GITHUB/af-env.conf"
# Captured before anything is written. After deployment the file always exists,
# so this is the only moment at which "the target had no AF config" is knowable
# -- and it decides whether the project context budgets are AF's shipped
# placeholders (seed over them) or a baseline someone chose (leave alone).
AF_ENV_WAS_ABSENT=0
[[ -f "$TARGET_AF_ENV" ]] || AF_ENV_WAS_ABSENT=1

get_af_env_value() {
    local key="$1"
    local default_val="${2:-}"
    if [[ ! -f "$TARGET_AF_ENV" ]]; then
        echo "$default_val"
        return
    fi
    local line
    line="$(grep -E "^${key}=" "$TARGET_AF_ENV" | head -1 || true)"
    if [[ -z "$line" ]]; then
        echo "$default_val"
        return
    fi
    echo "${line#*=}" | xargs
}

resolve_backup_prune_days() {
    local default_days=14
    if [[ "$BACKUP_PRUNE_DAYS_CLI" == "true" ]]; then
        echo "$BACKUP_PRUNE_DAYS"
        return
    fi

    local from_conf
    from_conf="$(get_af_env_value BACKUP_PRUNE_DAYS "")"
    if [[ "$from_conf" =~ ^[0-9]+$ ]]; then
        echo "$from_conf"
        return
    fi

    echo "$default_days"
}

target_is_git_repo() {
    local repo_dir="$1"
    command -v git >/dev/null 2>&1 || return 1
    git -C "$repo_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1
}

# The .gitignore rule that ignores a payload tree in the target, or nothing
# (#104). --no-index asks the rules, so already-tracked files do not mask it.
payload_ignore_rule() {
    local repo_dir="$1" probe="$2" line
    target_is_git_repo "$repo_dir" || return 0
    line="$(git -C "$repo_dir" check-ignore -v --no-index -- "$probe" 2>/dev/null)" || return 0
    printf '%s' "${line%%$'\t'*}"
}

# Conflict backups are deploy scratch, never source. Left untracked, git status
# lists every file in them, and the foreign guard reported a pruned folder as
# 131 discarded paths (#609). Twin of deploy.ps1 Add-BackupIgnoreRule.
add_backup_ignore_rule() {
    local repo_dir="$1" ignore="$1/.gitignore" eol=$'\n' prefix=""
    [[ -n "$(payload_ignore_rule "$repo_dir" ".af-backup-00000000000000/probe")" ]] && return 0
    if [[ "$DRY_RUN" == "true" ]]; then
        echo "  [DRY RUN] Would add .af-backup-*/ to .gitignore -- conflict backups are not source (#609)"
        return 0
    fi
    if [[ -s "$ignore" ]]; then
        # Git Bash's grep never matches $'\r$'; count the byte instead.
        if [[ -n "$(tr -cd '\r' <"$ignore" | head -c1)" ]]; then eol=$'\r\n'; fi
        if [[ -n "$(tail -c1 "$ignore")" ]]; then prefix="$eol"; fi
    fi
    printf '%s# AF deploy conflict backups (#609)%s.af-backup-*/%s' "$prefix" "$eol" "$eol" >>"$ignore"
    echo "  GITIGNORE added .af-backup-*/ -- conflict backups are not source (#609)"
}

get_current_git_branch() {
    local repo_dir="$1"
    if ! command -v git >/dev/null 2>&1; then
        echo ""
        return
    fi
    # Outside a repo this exits 128, which `set -e` turned into a silent abort (#244).
    git -C "$repo_dir" branch --show-current 2>/dev/null | tr -d '[:space:]' || true
}

# ── Read versions ──────────────────────────────────────────────────────────
AF_VERSION="unknown"
if [[ -f "$VERSION_PATH" ]]; then
    AF_VERSION="$(tr -d '[:space:]' < "$VERSION_PATH")"
fi

# VERSION moves only at a release cut, so the commit identifies a deploy between
# releases (#426). Only a tracked payload has one -- a copy inside some other
# checkout would otherwise report that checkout's HEAD. Same rule as
# deploy_core.source_commit and deploy.ps1 Get-SourceCommit.
source_commit() {
    local root="$1" sha
    command -v git >/dev/null 2>&1 || return 0
    git -C "$root" ls-files --error-unmatch -- VERSION >/dev/null 2>&1 || return 0
    sha="$(git -C "$root" rev-parse --short=12 HEAD 2>/dev/null)" || return 0
    [[ -n "$sha" ]] || return 0
    if [[ -n "$(git -C "$root" status --porcelain --untracked-files=no -- . 2>/dev/null)" ]]; then
        sha="$sha-dirty"
    fi
    printf '%s' "$sha"
}
AF_COMMIT="$(source_commit "$AF_ROOT")"

# Files git ignores in a tracked source are runtime state, not payload (#454).
# Same rule as deploy_core.git_ignored_files and deploy.ps1 Get-SourceIgnoredFiles.
declare -A SOURCE_IGNORED
if command -v git >/dev/null 2>&1 && git -C "$AF_ROOT" ls-files --error-unmatch -- VERSION >/dev/null 2>&1; then
    while IFS= read -r -d '' _ignored; do
        SOURCE_IGNORED["$AF_ROOT/$_ignored"]=1
    done < <(git -C "$AF_ROOT" ls-files --others --ignored --exclude-standard -z -- .github .vscode 2>/dev/null)
fi

DEPLOYED_VERSION_FILE="$TARGET_GITHUB/.af-version"
DEPLOYED_INFO=""
if [[ -f "$DEPLOYED_VERSION_FILE" ]]; then
    DEPLOYED_INFO="$(head -1 "$DEPLOYED_VERSION_FILE")"
fi

# ── Parse manifest with annotations ───────────────────────────────────────
# Format: path  [annotation1, annotation2]
#   [customizable] — project may modify; protected once the project changes it
#   [optional]     — may not exist in AF source; no warning if missing
#   [vscode]       — deployed to .vscode/ instead of .github/

if [[ ! -f "$MANIFEST_PATH" ]]; then
    echo "Error: .af-manifest not found at: $MANIFEST_PATH" >&2
    exit 1
fi

MANIFEST_DIRS=()
MANIFEST_FILES=()
MANIFEST_ROOT_FILES=()
MANIFEST_VSCODE_FILES=()
declare -A CUSTOMIZABLE_MAP
declare -A OPTIONAL_DIR_MAP
declare -A OPTIONAL_FILE_MAP

while IFS= read -r raw_line; do
    line="$(echo "$raw_line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [[ -z "$line" || "$line" == \#* ]] && continue

    # Parse annotations from end of line: path  [ann1, ann2]
    annotations=""
    entry_path="$line"
    if [[ "$line" =~ ^(.+)[[:space:]]+\[(.+)\][[:space:]]*$ ]]; then
        entry_path="$(echo "${BASH_REMATCH[1]}" | sed 's/[[:space:]]*$//')"
        annotations="${BASH_REMATCH[2]}"
    fi

    is_vscode=false
    is_customizable=false
    is_optional=false

    if [[ -n "$annotations" ]]; then
        IFS=',' read -ra ann_parts <<< "$annotations"
        for ann in "${ann_parts[@]}"; do
            ann="$(echo "$ann" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | tr '[:upper:]' '[:lower:]')"
            case "$ann" in
                vscode)       is_vscode=true ;;
                customizable) is_customizable=true ;;
                optional)     is_optional=true ;;
            esac
        done
    fi

    if [[ "$entry_path" == */ ]]; then
        dir_name="${entry_path%/}"
        MANIFEST_DIRS+=("$dir_name")
        if $is_optional; then
            OPTIONAL_DIR_MAP["$dir_name"]=1
        fi
    elif $is_vscode; then
        MANIFEST_VSCODE_FILES+=("$entry_path")
        if $is_optional; then
            OPTIONAL_FILE_MAP["$entry_path"]=1
        fi
    else
        MANIFEST_FILES+=("$entry_path")
        if $is_optional; then
            OPTIONAL_FILE_MAP["$entry_path"]=1
        fi
    fi

    if $is_customizable; then
        if $is_vscode; then
            CUSTOMIZABLE_MAP["vscode/$entry_path"]=1
        else
            CUSTOMIZABLE_MAP["$entry_path"]=1
        fi
    fi
done < "$MANIFEST_PATH"

# Filter root files: exclude files within manifest directories
for f in "${MANIFEST_FILES[@]}"; do
    in_dir=false
    for d in "${MANIFEST_DIRS[@]}"; do
        if [[ "$f" == "$d/"* ]]; then
            in_dir=true
            break
        fi
    done
    if ! $in_dir; then
        MANIFEST_ROOT_FILES+=("$f")
    fi
done

# ── Manifest validation ───────────────────────────────────────────────────
for dir in "${MANIFEST_DIRS[@]}"; do
    src_dir="$SOURCE_GITHUB/$dir"
    if [[ ! -d "$src_dir" ]] && [[ -z "${OPTIONAL_DIR_MAP[$dir]+x}" ]]; then
        echo "  WARNING: Manifest directory '$dir/' not found in AF source"
    fi
done
for f in "${MANIFEST_ROOT_FILES[@]}"; do
    src="$SOURCE_GITHUB/$f"
    if [[ ! -f "$src" ]] && [[ -z "${OPTIONAL_FILE_MAP[$f]+x}" ]]; then
        echo "  WARNING: Manifest file '$f' not found in AF source"
    fi
done
for f in "${MANIFEST_VSCODE_FILES[@]}"; do
    src="$SOURCE_VSCODE/$f"
    if [[ ! -f "$src" ]] && [[ -z "${OPTIONAL_FILE_MAP[$f]+x}" ]]; then
        echo "  WARNING: Manifest vscode file '$f' not found in AF source"
    fi
done

# ── Counters ───────────────────────────────────────────────────────────────
STAT_CREATED=0
STAT_UPDATED=0
STAT_UNCHANGED=0
STAT_PROTECTED=0
STAT_CONFLICT=0
STAT_PRESERVED=0
STAT_DEACTIVATED=0
STAT_ACTIVATED=0
STAT_MERGED=0
BACKUP_DIR=""
BACKUP_COUNT=0

# ── Helper: is file customizable ──────────────────────────────────────────
is_customizable() {
    [[ -n "${CUSTOMIZABLE_MAP[$1]+x}" ]]
}

# ── Helper: file hash ─────────────────────────────────────────────────────
file_hash() {
    # Uppercase hex to match deploy.ps1 (ToString('X2')) and deploy_core.py
    # (.hexdigest().upper()) so a .af-hashes baseline is byte-portable across all
    # three tools (the MCP/bash 3-way compare is case-sensitive).
    if command -v sha256sum &>/dev/null; then
        sha256sum "$1" | cut -d' ' -f1 | tr 'a-f' 'A-F'
    elif command -v shasum &>/dev/null; then
        shasum -a 256 "$1" | cut -d' ' -f1 | tr 'a-f' 'A-F'
    else
        md5sum "$1" | cut -d' ' -f1 | tr 'a-f' 'A-F'
    fi
}
# ── Agent model tier resolution ────────────────────────────────────────
# Subagent .agent.md files carry a tier placeholder (__AF_TIER_PREMIUM__ etc.)
# resolved at deploy time: the target's AF_MODEL_TIER_* override, else
# AF_MODEL_DEFAULT_* from the SOURCE af-env.conf -- the line-up's only home
# (#418). Multiple comma-separated entries become a prioritized YAML array.
SOURCE_AF_ENV="$SOURCE_GITHUB/af-env.conf"
tier_value() {
    local tier="$1" val line
    val="$(get_af_env_value "AF_MODEL_TIER_$tier" "")"
    if [[ -z "$val" && -f "$SOURCE_AF_ENV" ]]; then
        line="$(grep -E "^AF_MODEL_DEFAULT_${tier}=" "$SOURCE_AF_ENV" | head -1 || true)"
        val="$(printf '%s' "${line#*=}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    fi
    printf '%s' "$val"
}
EFFORT_VALUES="low medium high xhigh max"
tier_effort() {
    # $1 = tier; prints the reasoning effort or nothing (#557). Exits on a bad value.
    local tier="$1" key val line
    key="AF_EFFORT_TIER_$tier"
    val="$(get_af_env_value "$key" "")"
    if [[ -z "$val" && -f "$SOURCE_AF_ENV" ]]; then
        key="AF_EFFORT_DEFAULT_$tier"
        line="$(grep -E "^${key}=" "$SOURCE_AF_ENV" | head -1 || true)"
        val="$(printf '%s' "${line#*=}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    fi
    [[ "$val" == "inherit" ]] && return 0
    if [[ -n "$val" && " $EFFORT_VALUES " != *" $val "* ]]; then
        echo "Error: $key=$val is not a reasoning effort; use one of ${EFFORT_VALUES// /, }, inherit, or leave it blank" >&2
        return 1
    fi
    printf '%s' "$val"
}
if grep -rqlE '__AF_TIER_' "$SOURCE_GITHUB/agents" 2>/dev/null; then
    for _tier in PREMIUM BALANCED EFFICIENT; do
        if [[ -z "$(tier_value "$_tier" | tr -d ', ')" ]]; then
            echo "Error: no model list for tier $_tier: set AF_MODEL_DEFAULT_$_tier in the framework af-env.conf" >&2
            exit 1
        fi
        tier_effort "$_tier" >/dev/null || exit 1
    done
fi
tier_yaml() {
    # $1 = tier name, $2 = 1 when the agent declares its own effort;
    # prints a `model:` line or a multi-line YAML array, then the tier effort
    local tier="$1" own="${2:-0}" val effort
    val="$(tier_value "$tier")"
    local IFS=',' arr m count=0
    read -ra arr <<< "$val"
    for m in "${arr[@]}"; do
        m="$(printf '%s' "$m" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
        [[ -n "$m" ]] && ((count++)) || true
    done
    if [[ $count -le 1 ]]; then
        m="$(printf '%s' "${arr[0]}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
        printf 'model: %s' "$m"
    else
        printf 'model:'
        for m in "${arr[@]}"; do
            m="$(printf '%s' "$m" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
            [[ -z "$m" ]] && continue
            printf '\n  - %s' "$m"
        done
    fi
    effort="$(tier_effort "$tier")"
    if [[ -n "$effort" && "$own" != 1 ]]; then
        printf '\nreasoning-effort: %s' "$effort"
    fi
}
has_tier_token() { grep -qE '__AF_TIER_(PREMIUM|BALANCED|EFFICIENT)__' "$1"; }
tier_resolve_file() {
    # $1 = source path; writes resolved content to a new temp file, echoes path
    local src="$1" tmp line stripped cr tier own=0
    tmp="$(mktemp)"
    grep -q '^reasoning-effort:' "$src" && own=1
    while IFS= read -r line || [[ -n "$line" ]]; do
        stripped="${line%$'\r'}"; cr=""; [[ "$stripped" != "$line" ]] && cr=$'\r'
        if [[ "$stripped" =~ ^model:[[:space:]]*__AF_TIER_(PREMIUM|BALANCED|EFFICIENT)__[[:space:]]*$ ]]; then
            tier="${BASH_REMATCH[1]}"
            printf '%s\n' "$(tier_yaml "$tier" "$own")"
        else
            printf '%s%s\n' "$stripped" "$cr"
        fi
    done < "$src" > "$tmp"
    printf '%s' "$tmp"
}
_strip_bom_cr() {
    # $1 = file; emit contents with a leading UTF-8 BOM removed and all CR dropped.
    # (Scope: the payload is text-only with LF/CRLF endings; classic lone-CR Mac
    # endings and non-UTF-8 text are out of scope and handled verbatim upstream.)
    if [[ "$(head -c3 "$1")" == $'\xEF\xBB\xBF' ]]; then
        tail -c +4 "$1" | tr -d '\r'
    else
        tr -d '\r' < "$1"
    fi
}
# Write canonical deployed bytes of $1 to path $2: UTF-8 no BOM, LF line endings,
# tier tokens resolved. Binary/empty files are copied verbatim. Keeps deploy.sh
# byte-identical to deploy.ps1 and the MCP deploy so switching paths yields no
# spurious EOL diffs. (The framework payload is text-only.)
canonical_write() {
    local src="$1" dest="$2" rtmp
    if ! LC_ALL=C grep -Iq . "$src" 2>/dev/null; then
        cp "$src" "$dest"; return   # binary or empty -- copy verbatim
    fi
    if has_tier_token "$src"; then
        rtmp="$(tier_resolve_file "$src")"
        _strip_bom_cr "$rtmp" > "$dest"; rm -f "$rtmp"
    else
        _strip_bom_cr "$src" > "$dest"
    fi
}
# ── Managed regions (measure #2) ──────────────────────────────────────────
# Byte-parity with deploy_core.py strip_managed_regions/merge_managed_regions
# and deploy.ps1. A deployed file may carry an AF:MANAGED:{name} region whose
# body is project-owned: it is ignored for classification (hash over the
# region-stripped content) and preserved on write (the target's region body is
# transplanted onto the framework base). Region names are ASCII [A-Za-z0-9_.-].
# Used sparingly -- prefer af-env.conf for project-specification whenever
# possible.
#
# VERIFICATION NOTE (measure 2b): the awk region engine below is
# byte-parity-critical and is exercised by tests/test_sh_managed_regions_parity.py,
# which is SKIPPED on hosts without bash/awk (e.g. the Windows dev box where this
# was authored) and runs in Linux CI. Until that CI run is green, no payload file
# ships a real AF:MANAGED region (the mechanism stays dormant). Local bash/WSL
# verification is tracked as a follow-up (measure 2b Option B).
_has_region_marker() {
    grep -Eq 'AF:MANAGED:[A-Za-z0-9_.-]+:START' "$1" 2>/dev/null
}
_ends_with_nl() {
    # 0 (true) iff the file's last byte is LF.
    [[ -s "$1" ]] && [[ "$(tail -c1 "$1" | od -An -tx1 | tr -d ' \n')" == "0a" ]]
}

# awk region-strip: empties every AF:MANAGED body (keeps marker lines). Output
# byte-exact via a join model (lines joined by LF, trailing LF only when the
# input had one, passed as -v endnl). Unterminated region => body kept verbatim
# (matches the Python regex, which would not match an unclosed region).
_AWK_STRIP='
BEGIN { inr=0; started=0; out=""; nbuf=0 }
function add(s){ if (started) out=out "\n" s; else { out=s; started=1 } }
{
  line=$0
  if (inr) {
    if (line ~ endre) { add(line); inr=0; nbuf=0 }
    else { bbuf[++nbuf]=line }
  } else if (match(line, /AF:MANAGED:[A-Za-z0-9_.-]+:START/)) {
    nm=line; sub(/.*AF:MANAGED:/,"",nm); sub(/:START.*/,"",nm)
    ename=nm; gsub(/\./,"\\.",ename); endre="AF:MANAGED:" ename ":END"
    inr=1; nbuf=0; add(line)
  } else { add(line) }
}
END {
  if (inr) { for (i=1;i<=nbuf;i++) add(bbuf[i]) }
  printf "%s", out
  if (endnl) printf "\n"
}'

# awk region-merge: reconstruct the base (2nd file) with each region body
# replaced by the overlay (1st file, read via FNR==NR) same-named region body.
# Overlay bodies are committed only on a matching END (an unterminated overlay
# region contributes nothing, matching Python finditer). endnl derives from the
# base file.
_AWK_MERGE='
BEGIN { oinr=0; cur=0; cn=0; inr=0; bn=0; started=0; out="" }
function add(s){ if (started) out=out "\n" s; else { out=s; started=1 } }
FNR==NR {
  line=$0
  if (cur) {
    if (line ~ cendre) {
      ohas[cname]=1; obn[cname]=cn
      for (i=1;i<=cn;i++) obl[cname SUBSEP i]=cbl[i]
      cur=0
    } else { cbl[++cn]=line }
  } else if (match(line, /AF:MANAGED:[A-Za-z0-9_.-]+:START/)) {
    nm=line; sub(/.*AF:MANAGED:/,"",nm); sub(/:START.*/,"",nm)
    cname=nm; ename=nm; gsub(/\./,"\\.",ename); cendre="AF:MANAGED:" ename ":END"
    cur=1; cn=0
  }
  next
}
{
  line=$0
  if (inr) {
    if (line ~ endre) {
      if (name in ohas) { for (i=1;i<=obn[name];i++) add(obl[name SUBSEP i]) }
      else { for (i=1;i<=bn;i++) add(bbuf[i]) }
      add(line); inr=0
    } else { bbuf[++bn]=line }
  } else if (match(line, /AF:MANAGED:[A-Za-z0-9_.-]+:START/)) {
    nm=line; sub(/.*AF:MANAGED:/,"",nm); sub(/:START.*/,"",nm)
    name=nm; ename=nm; gsub(/\./,"\\.",ename); endre="AF:MANAGED:" ename ":END"
    inr=1; bn=0; add(line)
  } else { add(line) }
}
END {
  if (inr) { for (i=1;i<=bn;i++) add(bbuf[i]) }
  printf "%s", out
  if (endnl) printf "\n"
}'

strip_regions_to() {
    # $1=infile (canonical LF text) $2=outfile ; byte-exact region-stripped copy.
    local in="$1" out="$2" e=0
    _ends_with_nl "$in" && e=1
    awk -v endnl="$e" "$_AWK_STRIP" "$in" > "$out"
}

source_hash_resolved() {
    # Classification hash of the canonical deployed content (LF, no BOM,
    # tier-resolved) with managed-region bodies stripped (region content is
    # project-owned, not framework).
    local src="$1" tmp strip h
    tmp="$(mktemp)"
    canonical_write "$src" "$tmp"
    if _has_region_marker "$tmp"; then
        strip="$(mktemp)"
        strip_regions_to "$tmp" "$strip"
        h="$(file_hash "$strip")"
        rm -f "$strip"
    else
        h="$(file_hash "$tmp")"
    fi
    rm -f "$tmp"
    printf '%s' "$h"
}

target_classify_hash() {
    # Classification hash of a deployed target file (managed regions stripped).
    local tgt="$1" strip h
    if _has_region_marker "$tgt"; then
        strip="$(mktemp)"
        strip_regions_to "$tgt" "$strip"
        h="$(file_hash "$strip")"
        rm -f "$strip"
    else
        h="$(file_hash "$tgt")"
    fi
    printf '%s' "$h"
}

write_deployed() {
    # Write the canonical deployed bytes of $1 to $2, transplanting the existing
    # target's managed-region body onto the framework base so project-owned
    # regions survive an UPDATE. No-op merge without regions on both sides.
    local src="$1" tgt="$2" tmp e=0
    tmp="$(mktemp)"
    canonical_write "$src" "$tmp"
    if [[ -f "$tgt" ]] && _has_region_marker "$tmp" && _has_region_marker "$tgt"; then
        _ends_with_nl "$tmp" && e=1
        if awk -v endnl="$e" "$_AWK_MERGE" "$tgt" "$tmp" > "$tgt.__afmrg"; then
            mv "$tgt.__afmrg" "$tgt"
        else
            rm -f "$tgt.__afmrg"; mv "$tmp" "$tgt"; return
        fi
        rm -f "$tmp"
    else
        mv "$tmp" "$tgt"
    fi
}

is_deactivated_skill_unit() {
    # Measure #3: an active-by-default skill the project deactivated by *moving* it
    # to skills/_available/{name}/. When the framework still ships skills/{name}/ but
    # the target has skills/_available/{name}/, the deploy classifies it DEACTIVATED
    # (suppressed) instead of re-CREATE-ing it. Parity with deploy_core
    # _is_deactivated_skill_unit and deploy.ps1 Test-DeactivatedSkillUnit.
    local key="${1//\\//}" name
    case "$key" in
        skills/_available/*) return 1 ;;
        skills/*/*)
            name="${key#skills/}"; name="${name%%/*}"
            [[ -d "$TARGET_GITHUB/skills/_available/$name" ]] && return 0 || return 1 ;;
        *) return 1 ;;
    esac
}

activated_skill_key() {
    # #110: an optional skill the project activated by *moving* it from
    # skills/_available/{name}/ to skills/{name}/. Prints the active key so the
    # deploy updates that copy instead of re-creating the library one. Parity with
    # deploy_core _activated_unit and deploy.ps1 Get-ActivatedSkillKey.
    local key="${1//\\//}" rest name
    case "$key" in
        skills/_available/*/*)
            rest="${key#skills/_available/}"; name="${rest%%/*}"
            [[ -d "$TARGET_GITHUB/skills/$name" ]] || return 1
            printf 'skills/%s' "$rest" ;;
        *) return 1 ;;
    esac
}
# ── Hash-based 3-way merge ────────────────────────────────────────────────
HASH_FILE="$TARGET_GITHUB/.af-hashes"
declare -A BASELINE_HASHES
declare -A DEPLOYED_HASHES
HAS_BASELINE=false

read_hash_file() {
    if [[ -f "$HASH_FILE" ]]; then
        while IFS= read -r hline; do
            if [[ "$hline" =~ ^([^#=]+)=(.+)$ ]]; then
                local key="${BASH_REMATCH[1]}"
                local val="${BASH_REMATCH[2]}"
                key="$(echo "$key" | sed 's/[[:space:]]*$//' | tr '\\' '/')"
                val="$(echo "$val" | sed 's/^[[:space:]]*//')"
                BASELINE_HASHES["$key"]="$val"
            fi
        done < "$HASH_FILE"
        if [[ ${#BASELINE_HASHES[@]} -gt 0 ]]; then
            HAS_BASELINE=true
        fi
    fi
}

write_hash_file() {
    mkdir -p "$(dirname "$HASH_FILE")"
    {
        echo "# AF deployment baseline hashes"
        echo "# Updated: $(date -Iseconds 2>/dev/null || date '+%Y-%m-%dT%H:%M:%S')"
        echo "# Version: $AF_VERSION"
        # Sort keys for consistent output
        for key in $(echo "${!DEPLOYED_HASHES[@]}" | tr ' ' '\n' | sort); do
            echo "$key=${DEPLOYED_HASHES[$key]}"
        done
    } > "$HASH_FILE"
}

read_hash_file

# ── Baseline content store (#105, #393) ──────────────────────────────────────
# The canonical, region-stripped content behind every recorded hash, so a later
# deploy can 3-way merge a file both sides changed. Gitignored; an object is
# verified against its name before use. Parity with deploy_core _store_* and
# deploy.ps1 Save-BaselineObject.
STORE_DIR="$TARGET_GITHUB/.af-baseline"
store_put_file() {
    # $1 = file whose bytes are the object
    local h; h="$(file_hash "$1")"
    mkdir -p "$STORE_DIR"
    [[ -f "$STORE_DIR/$h" ]] || cp "$1" "$STORE_DIR/$h"
    [[ -f "$STORE_DIR/.gitignore" ]] || printf '*\n' >"$STORE_DIR/.gitignore"
}
store_put_source() {
    # $1 = source path; stores its canonical, region-stripped bytes
    local tmp strip
    tmp="$(mktemp)"
    canonical_write "$1" "$tmp"
    if _has_region_marker "$tmp"; then
        strip="$(mktemp)"; strip_regions_to "$tmp" "$strip"; store_put_file "$strip"; rm -f "$strip"
    else
        store_put_file "$tmp"
    fi
    rm -f "$tmp"
}
store_get() {
    # $1 = hash, $2 = out file; 1 if the object is missing or does not match its name
    [[ -f "$STORE_DIR/$1" ]] || return 1
    [[ "$(file_hash "$STORE_DIR/$1")" == "$1" ]] || return 1
    cp "$STORE_DIR/$1" "$2"
}
store_prune() {
    [[ -d "$STORE_DIR" ]] || return 0
    local -A keep=()
    local v obj
    for v in "${DEPLOYED_HASHES[@]}"; do keep["$v"]=1; done
    for obj in "$STORE_DIR"/*; do
        [[ -f "$obj" ]] || continue
        [[ -n "${keep[$(basename "$obj")]+x}" ]] || rm -f "$obj"
    done
}
three_way_merge() {
    # $1 = source, $2 = target, $3 = baseline hash, $4 = out file. 0 on a clean
    # merge. All three inputs are canonical LF with managed regions emptied; the
    # project's region bodies are transplanted back. Parity with deploy_core
    # _three_way: binary, no git, a missing or tampered object, or overlap fail.
    local src="$1" tgt="$2" bh="$3" out="$4" d e=0 f
    command -v git >/dev/null 2>&1 || return 1
    LC_ALL=C grep -Iq . "$src" 2>/dev/null || return 1
    if [[ -s "$tgt" ]] && ! LC_ALL=C grep -Iq . "$tgt" 2>/dev/null; then return 1; fi
    d="$(mktemp -d)"
    if ! store_get "$bh" "$d/base"; then rm -rf "$d"; return 1; fi
    _strip_bom_cr "$tgt" >"$d/ours.canon"
    canonical_write "$src" "$d/theirs.canon"
    for f in ours theirs; do
        if _has_region_marker "$d/$f.canon"; then strip_regions_to "$d/$f.canon" "$d/$f"; else cp "$d/$f.canon" "$d/$f"; fi
    done
    if ! git merge-file -p "$d/ours" "$d/base" "$d/theirs" >"$d/merged" 2>/dev/null; then
        rm -rf "$d"; return 1
    fi
    if _has_region_marker "$d/merged" && _has_region_marker "$d/ours.canon"; then
        _ends_with_nl "$d/merged" && e=1
        awk -v endnl="$e" "$_AWK_MERGE" "$d/ours.canon" "$d/merged" >"$out"
    else
        cp "$d/merged" "$out"
    fi
    rm -rf "$d"
}

# Copy baseline into deployed hashes
for k in "${!BASELINE_HASHES[@]}"; do
    DEPLOYED_HASHES["$k"]="${BASELINE_HASHES[$k]}"
done

# ── Helper: show content diff ─────────────────────────────────────────────
show_content_diff() {
    local file_a="$1" file_b="$2"
    local max_lines="${3:-15}"
    if command -v git &>/dev/null; then
        local diff_output
        diff_output="$(git diff --no-index --color=never -U2 -- "$file_a" "$file_b" 2>&1 || true)"
        local body
        body="$(echo "$diff_output" | grep -E '^[-+@]' | grep -vE '^(---|\+\+\+|diff |index )' || true)"
        if [[ -n "$body" ]]; then
            echo "$body" | head -n "$max_lines" | while IFS= read -r l; do
                echo "      $l"
            done
            local total
            total="$(echo "$body" | wc -l)"
            if [[ "$total" -gt "$max_lines" ]]; then
                echo "      ... ($((total - max_lines)) more lines)"
            fi
        fi
    elif command -v diff &>/dev/null; then
        diff -u "$file_a" "$file_b" 2>/dev/null | head -n "$max_lines" | while IFS= read -r l; do
            echo "      $l"
        done
    fi
}

# ── Helper: ephemeral backup ──────────────────────────────────────────────
backup_before_overwrite() {
    local target_file="$1" display_path="$2"
    if [[ "$DRY_RUN" == "true" ]] || [[ ! -f "$target_file" ]]; then
        return
    fi
    if [[ -z "$BACKUP_DIR" ]]; then
        local timestamp
        timestamp="$(date +%Y%m%d%H%M%S)"
        BACKUP_DIR="$TARGET_DIR/.af-backup-$timestamp"
    fi
    local backup_path="$BACKUP_DIR/$display_path"
    mkdir -p "$(dirname "$backup_path")"
    cp "$target_file" "$backup_path"
    ((BACKUP_COUNT++)) || true
}

prune_old_backups() {
    local root_dir="$1"
    local days="$2"
    local active_backup_dir="$3"

    [[ "$days" -le 0 ]] && return

    local find_days=$((days - 1))
    local stale=()
    while IFS= read -r -d '' dir; do
        if [[ -n "$active_backup_dir" ]] && [[ "$dir" == "$active_backup_dir" ]]; then
            continue
        fi
        stale+=("$dir")
    done < <(find "$root_dir" -maxdepth 1 -mindepth 1 -type d -name '.af-backup-*' -mtime +"$find_days" -print0 2>/dev/null)

    [[ ${#stale[@]} -eq 0 ]] && return

    echo ""
    echo "=== Backup Prune ==="
    if [[ "$DRY_RUN" == "true" ]]; then
        echo "  [DRY RUN] Would remove ${#stale[@]} stale backup folder(s) older than $days day(s)."
        printf '%s\n' "${stale[@]}" | sort | while IFS= read -r d; do
            echo "  WOULD   $d"
        done
        return
    fi

    printf '%s\n' "${stale[@]}" | sort | while IFS= read -r d; do
        rm -rf "$d"
        echo "  PRUNE   $d"
    done
    echo "  Pruned ${#stale[@]} stale backup folder(s) older than $days day(s)."
}

cleanup_conflict_backups() {
    local root_dir="$1"
    local backups=()
    while IFS= read -r -d '' dir; do
        backups+=("$dir")
    done < <(find "$root_dir" -maxdepth 1 -mindepth 1 -type d -name '.af-backup-*' -print0 2>/dev/null)

    [[ ${#backups[@]} -eq 0 ]] && return

    echo ""
    echo "=== Conflict Backup Cleanup ==="
    if [[ "$DRY_RUN" == "true" ]]; then
        echo "  [DRY RUN] Would remove ${#backups[@]} conflict backup folder(s)."
        printf '%s\n' "${backups[@]}" | sort | while IFS= read -r d; do
            echo "  WOULD   $d"
        done
        return
    fi

    printf '%s\n' "${backups[@]}" | sort | while IFS= read -r d; do
        rm -rf "$d"
        echo "  CLEAN   $d"
    done
    echo "  Removed ${#backups[@]} conflict backup folder(s)."
}

test_notebook_git_filter_config() {
    if [[ ! -f "$TARGET_AF_ENV" ]]; then
        return 0
    fi

    if ! grep -qE '^NOTEBOOKS_ENABLED=true$' "$TARGET_AF_ENV"; then
        return 0
    fi

    local ga="$TARGET_DIR/.gitattributes"
    if [[ ! -f "$ga" ]]; then
        return 2
    fi

    if ! grep -q 'filter=nbstripout' "$ga"; then
        return 2
    fi

    return 0
}

# ── Collect all source files ───────────────────────────────────────────────
# Python bytecode caches regenerate whenever a hook/script test runs; they must
# never enter the deploy payload. Emit only deployable files (null-delimited).
find_deployable_files() {
    local f
    while IFS= read -r -d '' f; do
        [[ -n "${SOURCE_IGNORED[$f]+x}" ]] && continue
        printf '%s\0' "$f"
    done < <(find "$1" -type f -not -path '*/__pycache__/*' -not -name '*.pyc' -not -name '*.pyo' -print0)
}
get_af_source_files() {
    # Outputs relative paths under .github/ (one per line)
    for dir in "${MANIFEST_DIRS[@]}"; do
        local src_dir="$SOURCE_GITHUB/$dir"
        [[ ! -d "$src_dir" ]] && continue
        find_deployable_files "$src_dir" | while IFS= read -r -d '' file; do
            echo "${file#"$SOURCE_GITHUB"/}"
        done
    done
    for f in "${MANIFEST_ROOT_FILES[@]}"; do
        [[ -f "$SOURCE_GITHUB/$f" ]] && echo "$f"
    done
}

run_integrity_preflight() {
    local mode="$1"
    local required="$2"

    echo "=== AF Preflight ($mode) ==="

    local checks=()
    checks+=("Hook integration tests|powershell -NoProfile -ExecutionPolicy Bypass -File \"$AF_ROOT/.github/scripts/test-hooks.ps1\"")
    checks+=("Skills validation|$(command -v python3 >/dev/null 2>&1 && echo python3 || echo python) \"$AF_ROOT/.github/scripts/validate-skills.py\"")
    checks+=("Tool audit|powershell -NoProfile -ExecutionPolicy Bypass -File \"$AF_ROOT/.github/scripts/audit-tools.ps1\"")
    checks+=("Notebook git filter alignment (NOTEBOOKS_ENABLED=true)|test_notebook_git_filter_config")

    if [[ "$mode" == "full" ]]; then
        checks+=("Worktree integration tests|powershell -NoProfile -ExecutionPolicy Bypass -File \"$AF_ROOT/.github/scripts/test-worktree-scripts.ps1\"")
    fi

    local failed=0
    local total=0
    local failures=()

    for entry in "${checks[@]}"; do
        IFS='|' read -r name cmd <<< "$entry"
        ((total++)) || true
        echo "  RUN     $name"
        if eval "$cmd" >/dev/null 2>&1; then
            echo "  PASS    $name"
        else
            local code=$?
            echo "  FAIL    $name (exit $code)"
            ((failed++)) || true
            failures+=("$name [exit $code]")
        fi
    done

    if [[ "$failed" -eq 0 ]]; then
        echo "  RESULT  PASS ($total/$total)"
        echo ""
        return 0
    fi

    echo "  RESULT  FAIL ($((total-failed))/$total)"
    for f in "${failures[@]}"; do
        echo "          - $f"
    done
    echo ""

    if [[ "$required" == "true" ]]; then
        echo "Preflight required and failed. Deployment blocked."
        exit 1
    fi

    echo "Preflight failed, but deployment will continue (optional mode)."
    echo ""
    return 0
}

# ── UpdateHashes mode ─────────────────────────────────────────────────────
if [[ "$UPDATE_HASHES" == "true" ]]; then
    echo ""
    echo "=== Update AF Baseline Hashes ==="
    # Clear deployed hashes and rebuild from source
    DEPLOYED_HASHES=()
    while IFS= read -r rel; do
        src="$SOURCE_GITHUB/$rel"
        DEPLOYED_HASHES["$rel"]="$(source_hash_resolved "$src")"
        if [[ "$DRY_RUN" != "true" ]]; then store_put_source "$src"; fi
    done < <(get_af_source_files)
    for f in "${MANIFEST_VSCODE_FILES[@]}"; do
        src="$SOURCE_VSCODE/$f"
        if [[ -f "$src" ]]; then
            DEPLOYED_HASHES["vscode/$f"]="$(source_hash_resolved "$src")"
            if [[ "$DRY_RUN" != "true" ]]; then store_put_source "$src"; fi
        fi
    done
    if [[ "$DRY_RUN" != "true" ]]; then
        write_hash_file
        store_prune
        echo "  Wrote .af-hashes with ${#DEPLOYED_HASHES[@]} entries (v$AF_VERSION)"
    else
        echo "  [DRY RUN] Would write .af-hashes with ${#DEPLOYED_HASHES[@]} entries"
    fi
    payload_ignore="$(payload_ignore_rule "$TARGET_DIR" .github/.af-version)"
    if [[ -n "$payload_ignore" ]]; then
        echo "  KEEP    conflict backups -- .github/ is gitignored ($payload_ignore), so they are the only rollback"
    else
        cleanup_conflict_backups "$TARGET_DIR"
    fi
    echo ""
    exit 0
fi

# ── Deploy a single file ──────────────────────────────────────────────────
deploy_file() {
    local src="$1" tgt="$2" display="$3" hash_key="${4:-}" moved_from="${5:-}"
    if [[ -z "$hash_key" ]]; then
        hash_key="${display#.github/}"
    fi
    local active_key
    if [[ -z "$moved_from" ]] && active_key="$(activated_skill_key "$hash_key")"; then
        echo "  ACTIVATED $display  (skill moved to skills/)"
        ((STAT_ACTIVATED++)) || true
        deploy_file "$src" "$TARGET_GITHUB/$active_key" ".github/$active_key" "$active_key" "$hash_key"
        # The moved-from key outlives the move only while a stale duplicate is on
        # disk; its baseline moves to the active key, or a skipped CONFLICT reads as
        # new-in-AF next run. Parity with deploy_core apply.
        if [[ ! -f "$tgt" && -n "${DEPLOYED_HASHES[$hash_key]+x}" ]]; then
            local carried="${DEPLOYED_HASHES[$hash_key]}"
            unset 'DEPLOYED_HASHES[$hash_key]'
            [[ -n "${DEPLOYED_HASHES[$active_key]+x}" ]] || DEPLOYED_HASHES["$active_key"]="$carried"
        fi
        return
    fi
    local is_custom=false
    if is_customizable "$hash_key"; then
        is_custom=true
    fi
    local source_hash
    source_hash="$(source_hash_resolved "$src")"

    # ── New file: always deploy ──
    if [[ ! -f "$tgt" ]]; then
        if is_deactivated_skill_unit "$hash_key"; then
            echo "  DEACTIVATED $display  (skill moved to _available/)"
            ((STAT_DEACTIVATED++)) || true
            # Keep the _available/ copy current, or re-activation restores a stale skill (#384).
            local avail_key="skills/_available/${hash_key#skills/}"
            deploy_file "$src" "$TARGET_GITHUB/$avail_key" ".github/$avail_key" "$avail_key"
            return
        fi
        echo "  CREATE  $display"
        ((STAT_CREATED++)) || true
        DEPLOYED_HASHES["$hash_key"]="$source_hash"
    else
        local target_hash
        target_hash="$(target_classify_hash "$tgt")"

        # ── Identical: nothing to do ──
        if [[ "$source_hash" == "$target_hash" ]]; then
            DEPLOYED_HASHES["$hash_key"]="$source_hash"
            ((STAT_UNCHANGED++)) || true
            if [[ "$DRY_RUN" != "true" ]]; then store_put_source "$src"; fi
            return
        fi

        # ── 3-way merge detection ──
        local baseline_hash="${BASELINE_HASHES[$hash_key]:-}"
        if [[ -z "$baseline_hash" && -n "$moved_from" ]]; then
            baseline_hash="${BASELINE_HASHES[$moved_from]:-}"
        fi

        if [[ -n "$baseline_hash" ]]; then
            local af_changed=false proj_changed=false
            [[ "$source_hash" != "$baseline_hash" ]] && af_changed=true
            [[ "$target_hash" != "$baseline_hash" ]] && proj_changed=true

            # Customizable files the project changed: never auto-overwrite (unless
            # --force). One still equal to its baseline was never customized, so it
            # takes the update below like any other file (#106).
            if $is_custom && $proj_changed && [[ "$FORCE" != "true" ]]; then
                if $af_changed; then
                    echo "  CONFLICT $display  (both AF and project changed)"
                    show_content_diff "$src" "$tgt"
                    ((STAT_CONFLICT++)) || true
                else
                    echo "  PRESERVE $display  (project customization)"
                    ((STAT_PRESERVED++)) || true
                fi
                return
            fi

            # Non-customizable (or --force) 3-way merge
            if $af_changed && ! $proj_changed; then
                echo "  UPDATE  $display"
                ((STAT_UPDATED++)) || true
                DEPLOYED_HASHES["$hash_key"]="$source_hash"
            elif ! $af_changed && $proj_changed; then
                echo "  PRESERVE $display  (project customization)"
                ((STAT_PRESERVED++)) || true
                return
            else
                # [customizable] files belong to the project and are never merged (#105).
                local merged
                merged="$(mktemp)"
                if ! $is_custom && three_way_merge "$src" "$tgt" "$baseline_hash" "$merged"; then
                    echo "  MERGE   $display  (both sides changed, merged without overlap)"
                    ((STAT_MERGED++)) || true
                    DEPLOYED_HASHES["$hash_key"]="$source_hash"
                    if [[ "$DRY_RUN" != "true" ]]; then
                        backup_before_overwrite "$tgt" "$display"
                        cp "$merged" "$tgt"
                        store_put_source "$src"
                    fi
                    rm -f "$merged"
                    return
                fi
                rm -f "$merged"
                echo "  CONFLICT $display  (both AF and project changed)"
                show_content_diff "$src" "$tgt"
                ((STAT_CONFLICT++)) || true
                return
            fi
        elif $HAS_BASELINE; then
            # Hash file exists but file not tracked — new in AF
            if $is_custom && [[ "$FORCE" != "true" ]]; then
                echo "  PROTECT $display  (new in AF, customizable -- review manually)"
                ((STAT_PROTECTED++)) || true
                return
            fi
            echo "  UPDATE  $display"
            ((STAT_UPDATED++)) || true
            DEPLOYED_HASHES["$hash_key"]="$source_hash"
        else
            # No hash file — bootstrap — conservative
            if $is_custom && [[ "$FORCE" != "true" ]]; then
                echo "  PROTECT $display  (customizable -- use --force to overwrite)"
                ((STAT_PROTECTED++)) || true
                return
            fi
            echo "  CONFLICT $display  (no baseline -- run --update-hashes after resolving)"
            show_content_diff "$src" "$tgt"
            ((STAT_CONFLICT++)) || true
            return
        fi
    fi

    # Perform the copy (with backup for existing files)
    if [[ "$DRY_RUN" != "true" ]]; then
        backup_before_overwrite "$tgt" "$display"
        mkdir -p "$(dirname "$tgt")"
        write_deployed "$src" "$tgt"
        store_put_source "$src"
    fi
}

# ══════════════════════════════════════════════════════════════════════════
# DIFF MODE
# ══════════════════════════════════════════════════════════════════════════
if [[ "$DIFF_MODE" == "true" ]]; then
    echo ""
    echo "=== AF Deployment Diff ==="
    echo "  AF source version : $AF_VERSION"
    echo "  Deployed version  : ${DEPLOYED_INFO:-(not deployed)}"
    echo ""

    DIFF_COUNT=0

    # Source -> project: files in AF that are missing or differ in project
    while IFS= read -r rel; do
        src="$SOURCE_GITHUB/$rel"
        tgt="$TARGET_GITHUB/$rel"
        if [[ ! -f "$tgt" ]]; then
            if is_deactivated_skill_unit "$rel"; then
                printf "  -- skip      %-50s  DEACTIVATED (moved to _available/)\n" ".github/$rel"
            else
                printf "  -> project   %-50s  New in AF\n" ".github/$rel"
                ((DIFF_COUNT++)) || true
            fi
        else
            sh="$(source_hash_resolved "$src")"
            th="$(target_classify_hash "$tgt")"
            if [[ "$sh" != "$th" ]]; then
                bh="${BASELINE_HASHES[$rel]:-}"
                if [[ -n "$bh" ]]; then
                    if [[ "$sh" != "$bh" ]] && [[ "$th" == "$bh" ]]; then
                        printf "  -> UPDATE    %-50s  AF changed (safe to deploy)\n" ".github/$rel"
                    elif [[ "$sh" == "$bh" ]] && [[ "$th" != "$bh" ]]; then
                        printf "  <- CUSTOM    %-50s  Project customized (preserved)\n" ".github/$rel"
                    else
                        printf "  !! CONFLICT  %-50s  Both AF and project changed\n" ".github/$rel"
                    fi
                else
                    printf "  <->          %-50s  Modified (no baseline)\n" ".github/$rel"
                fi
                ((DIFF_COUNT++)) || true
            fi
        fi
    done < <(get_af_source_files)

    # Project -> AF: files added in project but not in AF source
    for dir in "${MANIFEST_DIRS[@]}"; do
        tgt_dir="$TARGET_GITHUB/$dir"
        [[ ! -d "$tgt_dir" ]] && continue
        while IFS= read -r -d '' file; do
            rel="${file#"$TARGET_GITHUB"/}"
            src="$SOURCE_GITHUB/$rel"
            if [[ ! -f "$src" ]]; then
                printf "  <- project   %-50s  Added in project\n" ".github/$rel"
                ((DIFF_COUNT++)) || true
            fi
        done < <(find_deployable_files "$tgt_dir")
    done

    # Check vscode files from manifest
    for f in "${MANIFEST_VSCODE_FILES[@]}"; do
        src="$SOURCE_VSCODE/$f"
        tgt="$TARGET_VSCODE/$f"
        if [[ -f "$src" ]] && [[ ! -f "$tgt" ]]; then
            printf "  -> project   %-50s  New in AF\n" ".vscode/$f"
            ((DIFF_COUNT++)) || true
        elif [[ -f "$src" ]] && [[ -f "$tgt" ]]; then
            sh="$(source_hash_resolved "$src")"
            th="$(target_classify_hash "$tgt")"
            if [[ "$sh" != "$th" ]]; then
                bh="${BASELINE_HASHES[vscode/$f]:-}"
                if [[ -n "$bh" ]]; then
                    if [[ "$sh" != "$bh" ]] && [[ "$th" == "$bh" ]]; then
                        printf "  -> UPDATE    %-50s  AF changed (safe to deploy)\n" ".vscode/$f"
                    elif [[ "$sh" == "$bh" ]] && [[ "$th" != "$bh" ]]; then
                        printf "  <- CUSTOM    %-50s  Project customized (preserved)\n" ".vscode/$f"
                    else
                        printf "  !! CONFLICT  %-50s  Both AF and project changed\n" ".vscode/$f"
                    fi
                else
                    printf "  <->          %-50s  Modified (no baseline)\n" ".vscode/$f"
                fi
                ((DIFF_COUNT++)) || true
            fi
        fi
    done

    echo ""
    if [[ "$DIFF_COUNT" -eq 0 ]]; then
        echo "  No differences. Deployment is in sync."
    else
        echo "  $DIFF_COUNT difference(s) found."
        echo ""
        echo "  -> project  : New in AF, not yet deployed"
        echo "  <- project  : Added in project, not in AF source"
        echo "  -> UPDATE   : AF changed, project unchanged (safe to deploy)"
        echo "  <- CUSTOM   : Project customized, AF unchanged (preserved)"
        echo "  !! CONFLICT : Both AF and project changed (needs manual merge)"
        echo "  <->         : Modified (no baseline -- run --update-hashes)"
    fi
    echo ""
    exit 0
fi

# ══════════════════════════════════════════════════════════════════════════
# DEPLOY MODE
# ══════════════════════════════════════════════════════════════════════════
if [[ "$PREFLIGHT" == "true" || "$REQUIRE_PREFLIGHT" == "true" ]]; then
    run_integrity_preflight "$PREFLIGHT_MODE" "$REQUIRE_PREFLIGHT"
fi

BACKUP_PRUNE_DAYS="$(resolve_backup_prune_days)"
if [[ ! "$BACKUP_PRUNE_DAYS" =~ ^[0-9]+$ ]]; then
    echo "Error: backup prune days must be a non-negative integer (CLI or af-env.conf BACKUP_PRUNE_DAYS)" >&2
    exit 1
fi
if [[ "$BACKUP_PRUNE_DAYS" -gt 3650 ]]; then
    echo "Error: backup prune days must be <= 3650" >&2
    exit 1
fi

echo ""
echo "=== AF Deployment ==="
echo "  Source  : $AF_ROOT"
echo "  Target  : $TARGET_DIR"
echo "  Version : $AF_VERSION"
if [[ "$BACKUP_PRUNE_DAYS" -gt 0 ]]; then
    echo "  Backup prune: enabled (older than $BACKUP_PRUNE_DAYS day(s))"
else
    echo "  Backup prune: disabled"
fi
if target_is_git_repo "$TARGET_DIR"; then
    CURRENT_BRANCH="$(get_current_git_branch "$TARGET_DIR")"
    if [[ "$CURRENT_BRANCH" == agent/* ]]; then
        echo "  WARNING: Target repo is on '$CURRENT_BRANCH'. Prefer running framework rollouts on dev/main."
    fi
    for probe in .github/.af-version .vscode/tasks.json; do
        rule="$(payload_ignore_rule "$TARGET_DIR" "$probe")"
        if [[ -n "$rule" ]]; then
            echo "  WARNING: ${probe%%/*}/ is gitignored in the target ($rule) -- this deploy leaves no diff, history or revert in git. Ignore .github/logs/*.yaml instead of the whole tree."
        fi
    done
    add_backup_ignore_rule "$TARGET_DIR"
else
    CURRENT_BRANCH=""
    echo "  Note: Target is not a git repository -- branch checks skipped."
fi
if [[ "$DRY_RUN" == "true" ]]; then
    echo "  [DRY RUN — no changes will be made]"
fi
echo ""

# ── af-github MCP registration (#547) ── twin of the deploy.ps1 step; same reasons.
MCP_TEMPLATE="$AF_ROOT/templates/mcp.json"
TARGET_MCP="$TARGET_DIR/.mcp.json"
if [[ -f "$TARGET_MCP" ]]; then
    if ! grep -qE -e '"af-github"[[:space:]]*:[[:space:]]*\{' "$TARGET_MCP"; then
        echo '  WARN    .mcp.json has no "af-github" server -- GitHub agents get no tools in the Copilot harness (#547).'
        echo '          Merge this entry into mcpServers (the token comes from the AF_GH_TOKEN environment variable):'
        while IFS= read -r line || [[ -n "$line" ]]; do echo "          ${line%$'\r'}"; done <"$MCP_TEMPLATE"
        echo ""
    fi
elif [[ -f "$MCP_TEMPLATE" ]]; then
    if [[ "$DRY_RUN" != "true" ]]; then cp "$MCP_TEMPLATE" "$TARGET_MCP"; fi
    echo "  CREATE  .mcp.json  (af-github MCP server; token from AF_GH_TOKEN)"
    echo ""
fi

# Deploy .github/ directories
echo "  .github/ directories:"
for dir in "${MANIFEST_DIRS[@]}"; do
    src_dir="$SOURCE_GITHUB/$dir"
    [[ ! -d "$src_dir" ]] && continue
    while IFS= read -r -d '' file; do
        rel="${file#"$SOURCE_GITHUB"/}"
        deploy_file "$file" "$TARGET_GITHUB/$rel" ".github/$rel" "$rel"
    done < <(find_deployable_files "$src_dir" | sort -z)
done

echo ""
echo "  .github/ root files:"
for f in "${MANIFEST_ROOT_FILES[@]}"; do
    src="$SOURCE_GITHUB/$f"
    [[ ! -f "$src" ]] && continue
    deploy_file "$src" "$TARGET_GITHUB/$f" ".github/$f" "$f"
done

# Deploy vscode files from manifest
if [[ ${#MANIFEST_VSCODE_FILES[@]} -gt 0 ]]; then
    echo ""
    echo "  .vscode/:"
    for f in "${MANIFEST_VSCODE_FILES[@]}"; do
        src="$SOURCE_VSCODE/$f"
        [[ ! -f "$src" ]] && continue
        deploy_file "$src" "$TARGET_VSCODE/$f" ".vscode/$f" "vscode/$f"
    done
fi

# Write .af-hashes
if [[ "$DRY_RUN" != "true" ]]; then
    write_hash_file
    store_prune
fi
echo ""
echo "  WRITE   .github/.af-hashes"

# Write .af-version
if [[ "$DRY_RUN" != "true" ]]; then
    mkdir -p "$TARGET_GITHUB"
    cat > "$DEPLOYED_VERSION_FILE" <<EOF
version: $AF_VERSION
deployed: $(date -Iseconds 2>/dev/null || date '+%Y-%m-%dT%H:%M:%S')
source: $AF_ROOT
EOF
    if [[ -n "$AF_COMMIT" ]]; then
        printf 'commit: %s\n' "$AF_COMMIT" >> "$DEPLOYED_VERSION_FILE"
    fi
fi
echo "  WRITE   .github/.af-version"

# ── Project context budgets ────────────────────────────────────────────────
# The context budget gate splits its ceilings: AF's own instruction files are
# measured against limits calibrated in the framework repository, and the
# project's own files against limits calibrated here. The second pair cannot
# ship as a constant -- a number that fits this project fails the next one, and
# a number generous enough for every project measures nothing (issue #107).
# So a fresh install seeds them from what the target actually has.
#
# Only on a fresh install. On an update af-env.conf is customizable and
# protected, and whatever is in it is a baseline someone chose; overwriting it
# would erase the drift the gate exists to detect.
if [[ "$AF_ENV_WAS_ABSENT" == "1" && "$DRY_RUN" != "true" ]]; then
    budget_script="$TARGET_GITHUB/scripts/check-context-budget.py"
    py_cmd=""
    for candidate in python3 python; do
        if command -v "$candidate" >/dev/null 2>&1; then py_cmd="$candidate"; break; fi
    done
    if [[ ! -f "$budget_script" ]]; then
        echo "  SKIP    project context budgets -- checker not deployed"
    elif [[ -z "$py_cmd" ]]; then
        echo ""
        echo "  WARN    project context budgets not seeded -- no Python found."
        echo "          af-env.conf carries the framework's own numbers, which do not"
        echo "          describe this project. Run once, then commit af-env.conf:"
        echo "            python .github/scripts/check-context-budget.py --seed-project-budget --force"
    elif "$py_cmd" "$budget_script" --github-dir "$TARGET_GITHUB" --seed-project-budget --force >/dev/null; then
        echo "  SEED    .github/af-env.conf -- project context budgets from this repository"
    else
        echo "  WARN    project context budget seeding failed -- af-env.conf keeps the framework's numbers"
    fi
fi

# Summary
echo ""
echo "=== Summary ==="
echo "  Created:   $STAT_CREATED"
echo "  Updated:   $STAT_UPDATED"
echo "  Unchanged: $STAT_UNCHANGED"
if [[ "$STAT_PROTECTED" -gt 0 ]]; then
    echo "  Protected: $STAT_PROTECTED -- review these manually"
fi
if [[ "$STAT_PRESERVED" -gt 0 ]]; then
    echo "  Preserved: $STAT_PRESERVED -- project customizations kept"
fi
if [[ "$STAT_DEACTIVATED" -gt 0 ]]; then
    echo "  Deactivated: $STAT_DEACTIVATED -- skills moved to _available/, not deployed"
fi
if [[ "$STAT_ACTIVATED" -gt 0 ]]; then
    echo "  Activated: $STAT_ACTIVATED -- library skills deployed to the active copy in skills/"
fi
if [[ "$STAT_MERGED" -gt 0 ]]; then
    echo "  Merged:    $STAT_MERGED -- both sides changed, merged without overlap (backups kept)"
fi
if [[ "$STAT_CONFLICT" -gt 0 ]]; then
    echo "  Conflict:  $STAT_CONFLICT -- both sides changed, use agent to merge"
    echo ""
    echo "  To resolve conflicts: ask the agent to merge, then run --update-hashes (the MCP af_resolve_conflicts prompt automates this)."
fi
if [[ "$DRY_RUN" == "true" ]]; then
    echo ""
    echo "  [DRY RUN — no files were changed. Remove --dry-run to apply.]"
fi

# ── Curated skills consistency ─────────────────────────────────────────────
# Curated state lives in three records (curated-assignments.json, the agent
# regions, .af-skills-curated/INDEX.md) and nothing used to compare them, so a
# lost assignment was silent (#257). Report the actual disagreement; say
# nothing when they agree. Advisory only -- never fails the deploy.
curated_json="$TARGET_GITHUB/skills/curated-assignments.json"
if [[ -f "$curated_json" ]]; then
    curation_probe="$SOURCE_GITHUB/scripts/check-curation-consistency.py"
    python_bin=""
    for candidate in python3 python; do
        if command -v "$candidate" >/dev/null 2>&1; then
            python_bin="$candidate"
            break
        fi
    done

    if [[ -f "$curation_probe" && -n "$python_bin" ]]; then
        curation_out="$("$python_bin" "$curation_probe" --project-dir "$TARGET_DIR" --brief 2>&1 || true)"
        if [[ -n "$curation_out" ]]; then
            echo ""
            echo "$curation_out"
        fi
    else
        # No Python: fall back to the reminder, minus the claim that a deploy
        # resets assignments -- managed regions made that false.
        echo ""
        echo "  Curated skills detected; consistency was not checked (no Python interpreter)."
        echo "  -> Run /af-curate-skills --reapply if agent skill sections look wrong."
    fi
fi

# ── Tier models vs Copilot's catalogue ────────────────────────────────────────
# VS Code only greys out an unknown model, which no agent sees (#421).
# Advisory only -- the catalogue is a snapshot and never fails the deploy.
model_probe="$SOURCE_GITHUB/scripts/check-model-tiers.py"
if [[ -f "$model_probe" ]]; then
    model_python=""
    for candidate in python3 python; do
        if command -v "$candidate" >/dev/null 2>&1; then model_python="$candidate"; break; fi
    done
    echo ""
    if [[ -n "$model_python" ]]; then
        "$model_python" "$model_probe" --source-env "$SOURCE_AF_ENV" --target-env "$TARGET_AF_ENV" 2>&1 || true
    else
        echo "  NOTE    tier models not checked -- no Python interpreter"
    fi
fi

# ── Cost tracking source ───────────────────────────────────────────────────
# A workflow log records `cost: available: false` when VS Code's agent debug
# log is off, and that file is not one anybody opens unprompted. A deploy is
# the one moment an existing consumer is already reading framework output, and
# it is the only channel that reaches installs predating the setting -- the
# .vscode/settings.json that would carry the key is PRESERVE'd on update.
# Advisory only: never fatal, never gating (issue #228).
cost_probe="$SOURCE_GITHUB/scripts/check-cost-source.sh"
if [[ -f "$cost_probe" ]]; then
    cost_output=$(bash "$cost_probe" --brief 2>/dev/null)
    if [[ -n "$cost_output" ]]; then
        echo ""
        echo "$cost_output"
    fi
fi

# ── Test-log plugin ────────────────────────────────────────────────────────────
# pyproject.toml belongs to the project, so the deploy only says what is missing (#180).
if [[ -f "$TARGET_DIR/pyproject.toml" ]] && ! grep -qF 'af_test_log' "$TARGET_DIR/pyproject.toml"; then
    echo ""
    echo "  NOTE    runTests / Test Explorer runs are not logged -- load the af_test_log plugin (#180):"
    echo '          pyproject.toml [tool.pytest.ini_options]: pythonpath = [".github/scripts"], addopts = "-p af_test_log"'
fi

# ── af-command registration (#445) ─────────────────────────────────────────────────────────
# Agents reference `af-command/...`, so the key decides; .code-workspace is JSONC, so text, not a parser.
af_command_found=false
for f in "$TARGET_DIR/.vscode/mcp.json" "$TARGET_DIR"/*.code-workspace "$(dirname "$TARGET_DIR")"/*.code-workspace; do
    if [[ -f "$f" ]] && grep -qE -e '"af-command"[[:space:]]*:[[:space:]]*\{' "$f"; then
        af_command_found=true
        break
    fi
done
if [[ "$af_command_found" == "false" ]]; then
    echo ""
    echo "  NOTE    af-command is not registered -- argument-bearing script runs have no route (#445, #60):"
    echo '          add "af-command": {"type": "stdio", "command": "<venv>/Scripts/af-command-mcp.exe"} under'
    echo '          servers in .vscode/mcp.json or settings.mcp.servers in your .code-workspace'
    echo '          (a user-level registration is not visible from here)'
fi

echo ""
echo "  NOTE    AF supports the VS Code Local harness only: in the Copilot harness its hooks and guards"
echo "          are unverified (#443, #447). Pick Local in the chat's session target."

# Prune stale backups from previous deploy runs
prune_old_backups "$TARGET_DIR" "$BACKUP_PRUNE_DAYS" "$BACKUP_DIR"

if [[ "$DRY_RUN" == "true" ]]; then
    echo ""
    echo "  DRYRUN_JSON {\"mode\":\"dry-run\",\"created\":$STAT_CREATED,\"updated\":$STAT_UPDATED,\"unchanged\":$STAT_UNCHANGED,\"protected\":$STAT_PROTECTED,\"preserved\":$STAT_PRESERVED,\"merged\":$STAT_MERGED,\"deactivated\":$STAT_DEACTIVATED,\"conflict\":$STAT_CONFLICT,\"backup_prune_days\":$BACKUP_PRUNE_DAYS}"
fi

# Backup cleanup
if [[ -n "$BACKUP_DIR" ]] && [[ -d "$BACKUP_DIR" ]]; then
    if [[ "$STAT_CONFLICT" -eq 0 ]]; then
        rm -rf "$BACKUP_DIR"
        echo ""
        echo "  Backup cleaned up (no conflicts)."
    else
        echo ""
        echo "  Backup: $BACKUP_DIR  ($BACKUP_COUNT files)"
        echo "  Delete manually after resolving conflicts."
    fi
fi

echo ""
exit 0
