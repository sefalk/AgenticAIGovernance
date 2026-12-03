# Agent-scoped Stop hook for the implementer agent.
#
# GREEN PHASE GATE (HARD -- blocks implementer from completing if tests fail)
#
# Runs the test suite and blocks the implementer subagent if any test fails.
# This converts the Green phase from a self-asserted claim into a
# machine-verified precondition.
#
# Further hard gates: provenance markers, python quality (SRC_DIR/), atomic
# ignore commits, and ruff linting (SRC_DIR/ AND tests/). Linting is mirrored
# here from refactorer-stop because the Refactor step is optional.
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

# Linting scope is wider than the quality scope: type hints and NumPy
# docstrings do not apply to test functions, but ruff violations in tests/ are
# real violations.
function Test-LintPath {
    param([string]$Path)
    if (-not $Path -or $Path -notmatch '\.py$') { return $false }
    return ($Path -like "$SRC_DIR/*") -or ($Path -like 'tests/*')
}

# Read stdin (hook input JSON -- required by protocol). Kept rather than
# discarded: `session_id` and `transcript_path` locate this session's subagent
# logs, which is how the gate below tells its own edits from a peer's (#101).
$stdinRaw = [Console]::In.ReadToEnd()

# Every gate below is a blocking one, so all of them sit behind the loop guard:
# this hook has twelve blocking sites and a second invocation would reach the
# same verdict on the same unchanged tree (issue #298).
Invoke-AfStopLoopGuard -StdinRaw $stdinRaw -Agent 'implementer' `
    -Gates 'tests, provenance, python quality, ignore hygiene, linting'
Invoke-AfRepoGates -StdinRaw $stdinRaw -HookPath $PSCommandPath

# A missing test runner disables the TEST gate only. Provenance, quality,
# linting and ignore hygiene need neither pytest nor a tests/ directory, and
# exiting here used to take them down with it (issue #12).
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

if ($testGateSkipped) {
    $exitCode = 0
    $result = "Tests: gate skipped ($testGateSkipped)"
} elseif ($fromLog) {
    $exitCode = 0
    $result = "Tests: accepted from test log ($($allEntry.passed)/$($allEntry.total) passed, no code changes since)"
} else {
    # The hook never runs the suite: MP's took 114 min here and was discarded as
    # a timed-out non-blocking error (#497). The producer runs it, once, last.
    $reason = if ($allEntry -and $null -ne $allEntry.exit_code -and $allEntry.exit_code -ne 0 -and $allEntry.partial -eq $false) {
        "Green phase violation: the last full-suite run in .github/test-log.json failed (exit $($allEntry.exit_code)). Fix it, run the task 'tests: all' once more, then stop again."
    } else {
        "Green gate: no current full-suite pass in .github/test-log.json (missing, partial, or older than your last change). Run the task 'tests: all' once as your last step, then stop again. This hook never runs the suite itself (#497)."
    }
    @{ hookSpecificOutput = @{ hookEventName = 'Stop'; decision = 'block'; reason = $reason } } | ConvertTo-Json -Compress -Depth 3
    exit 0
}

if ($exitCode -eq 0 -or $exitCode -eq 5) {
    # Tests pass -- now check provenance markers on changed .py files
    $changedPy = @()
    try {
        $changedPy = git -C $codeRoot diff --name-only --cached --diff-filter=AM -- '*.py' 2>$null
        if (-not $changedPy) {
            $changedPy = git -C $codeRoot diff --name-only HEAD --diff-filter=AM -- '*.py' 2>$null
        }
    } catch {}

    # `git diff` is global to the checkout, so a producer running alongside this
    # one puts its in-flight edits in this scope. The gate then demands work on
    # a file this agent was told not to touch, and the provenance gate stamps a
    # marker naming the wrong author (issue #101).
    #
    # Applied to the authorship and quality scopes ONLY. A lint violation is
    # real whoever produced it, so subtracting from the lint scope would be a
    # genuine bypass rather than a correction -- the same boundary #86 drew for
    # `--list-authored`. The peer's own Stop hook lints the peer's files.
    $peerEdits = @(Get-AfPeerEdits -StdinRaw $stdinRaw -Agent 'implementer' -CodeRoot $codeRoot -MainRoot $mainRoot)

    # The unit of accountability is the branch delta: what the merge will add.
    # Resolved here rather than at each gate so provenance, quality and hygiene
    # all speak about the same base.
    $mergeBase = $null
    foreach ($ref in @($BASE_BRANCH, "origin/$BASE_BRANCH")) {
        if (-not $BASE_BRANCH) { break }
        $mergeBase = @(git -C $codeRoot merge-base HEAD $ref 2>$null)[0]
        if ($mergeBase) { break }
    }
    $diffBaseArgs = @()
    if ($mergeBase) { $diffBaseArgs = @('--diff-base', $mergeBase) }

    # Resolve Python once -- the authorship filter and both gates need it.
    # The project venv, found where the runners find it (#579): the quality
    # gate needs that venv's ruff and radon, which AfPython lacks.
    $pythonExe = Get-AfProjectPython $codeRoot
    if (-not $pythonExe) {
        $pythonExe = if ($AfPython) { $AfPython } else { $null }
    }
    $qualityScript = Join-Path $mainRoot '.github/scripts/check-python-quality.py'

    # A provenance marker is a claim of authorship, so it may only be demanded
    # of files the agent authored. `ruff format` rewrites every line of a file
    # without writing a word of it, and a diff cannot tell the two apart
    # (issue #86). If the query cannot run, keep the whole diff: an
    # unanswerable question must not silence the gate.
    $authoredPy = @($changedPy | Where-Object { $_ -and ($peerEdits -notcontains $_) })
    if ($mergeBase -and $pythonExe -and (Test-Path $qualityScript) -and $authoredPy.Count -gt 0) {
        Push-Location $codeRoot
        $authoredOut = & $pythonExe $qualityScript @diffBaseArgs --list-authored --files @($authoredPy) 2>$null
        $authoredExit = $LASTEXITCODE
        Pop-Location
        if ($authoredExit -eq 0) {
            $authoredPy = @($authoredOut | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() })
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
                reason = "Provenance gate: these changed .py files carry no copilot:generated or copilot:modified marker anywhere: $fileList. Add a marker in the position instructions/provenance.instructions.md prescribes before completing."
            }
        } | ConvertTo-Json -Compress -Depth 3
        Write-Output $output
        exit 0
    }

    # Python quality hard gate (only when changed files are under SRC_DIR)
    $changedSrcPy = @($changedPy | Where-Object {
        $_ -and ($_ -match '\.py$') -and ($peerEdits -notcontains $_) -and
        (($_ -like "$SRC_DIR/*") -or ($_ -like "$SRC_DIR\\*"))
    })

    # Linting scope is wider than the quality scope: type hints and NumPy
    # docstrings do not apply to test functions, but ruff violations in tests/
    # are real violations.
    $changedLintPy = @($changedPy | Where-Object { Test-LintPath $_ })

    # Files committed in an EARLIER phase of this workflow appear in neither
    # diff above -- the coordinator commits the test files at the end of the Red
    # phase, so they were invisible here and shipped unlinted (issue #13).
    $inheritedLintPy = @()
    if ($mergeBase) {
        $branchDelta = git -C $codeRoot diff --name-only --diff-filter=AM "$mergeBase..HEAD" -- '*.py' 2>$null
        $inheritedLintPy = @($branchDelta | Where-Object {
            (Test-LintPath $_) -and ($changedLintPy -notcontains $_) -and
            (Test-Path (Join-Path $codeRoot $_))
        })
    }


    if ($changedSrcPy.Count -gt 0) {
        $qualityScript = Join-Path $mainRoot '.github/scripts/check-python-quality.py'
        if (-not (Test-Path $qualityScript)) {
            $output = @{
                hookSpecificOutput = @{
                    hookEventName = "Stop"
                    decision = "block"
                    reason = "Python quality gate: .github/scripts/check-python-quality.py not found. Cannot verify type hints/docstrings/ignore hygiene."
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
                    reason = "Python quality gate: no Python executable found to run check-python-quality.py"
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
                    reason = "Python quality gate failed (type hints/docstrings/ignore hygiene). Summary: $summary"
                }
            } | ConvertTo-Json -Compress -Depth 3
            Write-Output $output
            exit 0
        }
    }

    # ---------- Ignore hygiene on the rest of the lint set ----------
    # #13 makes `# noqa: RULE  # reason` the sanctioned way to acknowledge an
    # inherited violation, and those live in tests/ -- where the quality gate
    # above never looked. Hygiene applies everywhere a suppression can ship;
    # type hints and docstrings stay source-only.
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
                    reason = "Green phase violation: ignore hygiene gate failed -- every suppression must be explicit and justified. Findings: $summary"
                }
            } | ConvertTo-Json -Compress -Depth 3
            Write-Output $output
            exit 0
        }
    }

    # ---------- Linting hard gate (source AND tests) ----------
    # Mirrors refactorer-stop Gate 5. The Refactor step is optional, so binding
    # linting to it alone meant "no refactorer => no lint at all" (issue #6).
    $lintStatus = 'no python changes'
    if ($changedLintPy.Count -gt 0 -or $inheritedLintPy.Count -gt 0) {
        $lintStatus = 'skipped (script/python not available)'
        $lintScript = Join-Path $mainRoot '.github/scripts/check-python-linting.py'
        if ((Test-Path $lintScript) -and $pythonExe) {
            # cwd must be the code root: check-python-linting.py resolves ruff
            # from ./.venv and walks up from cwd to find .github/af-env.conf.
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
                        reason = "Green phase violation: linting gate failed. Fix with: ruff check --fix <files>. Violations: $lintSummary"
                    }
                } | ConvertTo-Json -Compress -Depth 3
                Write-Output $output
                exit 0
            } elseif ($lintExit -eq 1 -or $inheritedExit -eq 1) {
                $output = @{
                    hookSpecificOutput = @{
                        hookEventName = "Stop"
                        decision = "block"
                        reason = "Green phase blocked: linting gate unavailable because ruff is not installed. Install dev dependencies or run: pip install ruff"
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
                        reason = "Green phase violation: linting gate failed on files this branch committed in an EARLIER phase (branch delta vs $BASE_BRANCH). You did not author them in this step, but they ship on merge. Two legal moves: fix them (usually ruff check --fix <files>), or acknowledge each one with '# noqa: RULE  # reason' in its own standalone commit ([agent:name] justify ignore: file:line RULE -- reason). Do not leave them unrecorded. Violations: $inheritedSummary"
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

    # ---------- Atomic ignore commit check ----------
    # Each new type: ignore / pyright: ignore / noqa must be its own standalone commit.
    $diffLines = @()
    try {
        $diffLines = git -C $codeRoot diff --cached -- '*.py' 2>$null
        if (-not $diffLines) { $diffLines = git -C $codeRoot diff HEAD -- '*.py' 2>$null }
    } catch {}
    $ignorePattern = '#\s*(type:\s*ignore|pyright:\s*ignore|noqa)'
    $newIgnoreLines = @($diffLines | Where-Object { $_ -match '^\+[^+]' -and $_ -match $ignorePattern })
    $otherAddedLines = @($diffLines | Where-Object { $_ -match '^\+[^+]' -and $_ -notmatch $ignorePattern -and $_ -match '\S' })
    if ($newIgnoreLines.Count -gt 1) {
        $output = @{
            hookSpecificOutput = @{
                hookEventName = "Stop"
                decision = "block"
                reason = "Atomic ignore commit violation: $($newIgnoreLines.Count) new ignore statements in one commit. Each must be its own standalone atomic commit. Format: '[agent:name] justify ignore: file:line RULE -- reason'"
            }
        } | ConvertTo-Json -Compress -Depth 3
        Write-Output $output
        exit 0
    } elseif ($newIgnoreLines.Count -eq 1 -and $otherAddedLines.Count -gt 0) {
        $output = @{
            hookSpecificOutput = @{
                hookEventName = "Stop"
                decision = "block"
                reason = "Atomic ignore commit violation: new ignore statement mixed with $($otherAddedLines.Count) other code changes. Commit code changes first, then add the ignore in its own standalone commit. Format: '[agent:name] justify ignore: file:line RULE -- reason'"
            }
        } | ConvertTo-Json -Compress -Depth 3
        Write-Output $output
        exit 0
    }

    # All gates pass
    $testsStatus = if ($testGateSkipped) { "gate skipped ($testGateSkipped)" }
                   elseif ($fromLog) { 'accepted from log' }
                   else { 'all pass' }
    # Issue #123 direction 5: an implementer modified seven files and "returned
    # nothing at all", and every gate still passed -- because no gate read the
    # return. This one does.
    #
    # It warns instead of blocking, on purpose -- but the reason has changed.
    # It used to be that `unavailable` conflated "the agent said nothing" with
    # "the reader could not run", so blocking risked a missing python shutting
    # down every implementer. #175 split that conflation: `empty` now means the
    # log was found and the record parsed with no words in it, which no blind
    # spot can produce. Loop safety used to be the second reason and no longer
    # is -- #298 put a guard in front of this hook. What is left is #108: an
    # agent that returned nothing once is the least likely to return words on a
    # forced retry, and that retry now runs with EVERY gate skipped, so blocking
    # buys a wasted round trip and a weaker second pass.
    $ret = Get-AfSubagentReturn -StdinRaw $stdinRaw -Agent 'implementer' -CodeRoot $codeRoot -MainRoot $mainRoot
    $returnNote = switch ($ret.Status) {
        'truncated' { ', RETURN TRUNCATED -- the tail was cut by the 5000-char cap, which is where the Gate Summary sits; re-state it in your reply' }
        'empty' { ', RETURN EMPTY -- your log records this turn but no words in it; the coordinator has no verdict to route on, so state your Gate Summary and file list in your reply' }
        'unavailable' { ', RETURN UNREADABLE -- no return text could be recovered; state your Gate Summary explicitly so the coordinator is not left guessing' }
        default { '' }
    }

    $output = @{
        systemMessage = if ($testGateSkipped) {
            "implementer:Stop -- Green gate NOT RUN ($testGateSkipped); provenance + python quality verified, linting: $lintStatus$returnNote"
        } else {
            "implementer:Stop -- Green gate PASS: tests $testsStatus, provenance + python quality verified, linting: $lintStatus$returnNote"
        }
    } | ConvertTo-Json -Compress
    Write-Output $output
    exit 0
} else {
    # Tests fail -- block the implementer from completing
    $summary = ($result | Where-Object { $_ -notmatch '^===' } | Select-Object -Last 3 | Out-String).Trim()
    $output = @{
        hookSpecificOutput = @{
            hookEventName = "Stop"
            decision = "block"
            reason = "Green phase violation: tests are failing. Fix the failing tests before completing. Summary: $summary"
        }
    } | ConvertTo-Json -Compress -Depth 3
    Write-Output $output
    exit 0
}
