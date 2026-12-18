<#
.SYNOPSIS
    Deploys the Agent Framework (AF) into a target project.

.DESCRIPTION
    Copies AF-owned files listed in .af-manifest from the framework source
    into a project's .github/ and .vscode/ directories. Uses 3-way merge
    detection (via .af-hashes baseline) to protect project customizations.

    Supports two use cases:
    - UC1 (one-time): Run once to install AF into a project.
    - UC2 (coupled):  Re-run to sync updates from AF source to project.

    The .af-manifest supports annotations:
    - [customizable] -- file contains project-specific content; protected once the project changes it
    - [optional]     -- directory may not exist in AF source; no warning if missing
    - [vscode]       -- file deployed to .vscode/ instead of .github/

    A customizable file the project changed is never overwritten unless -Force
    is used: an AF change to it is a CONFLICT. One still identical to its
    baseline was never customized and takes the AF update (#106). A
    customizable file with no baseline entry is reported PROTECT.

    An ephemeral backup directory (.af-backup-{timestamp}) is created before
    files are overwritten. If no conflicts remain after deploy, the backup
    is automatically deleted. If conflicts exist, the backup persists for
    manual recovery. In a git work tree, .af-backup-*/ is added to the
    project's .gitignore once (#609).

.PARAMETER TargetDir
    Project root directory. Defaults to parent of the _agent-framework directory.

.PARAMETER DryRun
    Show what would be copied without making changes.

.PARAMETER Diff
    Compare AF source against deployed copy. Shows differences in both
    directions with 3-way merge awareness (useful for UC2 bidirectional feedback).

.PARAMETER Force
    Overwrite customizable files even if they were modified in the project.

.PARAMETER UpdateHashes
    Write baseline hashes from current AF source. Run after resolving
    conflicts to establish the baseline for future 3-way merge detection.

.PARAMETER Preflight
    Run integrity preflight checks before deploy. In this mode, failed checks
    are reported but do not block deployment.

.PARAMETER RequirePreflight
    Run integrity preflight checks before deploy and BLOCK deployment on any
    failed check.

.PARAMETER PreflightMode
    Select preflight profile:
    - quick: test-hooks + validate-skills + audit-tools
    - full:  quick + test-worktree-scripts

.PARAMETER ListPreflightChecks
    Print the names of the checks the selected profile would run, then exit
    without running any of them and without touching a target.

.PARAMETER BackupPruneDays
    Automatically delete stale .af-backup-* folders in the target root that
    are older than this many days.
    Set to 0 to disable pruning.
    Precedence: CLI parameter > af-env.conf BACKUP_PRUNE_DAYS > default (14).

.EXAMPLE
    .\deploy.ps1
    Deploys AF to the parent directory.

.EXAMPLE
    .\deploy.ps1 -TargetDir C:\Projects\MyApp -DryRun
    Shows what would be deployed without making changes.

.EXAMPLE
    .\deploy.ps1 -Diff
    Shows differences between AF source and deployed copy.

.EXAMPLE
    .\deploy.ps1 -UpdateHashes
    Writes baseline hashes after resolving merge conflicts.

.EXAMPLE
    .\deploy.ps1 -Preflight -DryRun
    Runs quick integrity checks, reports results, and shows dry-run changes.

.EXAMPLE
    .\deploy.ps1 -RequirePreflight -PreflightMode full
    Runs full integrity checks and blocks deploy if any check fails.

.EXAMPLE
    .\deploy.ps1 -BackupPruneDays 30
    Keeps conflict backups for up to 30 days and prunes older ones.
#>
[CmdletBinding()]
param(
    [string]$TargetDir,
    [switch]$DryRun,
    [switch]$Diff,
    [switch]$Force,
    [switch]$UpdateHashes,
    [switch]$Preflight,
    [switch]$RequirePreflight,
    [ValidateSet('quick', 'full')]
    [string]$PreflightMode = 'quick',
    [switch]$ListPreflightChecks,
    [int]$BackupPruneDays = -1
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ── Configuration ──────────────────────────────────────────────────────────
$AFRoot       = $PSScriptRoot
$SourceGitHub = Join-Path $AFRoot '.github'
$SourceVSCode = Join-Path $AFRoot '.vscode'
$ManifestPath = Join-Path $SourceGitHub '.af-manifest'
$VersionPath  = Join-Path $AFRoot 'VERSION'

# Customizable files, optional dirs, and vscode files are derived from
# .af-manifest annotations — no hardcoded arrays.

# ── Resolve paths ──────────────────────────────────────────────────────────
if (-not $TargetDir) {
    $TargetDir = Split-Path $AFRoot -Parent
}
if (-not (Test-Path $TargetDir -PathType Container)) {
    Write-Error "Target directory not found: $TargetDir"
    exit 1
}
$TargetDir = (Resolve-Path $TargetDir).Path

$TargetGitHub = Join-Path $TargetDir '.github'
$TargetVSCode = Join-Path $TargetDir '.vscode'
$TargetAFEnv = Join-Path $TargetGitHub 'af-env.conf'
# Captured before anything is written. After deployment the file always exists,
# so this is the only moment at which "the target had no AF config" is knowable
# -- and it decides whether the project context budgets are AF's shipped
# placeholders (seed over them) or a baseline someone chose (leave alone).
$script:AFEnvWasAbsent = -not (Test-Path $TargetAFEnv)
$script:BackupPruneDaysFromCli = $PSBoundParameters.ContainsKey('BackupPruneDays')

function Get-AFEnvValue {
    param(
        [string]$Key,
        [string]$Default = ''
    )

    if (-not (Test-Path $TargetAFEnv)) { return $Default }
    $match = Select-String -Path $TargetAFEnv -Pattern "^$([regex]::Escape($Key))=(.+)$" -ErrorAction SilentlyContinue
    if (-not $match) { return $Default }
    return $match.Matches[0].Groups[1].Value.Trim()
}

# ── Agent model tier resolution ────────────────────────────────────────────
# Subagent .agent.md files carry a tier placeholder (__AF_TIER_PREMIUM__ etc.)
# in their `model:` frontmatter. At deploy time it is replaced with the concrete
# model list for that tier: the TARGET project's AF_MODEL_TIER_* override, else
# AF_MODEL_DEFAULT_* from the SOURCE af-env.conf -- the line-up's only home
# (#418). A multi-entry list becomes a YAML array so VS Code tries each model
# until one is available.
$SourceAFEnv = Join-Path $SourceGitHub 'af-env.conf'
function Get-TierModels([string]$Tier) {
    $val = Get-AFEnvValue -Key "AF_MODEL_TIER_$Tier" -Default ''
    if (-not $val -and (Test-Path $SourceAFEnv)) {
        $m = Select-String -Path $SourceAFEnv -Pattern "^AF_MODEL_DEFAULT_$Tier=(.+)$" -ErrorAction SilentlyContinue
        if ($m) { $val = $m.Matches[0].Groups[1].Value.Trim() }
    }
    $models = @($val -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($models.Count -eq 0) { throw "no model list for tier ${Tier}: set AF_MODEL_DEFAULT_$Tier in the framework af-env.conf" }
    return $models
}
# Reasoning effort per tier (#557): project AF_EFFORT_TIER_*, else the SOURCE
# AF_EFFORT_DEFAULT_*. '' (or the override `inherit`) emits no line.
$EffortValues = @('low', 'medium', 'high', 'xhigh', 'max')
function Get-TierEffort([string]$Tier) {
    $key = "AF_EFFORT_TIER_$Tier"
    $val = Get-AFEnvValue -Key $key -Default ''
    if (-not $val -and (Test-Path $SourceAFEnv)) {
        $key = "AF_EFFORT_DEFAULT_$Tier"
        $m = Select-String -Path $SourceAFEnv -Pattern "^$key=(.+)$" -ErrorAction SilentlyContinue
        if ($m) { $val = $m.Matches[0].Groups[1].Value.Trim() }
    }
    if ($val -eq 'inherit') { return '' }
    if ($val -and ($EffortValues -cnotcontains $val)) {
        throw "$key=$val is not a reasoning effort; use one of $($EffortValues -join ', '), inherit, or leave it blank"
    }
    return $val
}
$tierSources = @(Get-ChildItem (Join-Path $SourceGitHub 'agents') -Filter '*.agent.md' -ErrorAction SilentlyContinue |
    Where-Object { Select-String -Path $_.FullName -Pattern '__AF_TIER_' -Quiet })
if ($tierSources.Count -gt 0) { foreach ($t in 'PREMIUM', 'BALANCED', 'EFFICIENT') { $null = Get-TierModels $t; $null = Get-TierEffort $t } }
function Resolve-TierTokens([string]$Text) {
    $nl = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $ownEffort = $Text -cmatch '(?m)^reasoning-effort:'
    foreach ($tier in 'PREMIUM', 'BALANCED', 'EFFICIENT') {
        $placeholder = "__AF_TIER_${tier}__"
        if ($Text -notmatch [regex]::Escape($placeholder)) { continue }
        $models = Get-TierModels $tier
        $effort = Get-TierEffort $tier
        if ($models.Count -le 1) {
            $repl = "model: $($models[0])"
        } else {
            $repl = "model:$nl" + (($models | ForEach-Object { "  - $_" }) -join $nl)
        }
        if ($effort -and -not $ownEffort) { $repl += "${nl}reasoning-effort: $effort" }
        # Match the whole `model: <token>` line without consuming the line break
        # (lookahead), so CRLF/LF endings are preserved. Model names contain no
        # '$', so a literal replacement string is safe.
        $pattern = '(?m)^model:[ \t]*' + [regex]::Escape($placeholder) + '[ \t]*(?=\r?\n|$)'
        $Text = [regex]::Replace($Text, $pattern, $repl)
    }
    return $Text
}
function Get-TierTransform([string]$Source) {
    # Returns transformed content if the file carries a tier token, else $null.
    $raw = [System.IO.File]::ReadAllText($Source)
    if ($raw -notmatch '__AF_TIER_(PREMIUM|BALANCED|EFFICIENT)__') { return $null }
    return (Resolve-TierTokens $raw)
}
function Get-BytesHashUpper([byte[]]$Bytes) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $h = $sha.ComputeHash($Bytes) } finally { $sha.Dispose() }
    return (($h | ForEach-Object { $_.ToString('X2') }) -join '')
}
function Get-StringHashUpper([string]$Text) {
    return (Get-BytesHashUpper ((New-Object System.Text.UTF8Encoding($false)).GetBytes($Text)))
}
# Canonical deployed bytes: UTF-8 without BOM, LF line endings, tier tokens
# resolved. Returns $null for binary (non-UTF-8) content so the caller copies it
# verbatim. Keeps deploy.ps1 byte-identical to the MCP deploy's
# resolved_source_bytes, so switching deploy paths produces no spurious EOL diffs.
function Get-CanonicalBytes([string]$Source) {
    $bytes = [System.IO.File]::ReadAllBytes($Source)
    $decoder = New-Object System.Text.UTF8Encoding($false, $true)  # throw on invalid bytes
    try { $text = $decoder.GetString($bytes) } catch { return $null }  # binary -- copy verbatim
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }  # strip BOM
    $text = $text -replace "`r`n", "`n"
    $text = $text -replace "`r", "`n"
    if ($text -match '__AF_TIER_(PREMIUM|BALANCED|EFFICIENT)__') { $text = Resolve-TierTokens $text }
    return (New-Object System.Text.UTF8Encoding($false)).GetBytes($text)
}
# ── Managed regions (measure #2) ───────────────────────────────────────────
# A deployed file may carry an `AF:MANAGED:{name}` region whose inner content is
# project-owned. The deploy ignores that content for classification (hash over
# the region-stripped file) and preserves it on write (transplant the target's
# region into the framework base). Byte-parity with deploy_core.py
# strip_managed_regions / merge_managed_regions and deploy.sh. Used sparingly --
# prefer af-env.conf for project-specification whenever possible.
$script:ManagedRegionRegex = [regex]::new(
    '(?<start>^[^\n]*AF:MANAGED:(?<name>[\w.\-]+):START[^\n]*\n)(?<body>.*?)(?<end>^[^\n]*AF:MANAGED:\k<name>:END[^\n]*$)',
    [System.Text.RegularExpressions.RegexOptions]::Multiline -bor [System.Text.RegularExpressions.RegexOptions]::Singleline
)
function Strip-ManagedRegions([string]$Text) {
    # Empty every AF:MANAGED region body (keep the marker lines).
    return $script:ManagedRegionRegex.Replace($Text, { param($m) $m.Groups['start'].Value + $m.Groups['end'].Value })
}
function Get-ManagedRegionBodies([string]$Text) {
    $map = @{}
    foreach ($m in $script:ManagedRegionRegex.Matches($Text)) {
        $map[$m.Groups['name'].Value] = $m.Groups['body'].Value
    }
    return $map
}
function Merge-ManagedRegions([string]$BaseText, [string]$OverlayText) {
    # Return BaseText with each region body replaced by OverlayText's same-named
    # region body (transplant project content onto the framework base).
    $overlay = Get-ManagedRegionBodies $OverlayText
    return $script:ManagedRegionRegex.Replace($BaseText, {
            param($m)
            $name = $m.Groups['name'].Value
            $body = if ($overlay.ContainsKey($name)) { $overlay[$name] } else { $m.Groups['body'].Value }
            return $m.Groups['start'].Value + $body + $m.Groups['end'].Value
        })
}
function Get-RegionStrippedBytes([byte[]]$Bytes) {
    # UTF-8 text with managed regions emptied; binary/region-less bytes unchanged.
    $decoder = New-Object System.Text.UTF8Encoding($false, $true)  # throw on invalid bytes
    try { $text = $decoder.GetString($Bytes) } catch { return $Bytes }
    $stripped = Strip-ManagedRegions $text
    if ($stripped -eq $text) { return $Bytes }
    return (New-Object System.Text.UTF8Encoding($false)).GetBytes($stripped)
}
function Get-RegionMergedBytes([byte[]]$Data, [string]$Target) {
    # Transplant the existing target's managed-region content onto the framework
    # base so project-owned regions survive an UPDATE. No-op without regions.
    if (-not (Test-Path $Target)) { return $Data }
    $decoder = New-Object System.Text.UTF8Encoding($false, $true)
    try {
        $baseText = $decoder.GetString($Data)
        $overlayText = $decoder.GetString([System.IO.File]::ReadAllBytes($Target))
    } catch { return $Data }
    $merged = Merge-ManagedRegions $baseText $overlayText
    return (New-Object System.Text.UTF8Encoding($false)).GetBytes($merged)
}
function Get-SourceHashResolved([string]$Source) {
    # Classification hash of the canonical deployed content (LF, no BOM,
    # tier-resolved) with managed-region bodies stripped (region content is
    # project-owned, not framework).
    $canon = Get-CanonicalBytes $Source
    if ($null -eq $canon) { return (Get-FileHash $Source).Hash }
    return (Get-BytesHashUpper (Get-RegionStrippedBytes $canon))
}
function Get-TargetClassifyHash([string]$Target) {
    # Classification hash of a deployed target file (managed regions stripped).
    return (Get-BytesHashUpper (Get-RegionStrippedBytes ([System.IO.File]::ReadAllBytes($Target))))
}

function Get-ActivatedSkillKey([string]$HashKey) {
    # An optional skill the project activated by *moving* skills/_available/{name}/
    # to skills/{name}/. Recreating the _available/ copy left every activated skill
    # twice while the active copy never got a fix (#110), so the library source is
    # deployed onto the active copy instead. Mirror of Test-DeactivatedSkillUnit;
    # parity with deploy_core _activated_unit and deploy.sh activated_skill_key.
    $parts = ($HashKey -replace '\\', '/') -split '/'
    if ($parts.Count -lt 4 -or $parts[0] -ne 'skills' -or $parts[1] -ne '_available') { return $null }
    if (-not (Test-Path (Join-Path $TargetGitHub "skills/$($parts[2])") -PathType Container)) { return $null }
    return 'skills/' + (($parts[2..($parts.Count - 1)]) -join '/')
}

function Test-DeactivatedSkillUnit([string]$HashKey) {
    # Measure #3: an active-by-default skill the project deactivated by *moving* it
    # to skills/_available/{name}/. When the framework still ships skills/{name}/ but
    # the target has skills/_available/{name}/, the deploy classifies it DEACTIVATED
    # (suppressed) instead of re-CREATE-ing it on every run. Parity with deploy_core
    # _is_deactivated_skill_unit and deploy.sh is_deactivated_skill_unit.
    $parts = ($HashKey -replace '\\', '/') -split '/'
    if ($parts.Count -lt 3 -or $parts[0] -ne 'skills' -or $parts[1] -eq '_available') { return $false }
    return (Test-Path (Join-Path $TargetGitHub "skills/_available/$($parts[1])") -PathType Container)
}

function Resolve-BackupPruneDays {
    param([int]$CliValue)

    $defaultDays = 14
    if ($script:BackupPruneDaysFromCli -and $CliValue -ge 0) {
        return $CliValue
    }

    $fromConf = Get-AFEnvValue -Key 'BACKUP_PRUNE_DAYS' -Default ''
    if ($fromConf -and $fromConf -match '^\d+$') {
        return [int]$fromConf
    }

    return $defaultDays
}

function Test-TargetIsGitRepo {
    param([string]$RepoDir)

    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { return $false }
    # Outside a repo git reports on stderr, and PS 5.1 raises redirected native
    # stderr as a NativeCommandError while EAP is 'Stop'. Contain it to this scope.
    $ErrorActionPreference = 'Continue'
    & git -C $RepoDir rev-parse --is-inside-work-tree 2>&1 | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Get-CurrentGitBranch {
    param([string]$RepoDir)

    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { return '' }
    try {
        return (& git -C $RepoDir branch --show-current 2>$null).Trim()
    } catch {
        return ''
    }
}

# The .gitignore rule that ignores a payload tree in the target, or '' (#104).
# A consumer ignoring .github/ received 81 changed files and git showed none of
# them. --no-index asks the rules, so already-tracked files do not mask it.
function Get-PayloadIgnoreRule {
    param([string]$RepoDir, [string]$Probe)

    if (-not (Test-TargetIsGitRepo -RepoDir $RepoDir)) { return '' }
    $ErrorActionPreference = 'Continue'
    $line = & git -C $RepoDir check-ignore -v --no-index -- $Probe 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $line) { return '' }
    return (([string]$line) -split "`t")[0]
}

# Conflict backups are deploy scratch, never source. Left untracked, git status
# lists every file in them, and the foreign guard reported a pruned folder as
# 131 discarded paths (#609). Idempotent: any rule that already covers a
# backup folder is left alone.
function Add-BackupIgnoreRule {
    param([string]$RepoDir)

    if (Get-PayloadIgnoreRule -RepoDir $RepoDir -Probe '.af-backup-00000000000000/probe') { return }
    if ($DryRun) {
        Write-Host '  [DRY RUN] Would add .af-backup-*/ to .gitignore -- conflict backups are not source (#609)' -ForegroundColor Yellow
        return
    }
    $ignorePath = Join-Path $RepoDir '.gitignore'
    $eol = "`n"; $prefix = ''
    if (Test-Path $ignorePath -PathType Leaf) {
        $existing = [IO.File]::ReadAllText($ignorePath)
        if ($existing.Contains("`r`n")) { $eol = "`r`n" }
        if ($existing.Length -gt 0 -and -not $existing.EndsWith("`n")) { $prefix = $eol }
    }
    [IO.File]::AppendAllText($ignorePath, "$prefix# AF deploy conflict backups (#609)$eol.af-backup-*/$eol")
    Write-Host '  GITIGNORE added .af-backup-*/ -- conflict backups are not source (#609)' -ForegroundColor Cyan
}

# ── Read versions ──────────────────────────────────────────────────────────
$AFVersion = if (Test-Path $VersionPath) {
    (Get-Content $VersionPath -Raw).Trim()
} else { 'unknown' }

# VERSION moves only at a release cut, so the commit identifies a deploy between
# releases (#426). Only a tracked payload has one -- a copy inside some other
# checkout would otherwise report that checkout's HEAD. Same rule as
# deploy_core.source_commit and deploy.sh source_commit.
function Get-SourceCommit {
    param([string]$Root)

    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { return '' }
    $ErrorActionPreference = 'Continue'
    & git -C $Root ls-files --error-unmatch -- VERSION *> $null
    if ($LASTEXITCODE -ne 0) { return '' }
    $sha = [string](& git -C $Root rev-parse --short=12 HEAD 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $sha.Trim()) { return '' }
    $dirty = & git -C $Root status --porcelain --untracked-files=no -- . 2>$null
    if ($dirty) { return "$($sha.Trim())-dirty" }
    return $sha.Trim()
}
$AFCommit = Get-SourceCommit -Root $AFRoot

$DeployedVersionFile = Join-Path $TargetGitHub '.af-version'
$DeployedInfo = $null
if (Test-Path $DeployedVersionFile) {
    $DeployedInfo = Get-Content $DeployedVersionFile -Raw
}

# ── Parse manifest with annotations ───────────────────────────────────────
# Format: path  [annotation1, annotation2]
#   [customizable] — project may modify; protected once the project changes it
#   [optional]     — may not exist in AF source; no warning if missing
#   [vscode]       — deployed to .vscode/ instead of .github/

if (-not (Test-Path $ManifestPath)) {
    Write-Error ".af-manifest not found at: $ManifestPath"
    exit 1
}

$ManifestDirs        = @()
$ManifestFiles       = @()
$ManifestVSCodeFiles = @()
$script:CustomizableFiles = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
)
$script:OptionalDirs = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
)
$script:OptionalFiles = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
)

foreach ($rawLine in (Get-Content $ManifestPath)) {
    $line = $rawLine.Trim()
    if (-not $line -or $line.StartsWith('#')) { continue }

    # Parse annotations from end of line: path  [ann1, ann2]
    $annotations = @()
    $entryPath = $line
    if ($line -match '^(.+?)\s+\[(.+)\]\s*$') {
        $entryPath = $Matches[1].Trim()
        $annotations = ($Matches[2] -split ',') | ForEach-Object { $_.Trim().ToLower() }
    }

    $isVSCode       = $annotations -contains 'vscode'
    $isCustomizable = $annotations -contains 'customizable'
    $isOptional     = $annotations -contains 'optional'

    if ($entryPath.EndsWith('/')) {
        $dirName = $entryPath.TrimEnd('/')
        $ManifestDirs += $dirName
        if ($isOptional) { [void]$script:OptionalDirs.Add($dirName) }
    } elseif ($isVSCode) {
        $ManifestVSCodeFiles += $entryPath
        if ($isOptional) { [void]$script:OptionalFiles.Add($entryPath) }
    } else {
        $ManifestFiles += $entryPath
        if ($isOptional) { [void]$script:OptionalFiles.Add($entryPath) }
    }

    if ($isCustomizable) {
        $customKey = if ($isVSCode) { "vscode/$entryPath" } else { $entryPath }
        [void]$script:CustomizableFiles.Add($customKey)
    }
}

# Files within manifest directories are annotation-only (deployed via dir
# traversal). Filter them out to avoid duplicate processing.
$ManifestRootFiles = @()
foreach ($f in $ManifestFiles) {
    $inDir = $false
    foreach ($d in $ManifestDirs) {
        if ($f.StartsWith("$d/")) { $inDir = $true; break }
    }
    if (-not $inDir) { $ManifestRootFiles += $f }
}

# ── Manifest validation ───────────────────────────────────────────────────
foreach ($dir in $ManifestDirs) {
    $srcDir = Join-Path $SourceGitHub $dir
    if (-not (Test-Path $srcDir) -and -not $script:OptionalDirs.Contains($dir)) {
        Write-Host "  WARNING: Manifest directory '$dir/' not found in AF source" -ForegroundColor Yellow
    }
}
foreach ($f in $ManifestRootFiles) {
    $src = Join-Path $SourceGitHub $f
    if (-not (Test-Path $src) -and -not $script:OptionalFiles.Contains($f)) {
        Write-Host "  WARNING: Manifest file '$f' not found in AF source" -ForegroundColor Yellow
    }
}
foreach ($f in $ManifestVSCodeFiles) {
    $src = Join-Path $SourceVSCode $f
    if (-not (Test-Path $src) -and -not $script:OptionalFiles.Contains($f)) {
        Write-Host "  WARNING: Manifest vscode file '$f' not found in AF source" -ForegroundColor Yellow
    }
}

# ── Counters ───────────────────────────────────────────────────────────────
$script:Stats = @{ Created = 0; Updated = 0; Unchanged = 0; Protected = 0; Conflict = 0; Preserved = 0; Deactivated = 0; Activated = 0; Merged = 0 }
$script:BackupDir = $null
$script:BackupCount = 0

# ── Collect all source files ───────────────────────────────────────────────
# Python bytecode caches regenerate whenever a hook/script test runs; they must
# never enter the deploy payload. Exclude them from every file enumeration.
# Files git ignores in a tracked source are runtime state, not payload (#454):
# same rule as deploy_core.git_ignored_files, judged only when VERSION is tracked.
function Get-SourceIgnoredFiles([string]$Root) {
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { return ,$set }
    $ErrorActionPreference = 'Continue'
    & git -C $Root ls-files --error-unmatch -- VERSION *> $null
    if ($LASTEXITCODE -ne 0) { return ,$set }
    $out = & git -C $Root -c core.quotePath=false ls-files --others --ignored --exclude-standard -- .github .vscode 2>$null
    if ($LASTEXITCODE -ne 0) { return ,$set }
    foreach ($rel in @($out)) {
        if ($rel) { [void]$set.Add([System.IO.Path]::GetFullPath((Join-Path $Root $rel))) }
    }
    return ,$set
}
$script:SourceIgnored = Get-SourceIgnoredFiles -Root $AFRoot
function Test-DeployIgnored([string]$FullPath) {
    return ($FullPath -match '[\\/]__pycache__[\\/]') -or ($FullPath -match '\.py[co]$') -or
        $script:SourceIgnored.Contains($FullPath)
}
function Get-AFSourceFiles {
    # Returns relative paths under .github/ (excludes vscode files)
    $files = @()
    foreach ($dir in $ManifestDirs) {
        $srcDir = Join-Path $SourceGitHub $dir
        if (Test-Path $srcDir) {
            Get-ChildItem $srcDir -Recurse -File | Where-Object { -not (Test-DeployIgnored $_.FullName) } | ForEach-Object {
                $rel = ($_.FullName.Substring($SourceGitHub.Length).TrimStart('\', '/')) -replace '\\', '/'
                $files += $rel
            }
        }
    }
    foreach ($f in $ManifestRootFiles) {
        if (Test-Path (Join-Path $SourceGitHub $f)) { $files += $f }
    }
    return $files
}

# ── Hash-based 3-way merge ────────────────────────────────────────────────
function Read-HashFile {
    $hashes = @{}
    $path = Join-Path $TargetGitHub '.af-hashes'
    if (Test-Path $path) {
        Get-Content $path | ForEach-Object {
            if ($_ -match '^([^#=]+)=(.+)$') {
                # Normalize keys to forward slashes so a baseline written on Windows
                # (backslash keys) matches the forward-slash manifest/customizable set.
                $hashes[($Matches[1].Trim() -replace '\\', '/')] = $Matches[2].Trim()
            }
        }
    }
    return $hashes
}

function Write-HashFile {
    param([hashtable]$Hashes)
    $path = Join-Path $TargetGitHub '.af-hashes'
    $lines = @(
        "# AF deployment baseline hashes"
        "# Updated: $(Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')"
        "# Version: $AFVersion"
    )
    $Hashes.GetEnumerator() | Sort-Object Key | ForEach-Object {
        $lines += "$($_.Key)=$($_.Value)"
    }
    [System.IO.File]::WriteAllText($path, (($lines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
}

# ── Baseline content store (#105, #393) ───────────────────────────────────────
# The canonical, region-stripped content behind every recorded hash, so a later
# deploy can 3-way merge a file both sides changed. Gitignored; an object is
# verified against its name before use. Parity with deploy_core _store_*.
$script:StoreDir = Join-Path $TargetGitHub '.af-baseline'
function Save-BaselineObject([byte[]]$Bytes) {
    if ($null -eq $Bytes) { return }
    if (-not (Test-Path $script:StoreDir)) { New-Item -ItemType Directory -Path $script:StoreDir -Force | Out-Null }
    $obj = Join-Path $script:StoreDir (Get-BytesHashUpper $Bytes)
    if (-not (Test-Path $obj)) { [System.IO.File]::WriteAllBytes($obj, $Bytes) }
    $ignore = Join-Path $script:StoreDir '.gitignore'
    if (-not (Test-Path $ignore)) {
        [System.IO.File]::WriteAllText($ignore, "*`n", (New-Object System.Text.UTF8Encoding($false)))
    }
}
function Save-SourceBaseline([string]$Source, [byte[]]$Canon) {
    if ($null -ne $Canon) { Save-BaselineObject (Get-RegionStrippedBytes $Canon) }
    else { Save-BaselineObject ([System.IO.File]::ReadAllBytes($Source)) }
}
function Get-BaselineObject([string]$Digest) {
    $obj = Join-Path $script:StoreDir $Digest
    if (-not (Test-Path $obj -PathType Leaf)) { return $null }
    $bytes = [System.IO.File]::ReadAllBytes($obj)
    if ((Get-BytesHashUpper $bytes) -ne $Digest) { return $null }
    return ,$bytes
}
function Remove-UnreferencedBaselineObjects([hashtable]$Hashes) {
    if (-not (Test-Path $script:StoreDir)) { return }
    $keep = @{}
    foreach ($value in $Hashes.Values) { $keep[[string]$value] = $true }
    Get-ChildItem $script:StoreDir -File |
        Where-Object { $_.Name -ne '.gitignore' -and -not $keep.ContainsKey($_.Name) } |
        Remove-Item -Force
}

function Invoke-ThreeWayMerge([string]$Target, [string]$BaselineHash, [byte[]]$Canon) {
    # The bytes to deploy for a both-sides change that merges cleanly, else $null.
    # All three inputs are canonical LF with managed regions emptied, the form the
    # hashes are taken over; the project's region bodies are transplanted back.
    # Parity with deploy_core _three_way: binary, no git, a missing or tampered
    # store object, or overlap all keep the file CONFLICT.
    if ($null -eq $Canon) { return $null }
    $git = Get-Command git -ErrorAction SilentlyContinue
    if (-not $git) { return $null }
    $base = Get-BaselineObject $BaselineHash
    if ($null -eq $base) { return $null }
    $strict = New-Object System.Text.UTF8Encoding($false, $true)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    try {
        $oursText = $strict.GetString([System.IO.File]::ReadAllBytes($Target))
        $null = $strict.GetString($base)
    } catch { return $null }
    if ($oursText.Length -gt 0 -and $oursText[0] -eq [char]0xFEFF) { $oursText = $oursText.Substring(1) }
    $oursText = ($oursText -replace "`r`n", "`n") -replace "`r", "`n"
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) "af-merge-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        [System.IO.File]::WriteAllBytes((Join-Path $tmp 'ours'), [byte[]](Get-RegionStrippedBytes $utf8.GetBytes($oursText)))
        [System.IO.File]::WriteAllBytes((Join-Path $tmp 'base'), [byte[]]$base)
        [System.IO.File]::WriteAllBytes((Join-Path $tmp 'theirs'), [byte[]](Get-RegionStrippedBytes $Canon))
        # Raw bytes from stdout: `& git` would decode and re-encode the merge.
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $git.Source
        $psi.Arguments = 'merge-file -p ours base theirs'
        $psi.WorkingDirectory = $tmp
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $stderr = $proc.StandardError.ReadToEndAsync()
        $buffer = New-Object System.IO.MemoryStream
        $proc.StandardOutput.BaseStream.CopyTo($buffer)
        $proc.WaitForExit()
        $null = $stderr.Result
        if ($proc.ExitCode -ne 0) { return $null }
        $mergedText = $strict.GetString($buffer.ToArray())
    } catch {
        return $null
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    return ,$utf8.GetBytes((Merge-ManagedRegions $mergedText $oursText))
}

$script:BaselineHashes = Read-HashFile
$script:HasBaseline = $script:BaselineHashes.Count -gt 0
$script:DeployedHashes = @{}
foreach ($k in $script:BaselineHashes.Keys) {
    $script:DeployedHashes[$k] = $script:BaselineHashes[$k]
}

# ── Helper: show content diff on conflict ──────────────────────────────────
function Show-ContentDiff {
    param(
        [string]$FileA,
        [string]$FileB,
        [int]$MaxLines = 15
    )
    try {
        if (Get-Command git -ErrorAction SilentlyContinue) {
            $diffOutput = & git diff --no-index --color=never -U2 -- $FileA $FileB 2>&1
            $diffLines = ($diffOutput | Out-String) -split "`n"
            # Show only change lines (skip headers)
            $body = @($diffLines | Where-Object {
                $_ -match '^[-+@]' -and $_ -notmatch '^(---|\+\+\+|diff |index )'
            })
            $show = $body | Select-Object -First $MaxLines
            foreach ($l in $show) {
                Write-Host "      $l" -ForegroundColor DarkGray
            }
            if ($body.Count -gt $MaxLines) {
                Write-Host "      ... ($($body.Count - $MaxLines) more lines)" -ForegroundColor DarkGray
            }
        } else {
            $cmp = Compare-Object (Get-Content $FileA) (Get-Content $FileB) |
                   Select-Object -First $MaxLines
            foreach ($c in $cmp) {
                $indicator = if ($c.SideIndicator -eq '<=') { '- ' } else { '+ ' }
                Write-Host "      $indicator$($c.InputObject)" -ForegroundColor DarkGray
            }
        }
    } catch {
        # Diff display is best-effort — never blocks deployment
    }
}

# ── Helper: ephemeral backup before overwrite ──────────────────────────────
function Backup-BeforeOverwrite {
    param(
        [string]$TargetFile,
        [string]$DisplayPath
    )
    if ($DryRun -or -not (Test-Path $TargetFile)) { return }

    if (-not $script:BackupDir) {
        $timestamp = Get-Date -Format 'yyyyMMddHHmmss'
        $script:BackupDir = Join-Path $TargetDir ".af-backup-$timestamp"
    }
    $backupPath = Join-Path $script:BackupDir $DisplayPath
    $backupParent = Split-Path $backupPath -Parent
    if (-not (Test-Path $backupParent)) {
        New-Item -Path $backupParent -ItemType Directory -Force | Out-Null
    }
    Copy-Item $TargetFile $backupPath
    $script:BackupCount++
}

function Invoke-PruneOldBackups {
    param(
        [string]$RootDir,
        [int]$Days,
        [string]$ActiveBackupDir
    )

    if ($Days -le 0) { return }

    $cutoff = (Get-Date).AddDays(-$Days)
    $staleBackups = @(Get-ChildItem -Path $RootDir -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -like '.af-backup-*' -and
            $_.LastWriteTime -lt $cutoff -and
            (-not $ActiveBackupDir -or $_.FullName -ne $ActiveBackupDir)
        })

    if ($staleBackups.Count -eq 0) { return }

    Write-Host ""
    Write-Host "=== Backup Prune ===" -ForegroundColor Cyan
    if ($DryRun) {
        Write-Host "  [DRY RUN] Would remove $($staleBackups.Count) stale backup folder(s) older than $Days day(s)." -ForegroundColor Yellow
        foreach ($b in ($staleBackups | Sort-Object LastWriteTime)) {
            Write-Host "  WOULD   $($b.FullName)" -ForegroundColor Yellow
        }
        return
    }

    foreach ($b in ($staleBackups | Sort-Object LastWriteTime)) {
        Remove-Item $b.FullName -Recurse -Force
        Write-Host "  PRUNE   $($b.FullName)" -ForegroundColor Cyan
    }
    Write-Host "  Pruned $($staleBackups.Count) stale backup folder(s) older than $Days day(s)." -ForegroundColor Green
}

function Invoke-CleanupConflictBackups {
    param([string]$RootDir)

    $backups = @(Get-ChildItem -Path $RootDir -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like '.af-backup-*' })

    if ($backups.Count -eq 0) { return }

    Write-Host ""
    Write-Host "=== Conflict Backup Cleanup ===" -ForegroundColor Cyan
    if ($DryRun) {
        Write-Host "  [DRY RUN] Would remove $($backups.Count) conflict backup folder(s)." -ForegroundColor Yellow
        foreach ($b in ($backups | Sort-Object LastWriteTime)) {
            Write-Host "  WOULD   $($b.FullName)" -ForegroundColor Yellow
        }
        return
    }

    foreach ($b in ($backups | Sort-Object LastWriteTime)) {
        Remove-Item $b.FullName -Recurse -Force
        Write-Host "  CLEAN   $($b.FullName)" -ForegroundColor Cyan
    }
    Write-Host "  Removed $($backups.Count) conflict backup folder(s)." -ForegroundColor Green
}

function Test-NotebookGitFilterConfig {
    if (-not (Test-Path $TargetAFEnv)) { return 0 }
    $notebooksEnabled = Select-String -Path $TargetAFEnv -Pattern '^NOTEBOOKS_ENABLED=true$' -Quiet
    if (-not $notebooksEnabled) { return 0 }

    $gitattributesPath = Join-Path $TargetDir '.gitattributes'
    if (-not (Test-Path $gitattributesPath)) { return 2 }

    $hasFilter = Select-String -Path $gitattributesPath -Pattern 'filter=nbstripout' -Quiet
    if (-not $hasFilter) { return 2 }

    return 0
}

function Find-PythonCommand {
    $candidates = @('python', 'py', 'python3')
    foreach ($cmd in $candidates) {
        $found = Get-Command $cmd -ErrorAction SilentlyContinue
        if ($found) {
            if ($cmd -eq 'py') {
                return @($found.Source, '-3')
            }
            return @($found.Source)
        }
    }
    return @()
}

# Building the check list is separate from running it, so that a caller can ask
# what preflight consists of without paying for its execution (#334).
function Get-IntegrityPreflightChecks {
    param(
        [ValidateSet('quick', 'full')]
        [string]$Mode
    )

    $checks = @(
        [PSCustomObject]@{
            Name = 'Hook integration tests'
            Run  = {
                $scriptPath = Join-Path $AFRoot '.github/scripts/test-hooks.ps1'
                & powershell -NoProfile -ExecutionPolicy Bypass -File $scriptPath | Out-Null
                return $LASTEXITCODE
            }
        },
        [PSCustomObject]@{
            Name = 'Skills validation'
            Run  = {
                $scriptPath = Join-Path $AFRoot '.github/scripts/validate-skills.py'
                $py = @(Find-PythonCommand)
                if (-not $py -or $py.Count -eq 0) {
                    return 127
                }
                if ($py.Count -gt 1) {
                    & $py[0] $py[1] $scriptPath | Out-Null
                } else {
                    & $py[0] $scriptPath | Out-Null
                }
                return $LASTEXITCODE
            }
        },
        [PSCustomObject]@{
            Name = 'Tool audit'
            Run  = {
                $scriptPath = Join-Path $AFRoot '.github/scripts/audit-tools.ps1'
                & powershell -NoProfile -ExecutionPolicy Bypass -File $scriptPath | Out-Null
                return $LASTEXITCODE
            }
        },
        [PSCustomObject]@{
            Name = 'Notebook git filter alignment (NOTEBOOKS_ENABLED=true)'
            Run  = {
                return (Test-NotebookGitFilterConfig)
            }
        }
    )

    if ($Mode -eq 'full') {
        $checks += [PSCustomObject]@{
            Name = 'Worktree integration tests'
            Run  = {
                $scriptPath = Join-Path $AFRoot '.github/scripts/test-worktree-scripts.ps1'
                & powershell -NoProfile -ExecutionPolicy Bypass -File $scriptPath | Out-Null
                return $LASTEXITCODE
            }
        }
    }

    return $checks
}

function Invoke-IntegrityPreflight {
    param(
        [ValidateSet('quick', 'full')]
        [string]$Mode,
        [switch]$Required
    )

    Write-Host "=== AF Preflight ($Mode) ===" -ForegroundColor Cyan

    $checks = @(Get-IntegrityPreflightChecks -Mode $Mode)

    $failed = @()
    foreach ($check in $checks) {
        Write-Host "  RUN     $($check.Name)"
        $code = & $check.Run
        if ($code -eq 0) {
            Write-Host "  PASS    $($check.Name)" -ForegroundColor Green
        } else {
            Write-Host "  FAIL    $($check.Name) (exit $code)" -ForegroundColor Red
            $failed += "$($check.Name) [exit $code]"
        }
    }

    if ($failed.Count -eq 0) {
        Write-Host "  RESULT  PASS ($($checks.Count)/$($checks.Count))" -ForegroundColor Green
        Write-Host ""
        return $true
    }

    Write-Host "  RESULT  FAIL ($($checks.Count - $failed.Count)/$($checks.Count))" -ForegroundColor Yellow
    foreach ($f in $failed) { Write-Host "          - $f" -ForegroundColor Yellow }
    Write-Host ""

    if ($Required) {
        Write-Host "Preflight required and failed. Deployment blocked." -ForegroundColor Red
        exit 1
    }

    Write-Host "Preflight failed, but deployment will continue (optional mode)." -ForegroundColor Yellow
    Write-Host ""
    return $false
}

# ── ListPreflightChecks mode ──────────────────────────────────────────────
# Answers "what does preflight consist of" without running it and without a
# target. The regression suite asserting that composition used to execute every
# check, which re-ran test-hooks.ps1 inside another suite: 708 of that suite's
# 788 seconds, for a string comparison whose result it never read (#334).
if ($ListPreflightChecks) {
    Write-Host "=== AF Preflight checks ($PreflightMode) ==="
    foreach ($check in (Get-IntegrityPreflightChecks -Mode $PreflightMode)) {
        Write-Host "  CHECK   $($check.Name)"
    }
    exit 0
}

# ── UpdateHashes mode ─────────────────────────────────────────────────────
if ($UpdateHashes) {
    Write-Host ""
    Write-Host "=== Update AF Baseline Hashes ===" -ForegroundColor Cyan
    $sourceFiles = Get-AFSourceFiles
    $hashEntries = @{}
    foreach ($rel in $sourceFiles) {
        $src = Join-Path $SourceGitHub $rel
        $hashEntries[$rel] = Get-SourceHashResolved $src
        if (-not $DryRun) { Save-SourceBaseline $src (Get-CanonicalBytes $src) }
    }
    foreach ($f in $ManifestVSCodeFiles) {
        $src = Join-Path $SourceVSCode $f
        if (Test-Path $src) {
            $hashEntries["vscode/$f"] = Get-SourceHashResolved $src
            if (-not $DryRun) { Save-SourceBaseline $src (Get-CanonicalBytes $src) }
        }
    }
    if (-not $DryRun) {
        Write-HashFile $hashEntries
        Remove-UnreferencedBaselineObjects $hashEntries
        Write-Host "  Wrote .af-hashes with $($hashEntries.Count) entries (v$AFVersion)" -ForegroundColor Green
    } else {
        Write-Host "  [DRY RUN] Would write .af-hashes with $($hashEntries.Count) entries" -ForegroundColor Yellow
    }
    # When hashes are refreshed, previous conflict backups are no longer needed --
    # unless the payload is gitignored: then the backup is the only rollback (#104).
    $payloadIgnore = Get-PayloadIgnoreRule -RepoDir $TargetDir -Probe '.github/.af-version'
    if ($payloadIgnore) {
        Write-Host "  KEEP    conflict backups -- .github/ is gitignored ($payloadIgnore), so they are the only rollback" -ForegroundColor Yellow
    } else {
        Invoke-CleanupConflictBackups -RootDir $TargetDir
    }
    Write-Host ""
    exit 0
}

# ── Publish a single file ──────────────────────────────────────────────────
function Publish-SingleFile {
    param(
        [string]$Source,
        [string]$Target,
        [string]$DisplayPath,
        [string]$HashKey,
        [string]$MovedFrom
    )
    if (-not $HashKey) {
        $HashKey = $DisplayPath -replace '^\.github/', ''
    }
    $activeKey = Get-ActivatedSkillKey $HashKey
    if ($activeKey) {
        Write-Host "  ACTIVATED $DisplayPath  (skill moved to skills/)" -ForegroundColor DarkGray
        $script:Stats.Activated++
        Publish-SingleFile -Source $Source -Target (Join-Path $TargetGitHub $activeKey) -DisplayPath ".github/$activeKey" -HashKey $activeKey -MovedFrom $HashKey
        # The moved-from key outlives the move only while a stale duplicate is on disk;
        # its baseline moves to the active key, or a skipped CONFLICT reads as
        # new-in-AF next run. Parity with deploy_core apply.
        if (-not (Test-Path $Target -PathType Leaf) -and $script:DeployedHashes.ContainsKey($HashKey)) {
            $carried = $script:DeployedHashes[$HashKey]
            $script:DeployedHashes.Remove($HashKey)
            if (-not $script:DeployedHashes.ContainsKey($activeKey)) { $script:DeployedHashes[$activeKey] = $carried }
        }
        return
    }
    $isCustom = $script:CustomizableFiles.Contains($HashKey)
    $exists = Test-Path $Target
    $canon = Get-CanonicalBytes $Source
    # Classification hash strips managed regions ($canon is kept intact for the write).
    $sourceHash = if ($null -ne $canon) { Get-BytesHashUpper (Get-RegionStrippedBytes $canon) } else { (Get-FileHash $Source).Hash }

    # ── New file: always deploy ──
    if (-not $exists) {
        if (Test-DeactivatedSkillUnit $HashKey) {
            Write-Host "  DEACTIVATED $DisplayPath  (skill moved to _available/)" -ForegroundColor DarkGray
            $script:Stats.Deactivated++
            # Keep the _available/ copy current, or re-activation restores a stale skill (#384).
            $availKey = 'skills/_available/' + $HashKey.Substring('skills/'.Length)
            Publish-SingleFile -Source $Source -Target (Join-Path $TargetGitHub $availKey) -DisplayPath ".github/$availKey" -HashKey $availKey
            return
        }
        Write-Host "  CREATE  $DisplayPath" -ForegroundColor Green
        $script:Stats.Created++
        $script:DeployedHashes[$HashKey] = $sourceHash
    } else {
        $targetHash = Get-TargetClassifyHash $Target

        # ── Identical: nothing to do ──
        if ($sourceHash -eq $targetHash) {
            $script:DeployedHashes[$HashKey] = $sourceHash
            $script:Stats.Unchanged++
            if (-not $DryRun) { Save-SourceBaseline $Source $canon }
            return
        }

        # ── 3-way merge detection ──
        $baselineHash = $script:BaselineHashes[$HashKey]
        # A moved file keeps the baseline of the key it was moved from (#110).
        if (-not $baselineHash -and $MovedFrom) { $baselineHash = $script:BaselineHashes[$MovedFrom] }

        if ($baselineHash) {
            $afChanged   = $sourceHash -ne $baselineHash
            $projChanged = $targetHash -ne $baselineHash

            # Customizable files the project changed: never auto-overwrite (unless
            # -Force). One still equal to its baseline was never customized, so it
            # takes the update below like any other file (#106).
            if ($isCustom -and $projChanged -and -not $Force) {
                if ($afChanged) {
                    Write-Host "  CONFLICT $DisplayPath  (both AF and project changed)" -ForegroundColor Red
                    Show-ContentDiff $Source $Target
                    $script:Stats.Conflict++
                } else {
                    Write-Host "  PRESERVE $DisplayPath  (project customization)" -ForegroundColor Magenta
                    $script:Stats.Preserved++
                }
                return
            }

            # Non-customizable (or Force) 3-way merge
            if ($afChanged -and -not $projChanged) {
                Write-Host "  UPDATE  $DisplayPath" -ForegroundColor Cyan
                $script:Stats.Updated++
                $script:DeployedHashes[$HashKey] = $sourceHash
            } elseif (-not $afChanged -and $projChanged) {
                Write-Host "  PRESERVE $DisplayPath  (project customization)" -ForegroundColor Magenta
                $script:Stats.Preserved++
                return
            } else {
                # [customizable] files belong to the project and are never merged (#105).
                $merged = if ($isCustom) { $null } else { Invoke-ThreeWayMerge $Target $baselineHash $canon }
                if ($null -ne $merged) {
                    Write-Host "  MERGE   $DisplayPath  (both sides changed, merged without overlap)" -ForegroundColor Cyan
                    $script:Stats.Merged++
                    $script:DeployedHashes[$HashKey] = $sourceHash
                    if (-not $DryRun) {
                        Backup-BeforeOverwrite -TargetFile $Target -DisplayPath $DisplayPath
                        [System.IO.File]::WriteAllBytes($Target, [byte[]]$merged)
                        Save-SourceBaseline $Source $canon
                    }
                    return
                }
                Write-Host "  CONFLICT $DisplayPath  (both AF and project changed)" -ForegroundColor Red
                Show-ContentDiff $Source $Target
                $script:Stats.Conflict++
                return
            }
        } elseif ($script:HasBaseline) {
            # Hash file exists but file not tracked — new in AF
            if ($isCustom -and -not $Force) {
                Write-Host "  PROTECT $DisplayPath  (new in AF, customizable -- review manually)" -ForegroundColor Yellow
                $script:Stats.Protected++
                return
            }
            Write-Host "  UPDATE  $DisplayPath" -ForegroundColor Cyan
            $script:Stats.Updated++
            $script:DeployedHashes[$HashKey] = $sourceHash
        } else {
            # No hash file — bootstrap — conservative
            if ($isCustom -and -not $Force) {
                Write-Host "  PROTECT $DisplayPath  (customizable -- use -Force to overwrite)" -ForegroundColor Yellow
                $script:Stats.Protected++
                return
            }
            Write-Host "  CONFLICT $DisplayPath  (no baseline -- run -UpdateHashes after resolving)" -ForegroundColor Red
            Show-ContentDiff $Source $Target
            $script:Stats.Conflict++
            return
        }
    }

    # Perform the copy (with backup for existing files)
    if (-not $DryRun) {
        Backup-BeforeOverwrite -TargetFile $Target -DisplayPath $DisplayPath
        $dir = Split-Path $Target -Parent
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if ($null -ne $canon) {
            # Preserve the target's managed-region content on write.
            [System.IO.File]::WriteAllBytes($Target, (Get-RegionMergedBytes $canon $Target))
        } else {
            Copy-Item $Source $Target -Force
        }
        Save-SourceBaseline $Source $canon
    }
}

# ══════════════════════════════════════════════════════════════════════════
# DIFF MODE
# ══════════════════════════════════════════════════════════════════════════
if ($Diff) {
    try {
        Write-Host ""
        Write-Host "=== AF Deployment Diff ===" -ForegroundColor Cyan
        Write-Host "  AF source version : $AFVersion"
        $deployedVer = if ($DeployedInfo) { ($DeployedInfo -split "`n")[0] } else { '(not deployed)' }
        Write-Host "  Deployed version  : $deployedVer"
        Write-Host ""

        $sourceFiles = Get-AFSourceFiles
        $diffs = @()

        # Source -> project: files in AF that are missing or differ in project
        foreach ($rel in $sourceFiles) {
            $src = Join-Path $SourceGitHub $rel
            $tgt = Join-Path $TargetGitHub $rel
            if (-not (Test-Path $tgt)) {
                $diffs += [PSCustomObject]@{ File = ".github/$rel"; Direction = '-> project'; Status = 'New in AF (not deployed)' }
            } elseif ((Get-SourceHashResolved $src) -ne (Get-TargetClassifyHash $tgt)) {
                $bh = $script:BaselineHashes[$rel]
                if ($bh) {
                    $sh = Get-SourceHashResolved $src
                    $th = Get-TargetClassifyHash $tgt
                    if (($sh -ne $bh) -and ($th -eq $bh)) {
                        $diffs += [PSCustomObject]@{ File = ".github/$rel"; Direction = '-> UPDATE'; Status = 'AF changed (safe to deploy)' }
                    } elseif (($sh -eq $bh) -and ($th -ne $bh)) {
                        $diffs += [PSCustomObject]@{ File = ".github/$rel"; Direction = '<- CUSTOM'; Status = 'Project customized (preserved)' }
                    } else {
                        $diffs += [PSCustomObject]@{ File = ".github/$rel"; Direction = '!! CONFLICT'; Status = 'Both AF and project changed' }
                    }
                } else {
                    $diffs += [PSCustomObject]@{ File = ".github/$rel"; Direction = '<->'; Status = 'Modified (no baseline)' }
                }
            }
        }

        # Project -> AF: files added in project but not in AF source
        foreach ($dir in $ManifestDirs) {
            $tgtDir = Join-Path $TargetGitHub $dir
            if (Test-Path $tgtDir) {
                Get-ChildItem $tgtDir -Recurse -File | Where-Object { -not (Test-DeployIgnored $_.FullName) } | ForEach-Object {
                    $rel = $_.FullName.Substring($TargetGitHub.Length).TrimStart('\', '/')
                    $src = Join-Path $SourceGitHub $rel
                    if (-not (Test-Path $src)) {
                        $diffs += [PSCustomObject]@{ File = ".github/$rel"; Direction = '<- project'; Status = 'Added in project (not in AF source)' }
                    }
                }
            }
        }

        # Check vscode files from manifest
        foreach ($f in $ManifestVSCodeFiles) {
            $src = Join-Path $SourceVSCode $f
            $tgt = Join-Path $TargetVSCode $f
            if ((Test-Path $src) -and -not (Test-Path $tgt)) {
                $diffs += [PSCustomObject]@{ File = ".vscode/$f"; Direction = '-> project'; Status = 'New in AF (not deployed)' }
            } elseif ((Test-Path $src) -and (Test-Path $tgt)) {
                $sh = Get-SourceHashResolved $src
                $th = Get-TargetClassifyHash $tgt
                if ($sh -ne $th) {
                    $bh = $script:BaselineHashes["vscode/$f"]
                    if ($bh) {
                        if (($sh -ne $bh) -and ($th -eq $bh)) {
                            $diffs += [PSCustomObject]@{ File = ".vscode/$f"; Direction = '-> UPDATE'; Status = 'AF changed (safe to deploy)' }
                        } elseif (($sh -eq $bh) -and ($th -ne $bh)) {
                            $diffs += [PSCustomObject]@{ File = ".vscode/$f"; Direction = '<- CUSTOM'; Status = 'Project customized (preserved)' }
                        } else {
                            $diffs += [PSCustomObject]@{ File = ".vscode/$f"; Direction = '!! CONFLICT'; Status = 'Both AF and project changed' }
                        }
                    } else {
                        $diffs += [PSCustomObject]@{ File = ".vscode/$f"; Direction = '<->'; Status = 'Modified (no baseline)' }
                    }
                }
            }
        }

        if ($diffs.Count -eq 0) {
            Write-Host "  No differences. Deployment is in sync." -ForegroundColor Green
        } else {
            $diffs | Format-Table File, Direction, Status -AutoSize
            Write-Host "  $($diffs.Count) difference(s) found." -ForegroundColor Yellow
            Write-Host ""
            Write-Host "  -> project  : New in AF, not yet deployed"
            Write-Host '  <- project  : Added in project, not in AF source'
            Write-Host '  -> UPDATE   : AF changed, project unchanged (safe to deploy)'
            Write-Host '  <- CUSTOM   : Project customized, AF unchanged (preserved)'
            Write-Host '  !! CONFLICT : Both AF and project changed (needs manual merge)'
            Write-Host '  <->         : Modified (no baseline -- run -UpdateHashes)'
        }
        Write-Host ""
    } catch {
        Write-Host ""
        Write-Host "  Error during diff: $_" -ForegroundColor Red
        Write-Host ""
        exit 1
    }
    exit 0
}

# ══════════════════════════════════════════════════════════════════════════
# DEPLOY MODE
# ══════════════════════════════════════════════════════════════════════════
if ($Preflight -or $RequirePreflight) {
    [void](Invoke-IntegrityPreflight -Mode $PreflightMode -Required:$RequirePreflight)
}

$resolvedBackupPruneDays = Resolve-BackupPruneDays -CliValue $BackupPruneDays
if ($resolvedBackupPruneDays -lt 0 -or $resolvedBackupPruneDays -gt 3650) {
    Write-Error 'BackupPruneDays must be in range 0..3650 (CLI or af-env.conf BACKUP_PRUNE_DAYS).'
    exit 1
}

Write-Host ""
Write-Host "=== AF Deployment ===" -ForegroundColor Cyan
Write-Host "  Source  : $AFRoot"
Write-Host "  Target  : $TargetDir"
Write-Host "  Version : $AFVersion"
if ($resolvedBackupPruneDays -gt 0) {
    Write-Host "  Backup prune: enabled (older than $resolvedBackupPruneDays day(s))"
} else {
    Write-Host "  Backup prune: disabled"
}
if (Test-TargetIsGitRepo -RepoDir $TargetDir) {
    $currentBranch = Get-CurrentGitBranch -RepoDir $TargetDir
    if ($currentBranch -like 'agent/*') {
        Write-Host "  WARNING: Target repo is on '$currentBranch'. Prefer running framework rollouts on dev/main." -ForegroundColor Yellow
    }
    foreach ($probe in @(@{ Tree = '.github/'; Path = '.github/.af-version' }, @{ Tree = '.vscode/'; Path = '.vscode/tasks.json' })) {
        $rule = Get-PayloadIgnoreRule -RepoDir $TargetDir -Probe $probe.Path
        if ($rule) {
            Write-Host "  WARNING: $($probe.Tree) is gitignored in the target ($rule) -- this deploy leaves no diff, history or revert in git. Ignore .github/logs/*.yaml instead of the whole tree." -ForegroundColor Yellow
        }
    }
    Add-BackupIgnoreRule -RepoDir $TargetDir
} else {
    Write-Host '  Note: Target is not a git repository -- branch checks skipped.'
}
if ($DryRun) { Write-Host '  [DRY RUN -- no changes will be made]' -ForegroundColor Yellow }
Write-Host ""

# ── af-github MCP registration (#547) ─────────────────────────────────────────
# The Copilot harness reads a repo-root .mcp.json, and a subagent grant against a
# server named `github` never resolves -- so the GitHub agents grant af-github/<tool>.
# Ahead of the payload copy so the bash twin's suite can stop once it is past here.
# A project's own .mcp.json is never edited, only told what it lacks.
$mcpTemplate = Join-Path $AFRoot 'templates\mcp.json'
$targetMcp = Join-Path $TargetDir '.mcp.json'
if (Test-Path -LiteralPath $targetMcp -PathType Leaf) {
    if ([string](Get-Content -LiteralPath $targetMcp -Raw) -notmatch '"af-github"\s*:\s*\{') {
        Write-Host '  WARN    .mcp.json has no "af-github" server -- GitHub agents get no tools in the Copilot harness (#547).' -ForegroundColor Yellow
        Write-Host '          Merge this entry into mcpServers (the token comes from the AF_GH_TOKEN environment variable):' -ForegroundColor Yellow
        foreach ($l in (Get-Content -LiteralPath $mcpTemplate)) { Write-Host "          $l" -ForegroundColor Yellow }
        Write-Host ""
    }
} elseif (Test-Path -LiteralPath $mcpTemplate) {
    if (-not $DryRun) { Copy-Item -LiteralPath $mcpTemplate -Destination $targetMcp }
    Write-Host '  CREATE  .mcp.json  (af-github MCP server; token from AF_GH_TOKEN)' -ForegroundColor Green
    Write-Host ""
}

# Deploy .github/ directories
Write-Host "  .github/ directories:" -ForegroundColor White
foreach ($dir in $ManifestDirs) {
    $srcDir = Join-Path $SourceGitHub $dir
    if (-not (Test-Path $srcDir)) { continue }
    Get-ChildItem $srcDir -Recurse -File | Where-Object { -not (Test-DeployIgnored $_.FullName) } | ForEach-Object {
        $rel = ($_.FullName.Substring($SourceGitHub.Length).TrimStart('\', '/')) -replace '\\', '/'
        Publish-SingleFile -Source $_.FullName `
                          -Target (Join-Path $TargetGitHub $rel) `
                          -DisplayPath ".github/$rel" `
                          -HashKey $rel
    }
}

# Deploy .github/ root files
Write-Host ""
Write-Host "  .github/ root files:" -ForegroundColor White
foreach ($file in $ManifestRootFiles) {
    $src = Join-Path $SourceGitHub $file
    if (-not (Test-Path $src)) { continue }
    Publish-SingleFile -Source $src `
                      -Target (Join-Path $TargetGitHub $file) `
                      -DisplayPath ".github/$file" `
                      -HashKey $file
}

# Deploy vscode files from manifest
if ($ManifestVSCodeFiles.Count -gt 0) {
    Write-Host ""
    Write-Host "  .vscode/:" -ForegroundColor White
    foreach ($f in $ManifestVSCodeFiles) {
        $src = Join-Path $SourceVSCode $f
        if (-not (Test-Path $src)) { continue }
        Publish-SingleFile -Source $src `
                          -Target (Join-Path $TargetVSCode $f) `
                          -DisplayPath ".vscode/$f" `
                          -HashKey "vscode/$f"
    }
}

# Write .af-hashes
if (-not $DryRun) {
    Write-HashFile $script:DeployedHashes
    Remove-UnreferencedBaselineObjects $script:DeployedHashes
}
Write-Host ""
Write-Host "  WRITE   .github/.af-hashes" -ForegroundColor Cyan

# Write .af-version
$versionContent = @"
version: $AFVersion
deployed: $(Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')
source: $AFRoot
"@
if ($AFCommit) { $versionContent += "`ncommit: $AFCommit" }
if (-not $DryRun) {
    if (-not (Test-Path $TargetGitHub)) {
        New-Item -ItemType Directory -Path $TargetGitHub -Force | Out-Null
    }
    $vc = ($versionContent -replace "`r`n", "`n" -replace "`r", "`n")
    if (-not $vc.EndsWith("`n")) { $vc += "`n" }
    [System.IO.File]::WriteAllText($DeployedVersionFile, $vc, (New-Object System.Text.UTF8Encoding($false)))
}
Write-Host "  WRITE   .github/.af-version" -ForegroundColor Cyan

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
if ($script:AFEnvWasAbsent -and -not $DryRun) {
    $budgetScript = Join-Path $TargetGitHub 'scripts\check-context-budget.py'
    $py = @(Find-PythonCommand)
    if (-not (Test-Path $budgetScript)) {
        Write-Host "  SKIP    project context budgets -- checker not deployed" -ForegroundColor DarkGray
    } elseif ($py.Count -eq 0) {
        Write-Host ""
        Write-Host "  WARN    project context budgets not seeded -- no Python found." -ForegroundColor Yellow
        Write-Host "          af-env.conf carries the framework's own numbers, which do not" -ForegroundColor Yellow
        Write-Host "          describe this project. Run once, then commit af-env.conf:" -ForegroundColor Yellow
        Write-Host "            python .github/scripts/check-context-budget.py --seed-project-budget --force" -ForegroundColor Yellow
    } else {
        $seedArgs = @($budgetScript, '--github-dir', $TargetGitHub, '--seed-project-budget', '--force')
        if ($py.Count -gt 1) {
            & $py[0] $py[1] @seedArgs | Out-Null
        } else {
            & $py[0] @seedArgs | Out-Null
        }
        if ($LASTEXITCODE -eq 0) {
            Write-Host "  SEED    .github/af-env.conf -- project context budgets from this repository" -ForegroundColor Cyan
        } else {
            Write-Host "  WARN    project context budget seeding failed (exit $LASTEXITCODE) -- af-env.conf keeps the framework's numbers" -ForegroundColor Yellow
        }
    }
}

# ── Duplicate activation check ─────────────────────────────────────────────
# Activation is a move, and the deploy now updates the active copy in place
# (#110). A skill still present in both places predates that: name it so the
# stale _available/ copy can be removed.
$staleSkills = @()
$targetAvailable = Join-Path $TargetGitHub 'skills\_available'
$targetSkills    = Join-Path $TargetGitHub 'skills'
if ((Test-Path $targetAvailable) -and (Test-Path $targetSkills)) {
    foreach ($activeDir in (Get-ChildItem $targetSkills -Directory)) {
        if ($activeDir.Name -eq '_available' -or $activeDir.Name.StartsWith('.')) { continue }
        # A folder without SKILL.md holds no copy, e.g. one git rm left behind (#464).
        if (Test-Path (Join-Path (Join-Path $targetAvailable $activeDir.Name) 'SKILL.md') -PathType Leaf) {
            $staleSkills += $activeDir.Name
        }
    }
}

# ── Retro ignore check ─────────────────────────────────────────────────────
# The documenter creates .github/retros/auto/ on its own, at run time. The
# .gitignore that keeps its output out of the repository ships in the payload
# -- and `retros/` is [optional] in the manifest, so a project can end up with
# the directory and without the ignore. Measured in a consumer repo: generated
# retros were staged as if they were authored source. The directory existing
# is not evidence that the ignore came with it.
$retroIgnoreMissing = $false
$targetRetroAuto = Join-Path $TargetGitHub 'retros\auto'
if (Test-Path $targetRetroAuto) {
    $retroIgnoreMissing = -not (Test-Path (Join-Path $targetRetroAuto '.gitignore'))
}

# Summary
Write-Host ""
Write-Host "=== Summary ===" -ForegroundColor Cyan
Write-Host "  Created:   $($script:Stats.Created)"
Write-Host "  Updated:   $($script:Stats.Updated)"
Write-Host "  Unchanged: $($script:Stats.Unchanged)"
if ($script:Stats.Protected -gt 0) {
    Write-Host "  Protected: $($script:Stats.Protected) -- review these manually" -ForegroundColor Yellow
}
if ($script:Stats.Preserved -gt 0) {
    Write-Host "  Preserved: $($script:Stats.Preserved) -- project customizations kept" -ForegroundColor Magenta
}
if ($script:Stats.Deactivated -gt 0) {
    Write-Host "  Deactivated: $($script:Stats.Deactivated) -- skills moved to _available/, not deployed" -ForegroundColor DarkGray
}
if ($script:Stats.Activated -gt 0) {
    Write-Host "  Activated: $($script:Stats.Activated) -- library skills deployed to the active copy in skills/" -ForegroundColor DarkGray
}
if ($script:Stats.Merged -gt 0) {
    Write-Host "  Merged:    $($script:Stats.Merged) -- both sides changed, merged without overlap (backups kept)" -ForegroundColor Cyan
}
if ($script:Stats.Conflict -gt 0) {
    Write-Host "  Conflict:  $($script:Stats.Conflict) -- both sides changed, use agent to merge" -ForegroundColor Red
    Write-Host ""
    Write-Host "  To resolve conflicts: ask the agent to merge, then run -UpdateHashes (the MCP af_resolve_conflicts prompt automates this)." -ForegroundColor Yellow
}
if ($DryRun) {
    Write-Host ""
    Write-Host '  [DRY RUN -- no files were changed. Remove -DryRun to apply.]' -ForegroundColor Yellow
}
if ($staleSkills.Count -gt 0) {
    Write-Host ""
    Write-Host "  Duplicate activations ($($staleSkills.Count)): active in skills/ and still in skills/_available/" -ForegroundColor Yellow
    foreach ($s in $staleSkills | Sort-Object) {
        Write-Host "    - skills/_available/$s/  (stale copy -- remove it; skills/$s/ is the one kept current)" -ForegroundColor Yellow
    }
}

if ($retroIgnoreMissing) {
    Write-Host ""
    Write-Host "  .github/retros/auto/ exists but has no .gitignore -- generated retros will be committed as source." -ForegroundColor Yellow
    Write-Host "  -> Copy .github/retros/auto/.gitignore from the AF payload, or re-run deploy with retros/ enabled." -ForegroundColor Yellow
}

# ── Curated skills consistency ─────────────────────────────────────────────
# Curated state lives in three records (curated-assignments.json, the agent
# regions, .af-skills-curated/INDEX.md) and nothing used to compare them, so a
# lost assignment was silent (#257). Report the actual disagreement; say
# nothing when they agree. Advisory only -- never fails the deploy.
$curatedJsonPath = Join-Path $TargetGitHub 'skills\curated-assignments.json'
if (Test-Path $curatedJsonPath) {
    $curationProbe = Join-Path $SourceGitHub 'scripts\check-curation-consistency.py'
    $curationLines = @()
    $probeRan = $false
    if (Test-Path $curationProbe) {
        $pythonCmd = Get-Command python -ErrorAction SilentlyContinue
        if (-not $pythonCmd) { $pythonCmd = Get-Command python3 -ErrorAction SilentlyContinue }
        if ($pythonCmd) {
            try {
                $curationLines = @(& $pythonCmd.Source $curationProbe --project-dir $TargetDir --brief 2>&1 |
                    ForEach-Object { $_.ToString() })
                $probeRan = $true
            } catch { $probeRan = $false }
        }
    }

    if ($probeRan) {
        if ($curationLines.Count -gt 0) {
            Write-Host ""
            foreach ($line in $curationLines) { Write-Host $line -ForegroundColor Yellow }
        }
    } else {
        # No Python: fall back to the reminder, minus the claim that a deploy
        # resets assignments -- managed regions made that false.
        Write-Host ""
        Write-Host "  Curated skills detected; consistency was not checked (no Python interpreter)." -ForegroundColor Cyan
        Write-Host "  -> Run /af-curate-skills --reapply if agent skill sections look wrong." -ForegroundColor Cyan
    }
}

# ── Tier models vs Copilot's catalogue ────────────────────────────────────────
# VS Code only greys out an unknown model, which no agent sees (#421).
# Advisory only -- the catalogue is a snapshot and never fails the deploy.
$modelProbe = Join-Path $SourceGitHub 'scripts\check-model-tiers.py'
if (Test-Path $modelProbe) {
    $pythonCmd = Get-Command python -ErrorAction SilentlyContinue
    if (-not $pythonCmd) { $pythonCmd = Get-Command python3 -ErrorAction SilentlyContinue }
    Write-Host ""
    if ($pythonCmd) {
        $modelLines = @(& $pythonCmd.Source $modelProbe --source-env $SourceAFEnv --target-env $TargetAFEnv 2>&1 |
            ForEach-Object { $_.ToString() })
        $color = if ($LASTEXITCODE -eq 1) { 'Yellow' } else { 'Cyan' }
        foreach ($line in $modelLines) { Write-Host $line -ForegroundColor $color }
    } else {
        Write-Host "  NOTE    tier models not checked -- no Python interpreter" -ForegroundColor Cyan
    }
}

# ── Cost tracking source ───────────────────────────────────────────────────
# A workflow log records `cost: available: false` when VS Code's agent debug
# log is off, and that file is not one anybody opens unprompted. A deploy is
# the one moment an existing consumer is already reading framework output, and
# it is the only channel that reaches installs predating the setting -- the
# .vscode/settings.json that would carry the key is PRESERVE'd on update.
# Advisory only: never fatal, never gating (issue #228).
$costProbe = Join-Path $SourceGitHub 'scripts\check-cost-source.ps1'
if (Test-Path $costProbe) {
    $costLines = @()
    try { $costLines = @(& $costProbe -Brief 2>&1 | ForEach-Object { $_.ToString() }) } catch { $costLines = @() }
    if ($costLines.Count -gt 0) {
        $costColor = if (($costLines -join ' ') -match 'ADVISORY') { 'Yellow' } else { 'DarkGray' }
        Write-Host ""
        foreach ($costLine in $costLines) { Write-Host $costLine -ForegroundColor $costColor }
    }
}

# ── Test-log plugin ────────────────────────────────────────────────────────────
# pyproject.toml belongs to the project, so the deploy only says what is missing (#180).
$targetPyproject = Join-Path $TargetDir 'pyproject.toml'
if ((Test-Path $targetPyproject) -and -not (Select-String -Path $targetPyproject -Pattern 'af_test_log' -SimpleMatch -Quiet)) {
    Write-Host ""
    Write-Host "  NOTE    runTests / Test Explorer runs are not logged -- load the af_test_log plugin (#180):" -ForegroundColor Cyan
    Write-Host '          pyproject.toml [tool.pytest.ini_options]: pythonpath = [".github/scripts"], addopts = "-p af_test_log"' -ForegroundColor Cyan
}

# ── af-command registration (#445) ─────────────────────────────────────────────────────────
# Agents reference `af-command/...`, so the key decides; .code-workspace is JSONC, so text, not a parser.
$afCommandFiles = @(Join-Path $TargetDir '.vscode/mcp.json') +
    @(Get-ChildItem -Path $TargetDir, (Split-Path $TargetDir -Parent) -Filter '*.code-workspace' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
$afCommandFound = $false
foreach ($f in $afCommandFiles) {
    if ((Test-Path $f -PathType Leaf) -and ((Get-Content $f -Raw) -match '"af-command"\s*:\s*\{')) { $afCommandFound = $true; break }
}
if (-not $afCommandFound) {
    Write-Host ""
    Write-Host "  NOTE    af-command is not registered -- argument-bearing script runs have no route (#445, #60):" -ForegroundColor Cyan
    Write-Host '          add "af-command": {"type": "stdio", "command": "<venv>/Scripts/af-command-mcp.exe"} under' -ForegroundColor Cyan
    Write-Host '          servers in .vscode/mcp.json or settings.mcp.servers in your .code-workspace' -ForegroundColor Cyan
    Write-Host '          (a user-level registration is not visible from here)' -ForegroundColor Cyan
}

Write-Host ""
Write-Host "  NOTE    AF supports the VS Code Local harness only: in the Copilot harness its hooks and guards" -ForegroundColor Cyan
Write-Host "          are unverified (#443, #447). Pick Local in the chat's session target." -ForegroundColor Cyan

# Prune stale backups from previous deploy runs
Invoke-PruneOldBackups -RootDir $TargetDir -Days $resolvedBackupPruneDays -ActiveBackupDir $script:BackupDir

if ($DryRun) {
    $dryRunSummary = [ordered]@{
        mode = 'dry-run'
        created = $script:Stats.Created
        updated = $script:Stats.Updated
        unchanged = $script:Stats.Unchanged
        protected = $script:Stats.Protected
        preserved = $script:Stats.Preserved
        merged = $script:Stats.Merged
        conflict = $script:Stats.Conflict
        backup_prune_days = $resolvedBackupPruneDays
    }
    Write-Host ""
    Write-Host ("  DRYRUN_JSON {0}" -f (($dryRunSummary | ConvertTo-Json -Compress))) -ForegroundColor DarkGray
}

# Backup cleanup
if ($script:BackupDir -and (Test-Path $script:BackupDir)) {
    if ($script:Stats.Conflict -eq 0) {
        Remove-Item $script:BackupDir -Recurse -Force
        Write-Host ""
        Write-Host "  Backup cleaned up (no conflicts)." -ForegroundColor Green
    } else {
        Write-Host ""
        Write-Host "  Backup: $($script:BackupDir)  ($($script:BackupCount) files)" -ForegroundColor Yellow
        Write-Host "  Delete manually after resolving conflicts." -ForegroundColor Yellow
    }
}

Write-Host ""
exit 0
