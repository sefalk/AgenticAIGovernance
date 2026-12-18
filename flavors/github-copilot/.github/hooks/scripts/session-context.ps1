# SessionStart hook: Produces git and environment context for the agent session.
# Input:  JSON via stdin (common fields + source)
# Output: JSON with additionalContext
#
# Context includes the current branch, last commit, and Python version.
# Copilot hook verification status is tracked in #528.

$ErrorActionPreference = 'SilentlyContinue'

# Root and interpreter come from this script's location, never from the cwd
# the agent happens to run in (issue #54).
. "$PSScriptRoot/_common.ps1"

# The session id keys the foreign-work baseline (#120).
$stdinRaw = ''
try { $stdinRaw = [Console]::In.ReadToEnd() } catch {}
$sessionId = ''
try { $sessionId = [string]($stdinRaw | ConvertFrom-Json).session_id } catch {}

# Gather context
$branch  = (git rev-parse --abbrev-ref HEAD 2>$null)
if (-not $branch) { $branch = 'unknown' }

$commit  = (git log -1 --format='%h %s' 2>$null)
if (-not $commit) { $commit = 'unknown' }

$pyVer   = if ($AfPython) { & $AfPython --version 2>&1 } else { 'unknown' }
if (-not $pyVer) { $pyVer = 'unknown' }

$repoRoot = $AfCodeRoot
$project  = if ($repoRoot) { Split-Path $repoRoot -Leaf } else { 'unknown' }

# Test log summary
$testLogSummary = ''
$testLogPath = Join-Path $AfMainRoot '.github/test-log.json'
if ($testLogPath -and (Test-Path $testLogPath -ErrorAction SilentlyContinue)) {
    try {
        $log = Get-Content $testLogPath -Raw | ConvertFrom-Json
        $parts = @()
        foreach ($scope in @('domain', 'adapters', 'properties', 'contracts', 'all')) {
            if ($log.PSObject.Properties.Name -contains $scope) {
                $s = $log.$scope
                $age = ''
                try {
                    $elapsed = (Get-Date) - [DateTime]::Parse($s.last_run)
                    if ($elapsed.TotalMinutes -lt 60) {
                        $age = "$([int]$elapsed.TotalMinutes)m ago"
                    } else {
                        $age = "$([int]$elapsed.TotalHours)h ago"
                    }
                } catch { $age = '?' }
                $status = if ($s.exit_code -eq 0) { 'PASS' } else { 'FAIL' }
                $parts += "$scope=$($s.passed)/$($s.total)($status,$age)"
            }
        }
        if ($parts.Count -gt 0) {
            $testLogSummary = " | Tests: $($parts -join ', ')"
        }
    } catch {}
}

# Without an interpreter most gates degrade quietly, per call; say which, once (#342).
# Derived from the hooks themselves, so a new Python-backed hook is named without a list to maintain.
$pythonNotice = ''
if (-not $AfPython) {
    $common = Get-Content (Join-Path $PSScriptRoot '_common.ps1') -Raw
    $helpers = @([regex]::Matches($common, '(?ms)^function\s+([\w-]+)\s*\{(.*?)^\}') |
        Where-Object { $_.Groups[2].Value -cmatch 'AfPython' } | ForEach-Object { $_.Groups[1].Value })
    $degraded = @(Get-ChildItem $PSScriptRoot -Filter '*.ps1' |
        Where-Object { $_.Name -notlike '_*' -and $_.BaseName -ne 'session-context' } |
        Where-Object {
            $body = Get-Content $_.FullName -Raw
            ($body -cmatch 'AfPython') -or @($helpers | Where-Object { $body -match [regex]::Escape($_) }).Count -gt 0
        } | ForEach-Object { $_.BaseName })
    $offList = if ($degraded) { $degraded -join ', ' } else { 'none' }
    $pythonNotice = " | AF WARNING: no working Python interpreter (tried AF_PYTHON_OVERRIDE, python3, python, py). " +
        "Running without their Python-backed check: $offList. Install Python 3 or set AF_PYTHON_OVERRIDE (#342)."
}

# Paths dirty now were authored by no agent of this session; block-dangerous asks before discarding them (#120).
$foreignNotice = ''
$fgCore = Join-Path $PSScriptRoot '_foreign_guard.py'
if ($AfPython -and $AfCodeRoot -and (Test-Path $fgCore)) {
    $env:AF_FG_SESSION = $sessionId
    $fg = (& $AfPython $fgCore record $AfCodeRoot 2>$null | Out-String).Trim()
    if ($fg) { $foreignNotice = " | $fg" }
}

# One disposable directory per session, with retention and trash purge (#560).
$scratchNotice = ''
$sgCore = Join-Path $PSScriptRoot 'af-scratch.py'
if ($AfPython -and $sessionId -and (Test-Path $sgCore)) {
    $env:AF_SCRATCH_SESSION = $sessionId
    $env:AF_CONF_RESOLVED = if ($AfConfFound) { $AfConfPath } else { '' }
    $sg = (& $AfPython $sgCore init 2>$null | Out-String).Trim()
    if ($sg) { $scratchNotice = " | $sg" }
}

# Build context string
$context = "Project: $project | Branch: $branch | Last commit: $commit | $pyVer$testLogSummary$pythonNotice$foreignNotice$scratchNotice | AF: Copilot migration in progress; hook verification status is tracked in #528"

# Return both context forms; hook verification status is tracked in #528.
@{
    additionalContext  = $context
    hookSpecificOutput = @{
        hookEventName     = 'SessionStart'
        additionalContext = $context
    }
} | ConvertTo-Json -Depth 3 -Compress
