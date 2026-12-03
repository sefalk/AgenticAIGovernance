# Agent-scoped Stop hook for the refactorer agent.
#
# REFACTOR PHASE GATES (HARD -- blocks refactorer if tests fail or new files created)
#
# Gate 1: All tests must still pass after refactoring.
# Gate 2: No new files created -- refactoring modifies existing files only.
#         Scoped to .py files under SRC_DIR/ and tests/ to avoid false positives
#         from pre-existing untracked files (notebooks, temp files, etc.).
# Gate 2b: Provenance markers on files this pass actually authored.
# Gate 3: Python quality (type hints, docstrings) on changed SRC_DIR/ files.
# Gate 4: Each new type:ignore / pyright:ignore / noqa is its own commit.
# Gate 5: ruff linting on changed files under SRC_DIR/ AND tests/.
#
# Frontmatter is retained for the selected-agent path. The native workspace
# dispatcher template is inactive until live role-policy acceptance (#586).

$ErrorActionPreference = 'SilentlyContinue'


# Root, config and interpreter come from this script's location, never from
# the cwd the agent happens to run in (issue #54). $mainRoot/$codeRoot keep
# their names so the rest of the hook is untouched.
. "$PSScriptRoot/_common.ps1"
$mainRoot = $AfMainRoot
$codeRoot = $AfCodeRoot

$SRC_DIR = Get-AfConfig -Key 'SRC_DIR' -Default 'src'
$BASE_BRANCH = Get-AfConfig -Key 'BASE_BRANCH' -Default ''

# Read stdin (hook input JSON -- required by protocol)
$stdinRaw = [Console]::In.ReadToEnd()

# Thirteen blocking sites below, none of which a forced retry can clear on its
# own. The guard runs before the first of them (issue #298).
Invoke-AfStopLoopGuard -StdinRaw $stdinRaw -Agent 'refactorer' `
    -Gates 'tests, behaviour preservation, provenance, python quality, ignore hygiene, linting'
Invoke-AfRepoGates -StdinRaw $stdinRaw -HookPath $PSCommandPath

# ---------- Gate 1: All tests must pass ----------
# A missing test runner disables THIS gate only. Gates 2-5 need neither pytest
# nor a tests/ directory, and exiting here used to take them down too (#12).
$testGateSkipped = $null
if ((Get-AfPytest -Root $codeRoot).Count -eq 0) {
    $testGateSkipped = 'no pytest in the code root .venv or on PATH'
} elseif (-not (Test-Path (Join-Path $codeRoot 'tests'))) {
    $testGateSkipped = 'no tests/ directory'
}

# ---------- Test Log Freshness Check ----------
# Accept last run if ALL tests passed AND no code changed since (committed or uncommitted).
# No time limit — change detection is the criterion, not elapsed time.
#
# `partial` must be explicitly false, not merely absent. A narrowed run used to
# be filed under the scope key it was narrowed from, so a handful of green
# tests could close this gate on behalf of the whole suite (#303). Logs written
# before that fix carry no `partial` field at all, and those are precisely the
# entries that cannot be trusted -- so a missing field falls through to the
# block below, which asks for one fresh run and never reports a false green.
$testLogPath = Join-Path $mainRoot '.github/test-log.json'
$fromLog = $false
$allEntry = $null
if (-not $testGateSkipped -and (Test-Path $testLogPath)) {
    try {
        $log = Get-Content $testLogPath -Raw | ConvertFrom-Json
        $allEntry = $null
        if ($log.PSObject.Properties.Name -contains 'all') { $allEntry = $log.all }
        if ($allEntry -and $allEntry.exit_code -eq 0 -and $allEntry.total -gt 0 -and $allEntry.last_run -and $allEntry.partial -eq $false) {
            $since = if ($allEntry.started) { $allEntry.started } else { $allEntry.last_run }
            $fromLog = Test-AfRunCurrent -Since $since -CodeRoot $codeRoot -Paths @("$SRC_DIR/", 'tests/')
        }
    } catch {}
}

if ($testGateSkipped -or $fromLog) {
    $exitCode = 0
} else {
    # The hook never runs the suite (#497); the refactorer runs it, once, last.
    $reason = if ($allEntry -and $null -ne $allEntry.exit_code -and $allEntry.exit_code -ne 0 -and $allEntry.partial -eq $false) {
        "Refactor phase violation: the last full-suite run in .github/test-log.json failed (exit $($allEntry.exit_code)). All tests must remain green. Fix it, run the task 'tests: all' once more, then stop again."
    } else {
        "Refactor gate: no current full-suite pass in .github/test-log.json (missing, partial, or older than your last change). Run the task 'tests: all' once as your last step, then stop again. This hook never runs the suite itself (#497)."
    }
    @{ hookSpecificOutput = @{ hookEventName = 'Stop'; decision = 'block'; reason = $reason } } | ConvertTo-Json -Compress -Depth 3
    exit 0
}

if ($exitCode -ne 0 -and $exitCode -ne 5) {
    $summary = ($result | Where-Object { $_ -notmatch '^===' } | Select-Object -Last 3 | Out-String).Trim()
    $output = @{
        hookSpecificOutput = @{
            hookEventName = "Stop"
            decision = "block"
            reason = "Refactor phase violation: tests are failing after refactoring. All tests must remain green. Summary: $summary"
        }
    } | ConvertTo-Json -Compress -Depth 3
    Write-Output $output
    exit 0
}

# ---------- Gate 2: No new .py files under SRC_DIR/ or tests/ ----------

$newFiles = @()

# Check src/ for untracked .py files
$statusSrc = & git -C $codeRoot status --porcelain "$SRC_DIR/" 2>$null |
    Where-Object { $_ -match '^\?\? ' } |
    ForEach-Object { ($_ -replace '^.. ', '').Trim('"') } |
    Where-Object { $_ -match '\.py$' }
if ($statusSrc) { $newFiles += $statusSrc }

# Check tests/ for untracked .py files
$statusTests = & git -C $codeRoot status --porcelain "tests/" 2>$null |
    Where-Object { $_ -match '^\?\? ' } |
    ForEach-Object { ($_ -replace '^.. ', '').Trim('"') } |
    Where-Object { $_ -match '\.py$' }
if ($statusTests) { $newFiles += $statusTests }

if ($newFiles.Count -gt 0) {
    $list = $newFiles -join ', '
    $output = @{
        hookSpecificOutput = @{
            hookEventName = "Stop"
            decision = "block"
            reason = "Refactor phase violation: new files were created. Refactoring must only modify existing files. New files: $list"
        }
    } | ConvertTo-Json -Compress -Depth 3
    Write-Output $output
    exit 0
}

# ---------- Changed-file sets for Gates 3 and 5 ----------
# Two distinct scopes on purpose:
#   $changedSrcPy  -- production source only. Gate 3 enforces type hints and
#                     NumPy docstrings, which do not apply to test functions.
#   $changedLintPy -- source AND tests. Lint violations in tests/ are real
#                     violations; scoping Gate 5 to SRC_DIR/ let them through.
$changedSrcPy = @()
$changedLintPy = @()
try {
    $changedSrcPy = @(git -C $codeRoot diff --name-only --cached --diff-filter=AM -- "$SRC_DIR/" 2>$null |
        Where-Object { $_ -match '\.py$' })
    if ($changedSrcPy.Count -eq 0) {
        $changedSrcPy = @(git -C $codeRoot diff --name-only HEAD --diff-filter=AM -- "$SRC_DIR/" 2>$null |
            Where-Object { $_ -match '\.py$' })
    }

    $changedLintPy = @(git -C $codeRoot diff --name-only --cached --diff-filter=AM -- "$SRC_DIR/" 'tests/' 2>$null |
        Where-Object { $_ -match '\.py$' })
    if ($changedLintPy.Count -eq 0) {
        $changedLintPy = @(git -C $codeRoot diff --name-only HEAD --diff-filter=AM -- "$SRC_DIR/" 'tests/' 2>$null |
            Where-Object { $_ -match '\.py$' })
    }
} catch {}

# `git diff` is global to the checkout, so a producer running alongside this one
# puts its in-flight edits in these scopes. The gate then demands work on a file
# this agent was told not to touch, and the provenance gate stamps a marker
# naming the wrong author (issue #101).
#
# Applied to the authorship and quality scopes ONLY. A lint violation is real
# whoever produced it, so subtracting from the lint scope would be a genuine
# bypass rather than a correction -- the same boundary #86 drew for
# `--list-authored`. The peer's own Stop hook lints the peer's files.
$peerEdits = @(Get-AfPeerEdits -StdinRaw $stdinRaw -Agent 'refactorer' -CodeRoot $codeRoot -MainRoot $mainRoot)
if ($peerEdits.Count -gt 0) {
    $changedSrcPy = @($changedSrcPy | Where-Object { $peerEdits -notcontains $_ })
}

# Files committed in an EARLIER phase of this workflow appear in neither diff
# above -- the coordinator commits the test files at the end of the Red phase,
# so they were invisible here and shipped unlinted (issue #13). The unit of
# accountability is the branch delta: what the merge will add.
$inheritedLintPy = @()
$mergeBase = $null
foreach ($ref in @($BASE_BRANCH, "origin/$BASE_BRANCH")) {
    if (-not $BASE_BRANCH) { break }
    $mergeBase = @(git -C $codeRoot merge-base HEAD $ref 2>$null)[0]
    if ($mergeBase) { break }
}
if ($mergeBase) {
    $branchDelta = git -C $codeRoot diff --name-only --diff-filter=AM "$mergeBase..HEAD" -- "$SRC_DIR/" 'tests/' 2>$null
    $inheritedLintPy = @($branchDelta | Where-Object {
        $_ -and ($_ -match '\.py$') -and ($changedLintPy -notcontains $_) -and
        (Test-Path (Join-Path $codeRoot $_))
    })
}

# The quality gate reports per changed function, not per changed file (issue
# #45). It reuses the base resolved above rather than deriving its own, so the
# framework keeps one base-branch resolver.
$diffBaseArgs = @()
if ($mergeBase) { $diffBaseArgs = @('--diff-base', $mergeBase) }

# Resolve Python once -- Gate 3 and Gate 5 both need it. Gate 5 must still run
# when only tests/ changed, so this cannot live inside the Gate 3 branch.
# The project venv, found where the runners find it (#579).
$pythonExe = Get-AfProjectPython $codeRoot
if (-not $pythonExe) {
    $pythonExe = if ($AfPython) { $AfPython } else { $null }
}

# ---------- Gate 2b: Provenance markers on authored files ----------
# refactorer.agent.md carries a HARD provenance gate whose only stated
# verification was the refactorer's own scan -- so a pass could report
# "Marked as copilot:modified in both files" with no marker in either
# (issue #175). A self-scan is the claim restated, not a check.
# The authorship filter is mirrored from implementer-stop and matters more
# here: this is the agent that runs `ruff format`, and a marker may only be
# demanded of files it actually wrote in (issue #86).
$authoredPy = @($changedLintPy | Where-Object { $_ })
if ($mergeBase -and $pythonExe -and $authoredPy.Count -gt 0) {
    $authorshipScript = Join-Path $mainRoot '.github/scripts/check-python-quality.py'
    if (Test-Path $authorshipScript) {
        Push-Location $codeRoot
        $authoredOut = & $pythonExe $authorshipScript @diffBaseArgs --list-authored --files @($authoredPy) 2>$null
        $authoredExit = $LASTEXITCODE
        Pop-Location
        if ($authoredExit -eq 0) {
            $authoredPy = @($authoredOut | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() })
        }
    }
}

$missingMarkers = @()
foreach ($f in $authoredPy) {
    if ($f -and (Test-Path (Join-Path $codeRoot $f))) {
        if (-not (Test-AfProvenanceMarker -Path (Join-Path $codeRoot $f))) {
            $missingMarkers += $f
        }
    }
}

if ($missingMarkers.Count -gt 0) {
    $fileList = $missingMarkers -join ', '
    $output = @{
        hookSpecificOutput = @{
            hookEventName = "Stop"
            decision = "block"
            reason = "Provenance gate: these refactored .py files carry no copilot:generated or copilot:modified marker anywhere: $fileList. Add a marker in the position instructions/provenance.instructions.md prescribes before completing."
        }
    } | ConvertTo-Json -Compress -Depth 3
    Write-Output $output
    exit 0
}

# ---------- Gate 3: Python quality on changed source files ----------

if ($changedSrcPy.Count -gt 0) {
    $qualityScript = Join-Path $mainRoot '.github/scripts/check-python-quality.py'
    if (-not (Test-Path $qualityScript)) {
        $output = @{
            hookSpecificOutput = @{
                hookEventName = "Stop"
                decision = "block"
                reason = "Refactor phase violation: python quality script missing (.github/scripts/check-python-quality.py)."
            }
        } | ConvertTo-Json -Compress -Depth 3
        Write-Output $output
        exit 0
    }

    if (-not $pythonExe) {
        $output = @{
            hookSpecificOutput = @{
                hookEventName = "Stop"
                decision = "block"
                reason = "Refactor phase violation: no Python executable found to run quality gate checks."
            }
        } | ConvertTo-Json -Compress -Depth 3
        Write-Output $output
        exit 0
    }

    Push-Location $codeRoot
    $qualityResult = & $pythonExe $qualityScript @diffBaseArgs --files @($changedSrcPy) 2>&1
    $qualityExit = $LASTEXITCODE
    Pop-Location
    if ($qualityExit -ne 0) {
        $summary = ($qualityResult | Select-Object -First 10 | Out-String).Trim()
        $output = @{
            hookSpecificOutput = @{
                hookEventName = "Stop"
                decision = "block"
                reason = "Refactor phase violation: python quality gate failed (type hints/docstrings/ignore hygiene). Summary: $summary"
            }
        } | ConvertTo-Json -Compress -Depth 3
        Write-Output $output
        exit 0
    }
}

# ---------- Gate 3b: Ignore hygiene on the rest of the lint set ----------
# #13 makes `# noqa: RULE  # reason` the sanctioned way to acknowledge an
# inherited violation, and those live in tests/ -- where Gate 3 never looked.
# Hygiene applies everywhere a suppression can ship; type hints and docstrings
# stay source-only.
$hygienePy = @(@($changedLintPy) + @($inheritedLintPy) |
    Where-Object { $changedSrcPy -notcontains $_ } | Select-Object -Unique)

if ($hygienePy.Count -gt 0) {
    $qualityScript = Join-Path $mainRoot '.github/scripts/check-python-quality.py'
    if (-not (Test-Path $qualityScript) -or -not $pythonExe) {
        $output = @{
            hookSpecificOutput = @{
                hookEventName = "Stop"
                decision = "block"
                reason = "Ignore hygiene gate unavailable: check-python-quality.py or a Python executable is missing."
            }
        } | ConvertTo-Json -Compress -Depth 3
        Write-Output $output
        exit 0
    }

    Push-Location $codeRoot
    $hygieneResult = & $pythonExe $qualityScript @diffBaseArgs --checks ignore-hygiene --files @($hygienePy) 2>&1
    $hygieneExit = $LASTEXITCODE
    Pop-Location
    if ($hygieneExit -ne 0) {
        $summary = ($hygieneResult | Select-Object -First 10 | Out-String).Trim()
        $output = @{
            hookSpecificOutput = @{
                hookEventName = "Stop"
                decision = "block"
                reason = "Refactor phase violation: ignore hygiene gate failed -- every suppression must be explicit and justified. Findings: $summary"
            }
        } | ConvertTo-Json -Compress -Depth 3
        Write-Output $output
        exit 0
    }
}

# ---------- Gate 4: Atomic ignore commit check ----------
$diffLines = @()
try {
    $diffLines = git diff --cached -- '*.py' 2>$null
    if (-not $diffLines) { $diffLines = git diff HEAD -- '*.py' 2>$null }
} catch {}
$ignorePattern = '#\s*(type:\s*ignore|pyright:\s*ignore|noqa)'
$newIgnoreLines = @($diffLines | Where-Object { $_ -match '^\+[^+]' -and $_ -match $ignorePattern })
$otherAddedLines = @($diffLines | Where-Object { $_ -match '^\+[^+]' -and $_ -notmatch $ignorePattern -and $_ -match '\S' })
if ($newIgnoreLines.Count -gt 1) {
    $output = @{
        hookSpecificOutput = @{
            hookEventName = "Stop"
            decision = "block"
            reason = "Refactor phase violation: $($newIgnoreLines.Count) new ignore statements in one commit. Each must be its own standalone atomic commit. Format: '[agent:name] justify ignore: file:line RULE -- reason'"
        }
    } | ConvertTo-Json -Compress -Depth 3
    Write-Output $output
    exit 0
} elseif ($newIgnoreLines.Count -eq 1 -and $otherAddedLines.Count -gt 0) {
    $output = @{
        hookSpecificOutput = @{
            hookEventName = "Stop"
            decision = "block"
            reason = "Refactor phase violation: new ignore statement mixed with $($otherAddedLines.Count) other code changes. Commit code changes first, then add the ignore in its own standalone commit. Format: '[agent:name] justify ignore: file:line RULE -- reason'"
        }
    } | ConvertTo-Json -Compress -Depth 3
    Write-Output $output
    exit 0
}

# ---------- Gate 5: Python linting on changed source AND test files ----------
$lintStatus = 'no python changes'
if ($changedLintPy.Count -gt 0 -or $inheritedLintPy.Count -gt 0) {
    $lintStatus = 'skipped (script/python not available)'
    # Resolve against $mainRoot (where .github/ is deployed), not the cwd the
    # hook happens to inherit -- Get-Location made this gate skip silently.
    $lintScript = Join-Path $mainRoot '.github/scripts/check-python-linting.py'
    if ((Test-Path $lintScript) -and $pythonExe) {
        # cwd must be the code root: check-python-linting.py resolves ruff from
        # ./.venv and walks up from cwd to find .github/af-env.conf.
        Push-Location $codeRoot
        $lintResult = $null
        $lintExit = 0
        if ($changedLintPy.Count -gt 0) {
            $lintResult = & $pythonExe $lintScript --files @($changedLintPy) 2>&1
            $lintExit = $LASTEXITCODE
        }
        # Inherited files are checked separately so the block message can say
        # whose debt this is and which moves are legal.
        $inheritedResult = $null
        $inheritedExit = 0
        if ($lintExit -eq 0 -and $inheritedLintPy.Count -gt 0) {
            $inheritedResult = & $pythonExe $lintScript --files @($inheritedLintPy) 2>&1
            $inheritedExit = $LASTEXITCODE
        }
        Pop-Location
        if ($lintExit -eq 2) {
            $lintSummary = ($lintResult | Select-Object -First 15 | Out-String).Trim()
            $output = @{
                hookSpecificOutput = @{
                    hookEventName = "Stop"
                    decision = "block"
                    reason = "Refactor phase violation: linting gate failed. Fix with: ruff check --fix <files>. Violations: $lintSummary"
                }
            } | ConvertTo-Json -Compress -Depth 3
            Write-Output $output
            exit 0
        } elseif ($lintExit -eq 1 -or $inheritedExit -eq 1) {
            $output = @{
                hookSpecificOutput = @{
                    hookEventName = "Stop"
                    decision = "block"
                    reason = "Refactor phase blocked: linting gate unavailable because ruff is not installed. Install dev dependencies or run: pip install ruff"
                }
            } | ConvertTo-Json -Compress -Depth 3
            Write-Output $output
            exit 0
        } elseif ($inheritedExit -eq 2) {
            $inheritedSummary = ($inheritedResult | Select-Object -First 15 | Out-String).Trim()
            $output = @{
                hookSpecificOutput = @{
                    hookEventName = "Stop"
                    decision = "block"
                    reason = "Refactor phase violation: linting gate failed on files this branch committed in an EARLIER phase (branch delta vs $BASE_BRANCH). You did not author them in this step, but they ship on merge. Two legal moves: fix them (usually ruff check --fix <files>), or acknowledge each one with '# noqa: RULE  # reason' in its own standalone commit ([agent:name] justify ignore: file:line RULE -- reason). Do not leave them unrecorded. Violations: $inheritedSummary"
                }
            } | ConvertTo-Json -Compress -Depth 3
            Write-Output $output
            exit 0
        } else {
            $lintStatus = if ($inheritedLintPy.Count -gt 0) {
                "clean (incl. $($inheritedLintPy.Count) inherited from earlier phases)"
            } else { 'clean' }
        }
    }
}

# All gates passed
$output = @{
    systemMessage = if ($testGateSkipped) {
        "refactorer:Stop -- test gate NOT RUN ($testGateSkipped); other gates PASS: no new files created, python quality verified, linting: $lintStatus"
    } else {
        "refactorer:Stop -- all gates PASS: tests $(if ($fromLog) {'accepted from log'} else {'green'}), no new files created, python quality verified, linting: $lintStatus"
    }
} | ConvertTo-Json -Compress
Write-Output $output
exit 0
