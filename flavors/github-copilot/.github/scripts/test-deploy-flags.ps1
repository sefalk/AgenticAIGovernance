# Regression smoke tests for deploy flag behavior.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$deployScript = Join-Path $repoRoot 'deploy.ps1'

. (Join-Path $PSScriptRoot '_suite_env.ps1')
if (-not (Test-AfSourceTree)) {
    Write-Output '  SKIP  deploy flags -- deploy.ps1 ships only with the framework, not into a project'
    exit 0
}

$failures = 0

function Assert-Contains {
    param(
        [string]$Output,
        [string]$Needle,
        [string]$Label
    )

    if ($Output -notmatch [regex]::Escape($Needle)) {
        Write-Host "FAIL: $Label" -ForegroundColor Red
        Write-Host "  Missing: $Needle" -ForegroundColor DarkGray
        $script:failures++
    } else {
        Write-Host "PASS: $Label" -ForegroundColor Green
    }
}

function Assert-Excludes {
    param(
        [string]$Output,
        [string]$Needle,
        [string]$Label
    )

    if ($Output -match [regex]::Escape($Needle)) {
        Write-Host "FAIL: $Label" -ForegroundColor Red
        Write-Host "  Present but should not be: $Needle" -ForegroundColor DarkGray
        $script:failures++
    } else {
        Write-Host "PASS: $Label" -ForegroundColor Green
    }
}

function New-TestTarget {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("af-deploy-test-" + [System.Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dir '.github') -Force | Out-Null
    return $dir
}

function Invoke-DeployDryRun {
    param([string]$TargetDir, [string[]]$ExtraArgs)

    $args = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $deployScript, '-DryRun', '-TargetDir', $TargetDir)
    if ($ExtraArgs) { $args += $ExtraArgs }
    return (& powershell @args 2>&1 | Out-String)
}

$target1 = New-TestTarget
try {
    $out = Invoke-DeployDryRun -TargetDir $target1
    Assert-Contains -Output $out -Needle 'Backup prune: enabled (older than 14 day(s))' -Label 'Default backup prune is 14 days'
    Assert-Contains -Output $out -Needle 'DRYRUN_JSON {' -Label 'Dry-run emits machine-readable summary'
    Assert-Contains -Output $out -Needle 'Note: Target is not a git repository -- branch checks skipped.' -Label 'Non-repo target says so instead of skipping in silence (#244)'
} finally {
    Remove-Item $target1 -Recurse -Force -ErrorAction SilentlyContinue
}

$target2 = New-TestTarget
try {
    Set-Content -Path (Join-Path $target2 '.github/af-env.conf') -Value @(
        'SRC_DIR=src',
        'BACKUP_PRUNE_DAYS=7'
    )
    $out = Invoke-DeployDryRun -TargetDir $target2
    Assert-Contains -Output $out -Needle 'Backup prune: enabled (older than 7 day(s))' -Label 'af-env BACKUP_PRUNE_DAYS is applied'

    $out = Invoke-DeployDryRun -TargetDir $target2 -ExtraArgs @('-BackupPruneDays', '30')
    Assert-Contains -Output $out -Needle 'Backup prune: enabled (older than 30 day(s))' -Label 'CLI BackupPruneDays overrides af-env'
} finally {
    Remove-Item $target2 -Recurse -Force -ErrorAction SilentlyContinue
}

# #104: a consumer that gitignores .github/ received 81 changed files and git
# showed nothing; -UpdateHashes then deleted the only rollback. Say so, and keep
# the backup when it is the only one.
function New-GitTarget([string]$Ignore) {
    $dir = New-TestTarget
    $ErrorActionPreference = 'Continue'
    & git -C $dir init -q 2>&1 | Out-Null
    & git -C $dir checkout -q -b dev 2>&1 | Out-Null
    if ($Ignore) { [IO.File]::WriteAllText((Join-Path $dir '.gitignore'), $Ignore) }
    New-Item -ItemType Directory -Path (Join-Path $dir '.af-backup-20260101000000') -Force | Out-Null
    return $dir
}
$ignored = New-GitTarget "build/`n.github/`n.vscode/`n"
$tracked = New-GitTarget "build/`n.github/logs/*.yaml`n"
try {
    $out = Invoke-DeployDryRun -TargetDir $ignored
    Assert-Contains -Output $out -Needle 'WARNING: .github/ is gitignored in the target' -Label 'An ignored payload is announced before anything is written (#104)'
    Assert-Contains -Output $out -Needle '.gitignore:2' -Label 'The warning names the rule that ignores it'
    Assert-Contains -Output $out -Needle 'WARNING: .vscode/ is gitignored in the target' -Label 'An ignored .vscode/ is announced too'

    $out = Invoke-DeployDryRun -TargetDir $tracked
    Assert-Excludes -Output $out -Needle 'is gitignored in the target' -Label 'A tracked payload draws no warning'

    $out = Invoke-DeployDryRun -TargetDir $ignored -ExtraArgs @('-UpdateHashes')
    Assert-Contains -Output $out -Needle 'KEEP    conflict backup' -Label '-UpdateHashes keeps the backup when it is the only rollback'
    Assert-Excludes -Output $out -Needle 'Would remove' -Label 'and does not plan to delete it'

    $out = Invoke-DeployDryRun -TargetDir $tracked -ExtraArgs @('-UpdateHashes')
    Assert-Contains -Output $out -Needle 'Would remove 1 conflict backup' -Label 'control: a tracked payload still cleans its backups'
} finally {
    Remove-Item $ignored, $tracked -Recurse -Force -ErrorAction SilentlyContinue
}

# #609: untracked conflict backups filled git status, and the foreign guard read a
# pruned folder as 131 discarded paths. Deploy ignores them once, in the project's
# own line endings. The rule is written in the header, so the real runs stop at
# the payload copy instead of waiting for it.
function Invoke-DeployPastHeader([string]$TargetDir) {
    $log = "$TargetDir.deploy.log"
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$deployScript`"", '-TargetDir', "`"$TargetDir`"")
    $proc = Start-Process -FilePath 'powershell' -ArgumentList $argList -RedirectStandardOutput $log `
        -RedirectStandardError "$log.err" -NoNewWindow -PassThru
    $deadline = (Get-Date).AddSeconds(120)
    while (-not $proc.HasExited -and (Get-Date) -lt $deadline) {
        if ((Get-Content -LiteralPath $log -Raw -ErrorAction SilentlyContinue) -match [regex]::Escape('.github/ directories:')) { break }
        Start-Sleep -Milliseconds 250
    }
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue; $proc.WaitForExit() }
    $out = (Get-Content -LiteralPath $log -Raw -ErrorAction SilentlyContinue) + (Get-Content -LiteralPath "$log.err" -Raw -ErrorAction SilentlyContinue)
    Remove-Item "$log", "$log.err" -Force -ErrorAction SilentlyContinue
    return $out
}
$backupTarget = New-GitTarget "build/`r`nnode_modules/"
try {
    $out = Invoke-DeployDryRun -TargetDir $backupTarget
    Assert-Contains -Output $out -Needle 'Would add .af-backup-*/ to .gitignore' -Label 'A dry run announces the backup ignore rule (#609)'
    Assert-Contains -Output ([IO.File]::ReadAllText((Join-Path $backupTarget '.gitignore'))) -Needle 'node_modules/' -Label 'and writes nothing'
    Assert-Excludes -Output ([IO.File]::ReadAllText((Join-Path $backupTarget '.gitignore'))) -Needle 'af-backup' -Label 'and adds no rule'

    $out = Invoke-DeployPastHeader $backupTarget
    Assert-Contains -Output $out -Needle 'GITIGNORE added .af-backup-*/' -Label 'A deploy adds the backup ignore rule'
    $null = Invoke-DeployPastHeader $backupTarget
    $text = [IO.File]::ReadAllText((Join-Path $backupTarget '.gitignore'))
    $want = "build/`r`nnode_modules/`r`n# AF deploy conflict backups (#609)`r`n.af-backup-*/`r`n"
    if ($text -ceq $want) { Write-Host 'PASS: The rule is added once, in the file''s CRLF line endings' -ForegroundColor Green }
    else { Write-Host 'FAIL: The rule is added once, in the file''s CRLF line endings' -ForegroundColor Red; Write-Host "  Got: $($text -replace "`r", '\r' -replace "`n", '\n')" -ForegroundColor DarkGray; $failures++ }
} finally {
    Remove-Item $backupTarget -Recurse -Force -ErrorAction SilentlyContinue
}

# What preflight consists of is a different question from what its checks
# conclude, and only the first one is asserted here. Running them to find out
# re-ran test-hooks.ps1 nested inside this suite -- 708 of its 788 seconds, for
# a string comparison whose outcome it never read (#334).
$out = (& powershell -NoProfile -ExecutionPolicy Bypass -File $deployScript -ListPreflightChecks 2>&1 | Out-String)
Assert-Contains -Output $out -Needle 'Hook integration tests' -Label 'Quick profile includes the hook suite'
Assert-Contains -Output $out -Needle 'Notebook git filter alignment (NOTEBOOKS_ENABLED=true)' -Label 'Notebook preflight check is part of the quick set'

# Without this the list could quietly start executing again and every assertion
# above would still pass, just slowly.
Assert-Excludes -Output $out -Needle '  RUN     ' -Label 'Listing the checks does not run them'
Assert-Excludes -Output $out -Needle 'RESULT  ' -Label 'Listing the checks reaches no verdict'

$out = (& powershell -NoProfile -ExecutionPolicy Bypass -File $deployScript -ListPreflightChecks -PreflightMode full 2>&1 | Out-String)
Assert-Contains -Output $out -Needle 'Worktree integration tests' -Label 'Full profile adds the worktree suite'

if ($failures -gt 0) {
    Write-Host "`nDeploy flag tests failed: $failures" -ForegroundColor Red
    exit 1
}

Write-Host "`nAll deploy flag tests passed." -ForegroundColor Green
exit 0
