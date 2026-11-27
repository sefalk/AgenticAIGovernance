# Shared resolution preamble for AF hooks (PowerShell side).
#
# DOT-SOURCE this file, never call it:
#
#     . "$PSScriptRoot/_common.ps1"
#
# Provides:
#   $AfScriptDir   directory this file lives in
#   $AfMainRoot    checkout where .github/ is deployed
#   $AfCodeRoot    active worktree if the sentinel points at one, else MAIN
#   $AfConfPath    absolute path to the config: $env:AF_CONF_PATH if set,
#                  else .github/af-env.conf
#   $AfConfFound   $true if that file exists
#   $AfPython      an interpreter that was proven to run, or '' (eager)
#   Get-AfPython   the same interpreter, probed on first call (#570)
#   Get-AfConfig -Key <name> [-Default <value>]
#
# Why this exists: every value is derived from this file's own location, never
# from the current working directory. `Join-Path (Get-Location) '.github/...'`
# resolves to nothing whenever the agent process is not sitting at the repo
# root, and an unread config is indistinguishable from an empty one.

# The harness speaks UTF-8; PowerShell 5.1 reads stdin as the OEM code page and
# pipes to native commands as ASCII, turning every non-ASCII character into '?'
# before a Python core sees it (#341, measured). Never set [Console]::*Encoding
# here: that calls SetConsoleCP and leaks into the CALLER's console -- measured,
# it flipped the caller to 65001, whose pipes then carry a BOM that made every
# later secret scan answer {}. Process-local only: $OutputEncoding + Read-AfStdin.
$afUtf8 = New-Object System.Text.UTF8Encoding $false
$OutputEncoding = $afUtf8

function Read-AfStdin {
    $ms = New-Object System.IO.MemoryStream
    [Console]::OpenStandardInput().CopyTo($ms)
    return $afUtf8.GetString($ms.ToArray()).TrimStart([char]0xFEFF)
}

$script:AfScriptDir = if ($PSScriptRoot) {
    $PSScriptRoot
} else {
    Split-Path -Parent $MyInvocation.MyCommand.Path
}
$script:AfMainRoot = Split-Path (Split-Path (Split-Path $script:AfScriptDir))

$script:AfCodeRoot = $script:AfMainRoot
$afSentinel = Join-Path $script:AfMainRoot '.github/.active-worktree'
if (Test-Path $afSentinel) {
    $afWt = (Get-Content $afSentinel -Raw -ErrorAction SilentlyContinue)
    if ($afWt) { $afWt = $afWt.Trim() }
    if ($afWt -and (Test-Path $afWt)) { $script:AfCodeRoot = $afWt }
}

# AF_CONF_PATH names the config for this process, overriding the deployed one
# (issue #108). It exists so a test can state the policy it asserts under: a
# suite that reads whatever af-env.conf the consumer happens to ship reports
# that consumer's settings as failures, and teaches people to revert a
# legitimate policy choice to make a test pass.
#
# A path that does not exist counts as NO config, not as a fallback to the
# deployed one. Falling back would put the consumer's file back in play behind
# a typo -- the exact confusion this variable removes -- and the caller who set
# it would never learn that its file was missed.
#
# It cannot lift a hard-deny: the deny tier in block-dangerous is hardcoded and
# runs before any category is consulted. Policy widens or narrows the ask/auto
# boundary only. Anyone able to set this variable on the hook process already
# controls that process; the hook is started by the extension host, so a
# $env: assignment in an agent terminal does not reach it.
$script:AfConfPath = if ($env:AF_CONF_PATH) {
    $env:AF_CONF_PATH
} else {
    Join-Path $script:AfMainRoot '.github/af-env.conf'
}
$script:AfConfFound = Test-Path $script:AfConfPath

function Get-AfConfig {
    param(
        [Parameter(Mandatory = $true)][string]$Key,
        [string]$Default = ''
    )
    if (-not $script:AfConfFound) { return $Default }
    $pattern = '^{0}=(.+)$' -f [regex]::Escape($Key)
    $m = Select-String -Path $script:AfConfPath -Pattern $pattern -ErrorAction SilentlyContinue
    if ($m) {
        $v = $m.Matches[0].Groups[1].Value.Trim()
        if ($v) { return $v }
    }
    return $Default
}

function Test-AfShellTool {
    param([string]$ToolName)
    return ($ToolName -match '(?i)terminal|^(bash|powershell)$')
}

# The retro destination is configurable (issue #117), so every gate has to
# derive it the same way. A hook that kept the old path hardcoded would report
# a missing artifact the documenter had correctly written somewhere else --
# the gate would be wrong and the agent would be blamed.
#
# Normalised so `docs/retros/`, `docs\retros` and `docs/retros` are one value.
# A trailing slash yields `docs/retros//id.md`, which Test-Path accepts and
# string comparison does not, so the path a gate reports would stop matching
# the path it checked.
function Get-AfRetroDir {
    $dir = Get-AfConfig -Key 'RETRO_DIR' -Default '.github/retros/auto'
    $dir = ($dir -replace '\\', '/') -replace '/+$', ''
    if (-not $dir) { return '.github/retros/auto' }
    return $dir
}

# Retro copies at a known destination other than the configured one (issue
# #239). "The configured file exists" cannot see a second copy, and comparing
# only against the legacy root switched itself off when RETRO_DIR WAS the
# legacy root -- so MP wrote twins to the default for weeks. Every candidate is
# checked, whichever one the configuration picked.
#
# -Kept lists the opposite set instead: tracked copies beside a gitignored
# RETRO_DIR. Those are history, not strays -- moving or deleting one takes a
# record out of git, invisibly to `git status` because the destination is
# ignored (issue #109). No gate may instruct that.
function Get-AfRetroStrays {
    param([string]$WorkflowId, [switch]$Kept)
    $configured = "$(Get-AfRetroDir)/$WorkflowId.md"
    foreach ($dir in @('.github/retros/auto', 'retros/auto')) {
        $candidate = "$dir/$WorkflowId.md"
        if ($candidate -eq $configured -or -not (Test-Path $candidate)) { continue }
        $isKept = $false
        if (git ls-files -- $candidate) {
            git check-ignore -q -- $configured
            $isKept = ($LASTEXITCODE -eq 0)
        }
        if ($isKept -eq [bool]$Kept) { $candidate }
    }
}

# A resolvable interpreter is not a working one: on Windows `python3` is an
# App Execution Alias that is on PATH, runs nothing and exits non-zero.
# Probe each candidate instead of trusting the lookup.
function Find-AfPython {
    foreach ($candidate in @($env:AF_PYTHON_OVERRIDE, 'python3', 'python', 'py')) {
        if (-not $candidate) { continue }
        $cmd = Get-Command $candidate -ErrorAction SilentlyContinue
        if (-not $cmd -or -not $cmd.Source) { continue }
        # 'pass', not '': PowerShell 5.1 silently drops empty-string arguments
        # to native commands, so `-c ''` reaches python as a bare -c and every
        # candidate would fail the probe -- including the working ones.
        & $cmd.Source -c 'pass' *> $null
        if ($LASTEXITCODE -eq 0) { return $cmd.Source }
    }
    return ''
}

# Probing costs ~0.5 s per hook call on Windows (#570). A hook that sets
# `$AfLazyPython = $true` before dot-sourcing defers it to the first
# Get-AfPython call, so a verdict that needs no Python never pays it. Such a
# hook must read the interpreter only through Get-AfPython: $AfPython stays ''
# there, and check-hook-resolution.py (AF006) rejects a direct read. Every
# other hook keeps the eager $AfPython it was written against.
function Get-AfPython {
    if ($null -eq $script:AfPythonResolved) { $script:AfPythonResolved = Find-AfPython }
    return $script:AfPythonResolved
}

$script:AfPythonResolved = $null
$script:AfPython = ''
if (-not $AfLazyPython) {
    $script:AfPython = Get-AfPython
}

function Record-AfAsk {
    param(
        [Parameter(Mandatory = $true)][string]$Gate,
        [Parameter(Mandatory = $true)][string]$Reason,
        [Parameter(Mandatory = $true)][string]$Payload
    )
    $receiptScript = Join-Path $script:AfScriptDir '_ask_receipt.py'
    $python = Get-AfPython
    if (-not $python -or -not (Test-Path -LiteralPath $receiptScript -PathType Leaf)) {
        [Console]::Error.WriteLine('AF ask receipt not recorded: Python or _ask_receipt.py is unavailable.')
        return $false
    }

    $oldGate = $env:AF_ASK_GATE
    $oldReason = $env:AF_ASK_REASON
    $recordOutput = @()
    $exitCode = 1
    try {
        $env:AF_ASK_GATE = $Gate
        $env:AF_ASK_REASON = $Reason
        $recordOutput = @($Payload | & $python $receiptScript record 2>&1)
        $exitCode = $LASTEXITCODE
    } finally {
        $env:AF_ASK_GATE = $oldGate
        $env:AF_ASK_REASON = $oldReason
    }
    if ($exitCode -eq 3) {
        # Host supplied no correlation ids; _ask_receipt.py skips by design.
        return $false
    }
    if ($exitCode -ne 0) {
        $message = ($recordOutput | ForEach-Object { [string]$_ }) -join ' '
        if (-not $message) { $message = 'AF ask receipt not recorded.' }
        [Console]::Error.WriteLine($message)
        return $false
    }
    return $true
}

# The project's venv interpreter, found exactly where the runners find it
# (.github/scripts/_venv.ps1, #579): workspace, git toplevel, then the main
# checkout's venv for a worktree in shared mode. Never bootstraps -- a pip
# install cannot finish inside a hook's timeout. Returns a path or $null.
# Loaded per call, not at dot-source time: most hooks never need it (#570).
function Get-AfProjectPython {
    param([string]$Root = $script:AfCodeRoot)
    $resolver = Join-Path $script:AfMainRoot '.github/scripts/_venv.ps1'
    if (-not $Root) { return $null }
    if (-not (Test-Path -LiteralPath $resolver)) {
        # A partial deployment without the resolver still finds the workspace venv.
        foreach ($rel in @('.venv/Scripts/python.exe', '.venv/bin/python')) {
            $p = Join-Path $Root $rel
            if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
        }
        return $null
    }
    . $resolver
    return (Resolve-AfVenv $Root).Python
}

# The project's test runner: the venv interpreter run-tests.ps1 itself uses,
# PATH last. The extension host starts hooks without the venv on PATH, so a
# PATH lookup alone found nothing and every producer test gate skipped (#473).
# Returns the command as an array (exe, args...), or an empty array.
function Get-AfPytest {
    param([string]$Root = $script:AfCodeRoot)
    $py = Get-AfProjectPython $Root
    if ($py) {
        & $py -c 'import pytest' *> $null
        if ($LASTEXITCODE -eq 0) { return , @($py, '-m', 'pytest') }
    }
    $cmd = Get-Command pytest -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { return , @($cmd.Source) }
    return , @()
}

# Test-AfRunCurrent -Since <iso> -CodeRoot <path> -Paths <pathspec...>
#
# True when nothing under -Paths changed after the run that started at -Since.
# The producer edits, runs `tests: all`, then stops -- its edits are still
# uncommitted when the gate reads the log, so "uncommitted" cannot mean stale
# (#497). A commit after the start, or a dirty or untracked file written after
# it, can. Seconds are compared, not ticks: a run cannot be told from an edit
# within its own first second, and such an edit was made before it. A deleted
# file has no time to compare and does not count. An unparseable stamp is not
# current.
function Test-AfRunCurrent {
    param([string]$Since, [string]$CodeRoot, [string[]]$Paths)
    $at = [datetimeoffset]::MinValue
    if (-not [datetimeoffset]::TryParse($Since, [ref]$at)) { return $false }
    if (git -C $CodeRoot log --oneline --after="$Since" -- @Paths 2>$null) { return $false }
    $limit = $at.ToUnixTimeSeconds()
    foreach ($line in @(git -C $CodeRoot status --porcelain --untracked-files=all -- @Paths 2>$null)) {
        if (-not $line -or $line.Length -lt 4) { continue }
        $rel = ($line.Substring(3) -split ' -> ')[-1].Trim('"')
        $file = Get-Item -LiteralPath (Join-Path $CodeRoot $rel) -ErrorAction SilentlyContinue
        if ($file -and ([datetimeoffset]$file.LastWriteTimeUtc).ToUnixTimeSeconds() -gt $limit) { return $false }
    }
    return $true
}

# ── Workflow lifecycle ───────────────────────────────────────────────────
#
# Get-AfPlanLifecycle -WorkflowId <id> [-Root <path>]
#
# Returns @{ Found = <bool>; Status = <string>; Path = <string> } for the plan
# file that belongs to this workflow.
#
# Why a plan file: a Stop hook receives session_id and transcript_path, never
# the delegation prompt. Whether an agent was called mid-workflow or to
# finalise is therefore not knowable from stdin -- it has to be read off the
# repository. The plan file is the honest signal, because setting its status
# to COMPLETED IS the documenter's declaration that it finalised (issue #72).
#
# Two things this deliberately does not do:
#   * It does not match the raw text. `templates/PLAN.md` ships
#     `**Status:** <!-- DRAFT | APPROVED | IN_PROGRESS | COMPLETED -->`, so a
#     grep for COMPLETED calls an untouched template a finished workflow.
#     HTML comments are stripped before anything is matched.
#   * It does not accept any plan in the directory. A plan speaks for one
#     workflow only, the one whose branch it names.
function Get-AfPlanLifecycle {
    param(
        [Parameter(Mandatory = $true)][string]$WorkflowId,
        [string]$Root = '.'
    )

    $result = @{ Found = $false; Status = ''; Path = '' }

    $planDir = Join-Path $Root 'docs/plans'
    if (-not (Test-Path $planDir)) { $planDir = Join-Path $Root 'docs' }
    if (-not (Test-Path $planDir)) { return $result }

    $files = Get-ChildItem -Path $planDir -Filter '*.md' -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne 'WIP.md' }
    if (-not $files) { return $result }

    # `agent/72-x` must not be satisfied by `agent/72-x-followup`.
    $branchPattern = 'agent/{0}(?![\w-])' -f [regex]::Escape($WorkflowId)

    foreach ($f in $files) {
        $raw = Get-Content $f.FullName -Raw -ErrorAction SilentlyContinue
        if (-not $raw) { continue }
        $text = [regex]::Replace($raw, '(?s)<!--.*?-->', '')
        if ($text -notmatch $branchPattern) { continue }

        $result.Found = $true
        $result.Path = $f.FullName
        if ($text -match '(?im)^[^\S\r\n]*[*_#\s]*status[*_\s]*:\s*[*_`\s]*([A-Za-z_]+)') {
            $result.Status = $Matches[1].ToUpperInvariant()
        }
        return $result
    }

    return $result
}

# ── Is a retro snippet owed for this workflow? (issue #27) ───────────────
#
# The retro used to be unconditional, so a clean run produced a file recording
# that nothing happened -- and the next workflow read it back as input.
#
# The condition is derived here, from the workflow log, and never from the
# documenter's account of its own run: "it was clean, so I skipped it" is the
# self-report channel #91 closed for timestamps.
#
# The default is REQUIRED. Skipping needs positive evidence -- counters that
# actually read zero, a COMPLETED status, no adverse verdict. A log that is
# missing, unreadable, or still carrying the unfilled `retries: <number>`
# template establishes nothing, and absence of evidence is not evidence of a
# clean run.
#
# Every condition matches a FIELD, not a word: the log quotes the user request
# verbatim in `trigger:`, so "blocked" and "rejected" can appear in it as prose.
function Get-AfRetroRequirement {
    param(
        [Parameter(Mandatory = $true)][string]$WorkflowId,
        [string]$Root = '.'
    )

    $result = @{ Required = $true; Reason = 'the workflow log could not be read, so a clean run is not established' }

    $log = $null
    foreach ($ext in @('yaml', 'yml')) {
        $p = Join-Path $Root ".github/logs/$WorkflowId.$ext"
        if (Test-Path $p) {
            $log = Get-Content $p -Raw -ErrorAction SilentlyContinue
            break
        }
    }
    if (-not $log) { return $result }

    if ($log -notmatch '(?im)^[^\S\r\n]*retries:[^\S\r\n]*0\s*$') {
        $result.Reason = 'the log does not record `retries: 0`'
        return $result
    }
    if ($log -notmatch '(?im)^[^\S\r\n]*escalations:[^\S\r\n]*0\s*$') {
        $result.Reason = 'the log does not record `escalations: 0`'
        return $result
    }
    if ($log -notmatch '(?im)^[^\S\r\n]*status:[^\S\r\n]*"?COMPLETED') {
        $result.Reason = 'the workflow status is not COMPLETED'
        return $result
    }
    if ($log -match '(?im)^[^\S\r\n]*verdict:[^\S\r\n]*"?[^\S\r\n]*(REJECTED|ESCALATE|BLOCKED)') {
        $result.Reason = "a step verdict was $($Matches[1])"
        return $result
    }
    if ($log -match '(?im)^escalation:[^\S\r\n]*$') {
        $result.Reason = 'the log carries an escalation block'
        return $result
    }

    $result.Required = $false
    $result.Reason = 'retries 0, escalations 0, status COMPLETED, no adverse verdict'
    return $result
}

# ── Write-tool classification ────────────────────────────────────────────
#
# Which tool calls write to the workspace, and where they keep their paths.
#
# The names below were read out of captured PreToolUse payloads, not out of
# tool documentation (issue #69). Every file gate in this directory used to
# match camelCase names -- editFiles, createFile, createDirectory -- that no
# client has ever sent. The gates therefore returned {} on every write and
# nobody noticed, because {} is also what a gate says when it approves.
#
# Observed names: create_file, replace_string_in_file,
# multi_replace_string_in_file. The camelCase spellings are kept so a client
# that does send them is still judged rather than waved through.
$script:AfWriteToolNames = @(
    'create_file'
    'replace_string_in_file'
    'multi_replace_string_in_file'
    'create_directory'
    'edit_notebook_file'
    'create_new_jupyter_notebook'
    'editFiles', 'editFile', 'createFile', 'createDirectory', 'createDir'
    'editNotebook', 'writeFile', 'applyPatch', 'insertEdit'
    # Copilot harness (#564). A native apply_patch reaches a PascalCase hook as
    # `Edit` (captured); `create`/`edit` are the native names, `Write` the
    # PascalCase counterpart of create. The comparison is case-insensitive.
    'Edit', 'Write', 'create', 'apply_patch'
)

function Test-AfWriteTool {
    <#
    .SYNOPSIS
        True if the tool call modifies files or directories in the workspace.
    #>
    param([string]$ToolName)

    if (-not $ToolName) { return $false }
    if ($script:AfWriteToolNames -contains $ToolName) { return $true }

    # An exact list cannot recognise a tool that does not exist yet, and a
    # gate that has never heard of a tool fails open -- the #69 defect again.
    # A verb that denotes writing plus a noun that denotes a file is enough
    # to take the call seriously. `read_file` carries no verb and
    # `create_and_run_task` carries no file noun, so neither is caught here.
    if ($ToolName -match '(create|write|edit|insert|apply|replace)' -and
        $ToolName -match '(file|notebook|dir)') {
        return $true
    }
    return $false
}

function Get-AfWritePaths {
    <#
    .SYNOPSIS
        Every workspace path a write-tool payload refers to.
    .DESCRIPTION
        Flat payloads keep their path in `filePath`. `multi_replace_string_in_file`
        keeps none at the top level -- its paths sit in `replacements[].filePath`,
        the same one-level-down shape that made the researcher's URL gate inert
        in #64. A gate that only reads the flat key sees an empty batch edit.
    #>
    param($ToolInput)

    $paths = New-Object System.Collections.Generic.List[string]
    if (-not $ToolInput) { return @() }

    # apply_patch carries its paths inside the patch text: as the whole
    # tool_input under the Copilot harness (#564), under `input` under Local.
    $patch = $null
    if ($ToolInput -is [string]) { $patch = $ToolInput }
    elseif ($ToolInput.input -is [string]) { $patch = $ToolInput.input }
    if ($patch) {
        foreach ($m in [regex]::Matches($patch, '(?m)^\*\*\* (?:(?:Add|Update|Delete) File|Move to): *(.+?)\r?$')) {
            $paths.Add($m.Groups[1].Value.Trim())
        }
    }
    if ($ToolInput -is [string]) { return @($paths | Select-Object -Unique) }

    foreach ($key in @('filePath', 'path', 'dirPath', 'notebookUri', 'uri')) {
        $value = $ToolInput.$key
        if ($value -is [string] -and $value) { $paths.Add($value) }
    }

    if ($ToolInput.replacements) {
        foreach ($replacement in @($ToolInput.replacements)) {
            $value = $replacement.filePath
            if ($value -is [string] -and $value) { $paths.Add($value) }
        }
    }

    return @($paths | Select-Object -Unique)
}

# ── Repository of an edited file (issue #456) ────────────────────────────
#
# In a multi-root workspace the deployed hooks of one repository fire for edits
# in every other one. Proving the branch of the repository the hook script sits
# in then judges the wrong checkout: an edit in a second repository on `dev`
# passed because the first was on agent/*, and the reverse was refused. The
# edited file names its own repository, so that is the one a producer gate asks.
#
# The path inside the repository comes from git (--show-prefix), not from
# comparing two absolute paths: a short 8.3 name or a different drive-letter
# case would make a string prefix test miss a file that is plainly inside.

$script:AfFileRepoCache = @{}
$script:AfDeployingTops = $null

function Get-AfFileRepo {
    <#
    .SYNOPSIS
        Root and repository-relative path of the file a write targets, or $null.
    .DESCRIPTION
        The file may not exist yet (create_file), so the nearest existing
        ancestor directory is asked. $null when the path does not parse or
        lies outside any repository; the caller falls back to the deploying
        repository, which is what every gate did before.
    #>
    param([string]$Path)

    try { $full = [System.IO.Path]::GetFullPath($Path) } catch { return $null }
    if ($full.Length -gt 3) { $full = $full.TrimEnd('\', '/') }
    $dir = Split-Path -Parent $full
    $tail = @(Split-Path -Leaf $full)
    while ($dir -and -not (Test-Path -LiteralPath $dir -PathType Container)) {
        $tail = @(Split-Path -Leaf $dir) + $tail
        $dir = Split-Path -Parent $dir
    }
    if (-not $dir) { return $null }

    if (-not $script:AfFileRepoCache.ContainsKey($dir)) {
        $out = @(git -C $dir rev-parse --show-toplevel --show-prefix 2>$null)
        $script:AfFileRepoCache[$dir] = if ($LASTEXITCODE -eq 0 -and $out.Count -ge 1 -and $out[0]) { $out } else { $null }
    }
    $hit = $script:AfFileRepoCache[$dir]
    if (-not $hit) { return $null }
    $prefix = if ($hit.Count -ge 2 -and $hit[1]) { $hit[1] } else { '' }
    return [pscustomobject]@{ Root = $hit[0]; Rel = $prefix + ($tail -join '/') }
}

function Test-AfDeployingRepo {
    <#
    .SYNOPSIS
        True if Root is the repository this hook is deployed in, or its active worktree.
    #>
    param([string]$Root)

    if (-not $Root) { return $true }
    if ($null -eq $script:AfDeployingTops) {
        $script:AfDeployingTops = @(
            foreach ($base in @($script:AfMainRoot, $script:AfCodeRoot)) {
                git -C $base rev-parse --show-toplevel 2>$null
            }
        )
    }
    foreach ($top in $script:AfDeployingTops) {
        if ([string]::Equals($top, $Root, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-AfRepoConfig {
    <#
    .SYNOPSIS
        A config value for the repository at Root.
    .DESCRIPTION
        The deploying repository reads Get-AfConfig, so AF_CONF_PATH keeps its
        meaning. Any other repository reads its own .github/af-env.conf; one
        without a config inherits the deploying repository's, so a gate is never
        weaker in a second repository than it was before this lookup existed.
    #>
    param(
        [string]$Root,
        [Parameter(Mandatory = $true)][string]$Key,
        [string]$Default = ''
    )
    $conf = if ($Root) { Join-Path $Root '.github/af-env.conf' } else { '' }
    if ((Test-AfDeployingRepo $Root) -or -not (Test-Path -LiteralPath $conf)) {
        return Get-AfConfig -Key $Key -Default $Default
    }
    $pattern = '^{0}=(.+)$' -f [regex]::Escape($Key)
    $m = Select-String -LiteralPath $conf -Pattern $pattern -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($m) {
        $v = $m.Matches[0].Groups[1].Value.Trim()
        if ($v) { return $v }
    }
    return $Default
}

function Get-AfBranchLabel {
    <#
    .SYNOPSIS
        Current branch of the repository at Root, '(detached HEAD)', or '' outside a repository.
    #>
    param([string]$Root)
    $branch = git -C $Root branch --show-current 2>$null
    if (-not $branch -and (git -C $Root rev-parse --is-inside-work-tree 2>$null) -eq 'true') {
        $branch = '(detached HEAD)'
    }
    return $branch
}

function Get-AfWriteTargets {
    <#
    .SYNOPSIS
        Every path a write-tool payload refers to, with the repository it lands in.
    .DESCRIPTION
        Root falls back to the deploying code root when the path is outside any
        repository; Rel is then $null and the caller keeps its old comparison.
    #>
    param($ToolInput)
    foreach ($p in @(Get-AfWritePaths $ToolInput)) {
        $repo = Get-AfFileRepo $p
        [pscustomobject]@{
            Path = $p
            Root = if ($repo) { $repo.Root } else { $script:AfCodeRoot }
            Rel  = if ($repo) { $repo.Rel } else { $null }
        }
    }
}

# ── Provenance marker detection ──────────────────────────────────────────
#
# `instructions/provenance.instructions.md` puts a Python marker *after* the
# module docstring, and the marker for a modified function *inside that
# function's docstring*. Every gate here used to read the first five lines,
# so a module docstring of four lines or more put the instructed placement
# out of reach, and the function-level placement was unreachable by
# construction (issue #81). The block message quoted the instruction it
# contradicted, which left an agent no move that satisfied both.
#
# Two things this deliberately does not do:
#   * It does not judge *where* the marker sits. A marker's job is to be
#     found; prescribing its position is the instruction's job and checking
#     it is a reviewer's. A boolean gate that answers "is this file
#     attributed?" should not also be answering "is it attributed in the
#     spot I expected?" -- those are different questions and only the first
#     one has a defensible automatic answer.
#   * It does not tighten what counts as a marker. `-Kind generated` narrows
#     which marker kinds satisfy the caller, because test-writer's gate is
#     about authorship of a *new* file and `copilot:modified` must not
#     satisfy it. It does not additionally demand the full
#     `kind | agent | date` triple: widening where we look must not quietly
#     start blocking work that the old window would have passed.
function Test-AfProvenanceMarker {
    <#
    .SYNOPSIS
        Whether a file carries a Copilot provenance marker anywhere in it.
    .PARAMETER Path
        File to inspect. A path that does not exist, or cannot be read, is
        reported as unmarked rather than raising -- a gate must not turn an
        unreadable file into a crash.
    .PARAMETER Kind
        'any' accepts copilot:generated or copilot:modified (default).
        'generated' accepts only copilot:generated.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [ValidateSet('any', 'generated')][string]$Kind = 'any'
    )

    if (-not $Path) { return $false }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }

    $text = Get-Content -LiteralPath $Path -Raw -ErrorAction SilentlyContinue
    if (-not $text) { return $false }

    $pattern = if ($Kind -eq 'generated') { 'copilot:generated' } else { 'copilot:(generated|modified)' }
    return [bool]($text -match $pattern)
}

# ── Files a concurrent peer agent edited (issue #101) ──────────────────
#
# Producer stop-hook gates scope themselves from `git diff`, which is global to
# the checkout. Two producers on one branch therefore see each other's in-flight
# edits, and the gate demands work on a file the agent was told not to touch --
# then the provenance gate makes it stamp an authorship marker recording the
# wrong agent.
#
# Returns the files a DIFFERENT subagent edited while this one was running, so
# the caller can drop them from its own scope. Every failure path returns an
# empty array: no stdin, no session id, no session directory, no interpreter,
# a non-zero exit. Subtracting nothing is exactly today's behaviour, which is
# the only direction this may fail in -- a watchdog that fails a legitimate
# workflow gets switched off (issue #108).
function Get-AfPeerEdits {
    param(
        [string]$StdinRaw,
        [string]$Agent,
        [string]$CodeRoot,
        [string]$MainRoot
    )

    if (-not $StdinRaw -or -not $Agent) { return @() }

    try { $payload = $StdinRaw | ConvertFrom-Json } catch { return @() }
    $sid = $payload.session_id
    $transcript = $payload.transcript_path
    if (-not $sid -or -not $transcript) { return @() }

    # <ws>/GitHub.copilot-chat/transcripts/<sid>.jsonl -> .../debug-logs/<sid>
    $chatDir = Split-Path -Parent (Split-Path -Parent $transcript)
    if (-not $chatDir) { return @() }
    $sessionDir = Join-Path (Join-Path $chatDir 'debug-logs') $sid
    if (-not (Test-Path $sessionDir)) { return @() }

    $reader = Join-Path $MainRoot '.github/hooks/scripts/concurrent-agent-edits.py'
    if (-not (Test-Path $reader)) { return @() }

    $python = Join-Path $CodeRoot '.venv/Scripts/python.exe'
    if (-not (Test-Path $python)) {
        $python = Get-AfPython
    }
    if (-not $python) { return @() }

    $readerArgs = @('--session-dir', $sessionDir, '--agent', $Agent, '--repo-root', $CodeRoot)
    # The stop payload's agent_id names this invocation's own log exactly and
    # its SubagentStart baseline: files dirty at start and still unchanged are
    # subtracted too -- the sequential half of #101 that peer logs cannot see.
    $agentId = [string]$payload.agent_id
    if ($agentId) {
        # A gate run for another repository (#456) reads the deploying repository's store.
        $baselineDir = if ($env:AF_BASELINE_DIR) { $env:AF_BASELINE_DIR } else { Join-Path $MainRoot '.github/logs/subagent-baseline' }
        $readerArgs += @('--agent-id', $agentId, '--baseline-dir', $baselineDir)
    }
    $out = & $python $reader @readerArgs 2>$null
    if ($LASTEXITCODE -ne 0) { return @() }

    return @($out | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() })
}

# ── Producer gates per edited repository (issue #456, phase 2) ─────────
#
# Call right after the loop guard. When the subagent edited a repository other
# than the deploying one, repo-gates.py runs this hook and that repository's own
# copy of it, prints the merged verdict, and the hook exits here. Otherwise --
# one repository, a child run, no interpreter, any failure -- it returns and the
# hook gates inline exactly as before.
function Invoke-AfRepoGates {
    param([string]$StdinRaw, [string]$HookPath)

    if ($env:AF_GATE_CHILD -or -not $StdinRaw) { return }
    $python = Get-AfPython
    if (-not $python) { return }
    $core = Join-Path $script:AfScriptDir 'repo-gates.py'
    if (-not (Test-Path $core)) { return }
    $shell = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $out = $StdinRaw | & $python $core --hook-path $HookPath --shell $shell `
        --main-root $script:AfMainRoot --code-root $script:AfCodeRoot 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $out) { return }
    Write-Output ((@($out) -join "`n").Trim())
    exit 0
}

# ── This agent's own final return text (issue #285) ────────────────────
#
# Returns @{ Status = 'complete'|'truncated'|'empty'|'unavailable'; Text = <string> }.
#
# Note the inverted failure direction versus Get-AfPeerEdits above. That one
# stays silent when it cannot measure, because subtracting nothing is today's
# behaviour. This one must SAY it could not measure: a caller deciding on the
# absence of text would read silence as "the agent returned nothing" and fail
# the agent for the hook's own blind spot. Every failure path therefore returns
# `unavailable`, which callers report as BLOCKED rather than as a verdict.
#
# `empty` is the opposite case and never a failure path: the reader found the
# log, the record parsed, and there were no words in it (issue #175).
function Get-AfSubagentReturn {
    param(
        [string]$StdinRaw,
        [string]$Agent,
        [string]$CodeRoot,
        [string]$MainRoot
    )

    $blocked = @{ Status = 'unavailable'; Text = '' }
    if (-not $StdinRaw -or -not $Agent) { return $blocked }
    # An omitted -CodeRoot made every return UNREADABLE in MP (#505).
    if (-not $CodeRoot) { $CodeRoot = $script:AfCodeRoot }
    if (-not $MainRoot) { $MainRoot = $script:AfMainRoot }
    if (-not $CodeRoot -or -not $MainRoot) { return $blocked }

    try { $payload = $StdinRaw | ConvertFrom-Json } catch { return $blocked }
    $sid = $payload.session_id
    $transcript = $payload.transcript_path
    if (-not $sid -or -not $transcript) { return $blocked }

    # <ws>/GitHub.copilot-chat/transcripts/<sid>.jsonl -> .../debug-logs/<sid>
    $chatDir = Split-Path -Parent (Split-Path -Parent $transcript)
    if (-not $chatDir) { return $blocked }
    $sessionDir = Join-Path (Join-Path $chatDir 'debug-logs') $sid
    if (-not (Test-Path $sessionDir)) { return $blocked }

    $reader = Join-Path $MainRoot '.github/hooks/scripts/subagent-return.py'
    if (-not (Test-Path $reader)) { return $blocked }

    $python = Join-Path $CodeRoot '.venv/Scripts/python.exe'
    if (-not (Test-Path $python)) {
        $python = Get-AfPython
    }
    if (-not $python) { return $blocked }

    $out = & $python $reader '--session-dir' $sessionDir '--agent' $Agent 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $out) { return $blocked }

    # The reader puts the status on line 1 and the text from line 2 on, so a
    # return whose own text starts with 'complete' cannot shift the parse.
    $lines = @($out)
    $status = ([string]$lines[0]).Trim()
    if ($status -notin @('complete', 'truncated', 'empty', 'unavailable')) { return $blocked }
    $text = if ($lines.Count -gt 1) { ($lines[1..($lines.Count - 1)] -join "`n") } else { '' }
    return @{ Status = $status; Text = $text }
}

# ── Undeclared files created at the repository root (issue #123) ───────
#
# Returns the names of files this agent CREATED directly in the repository root
# that its own delegation prompt never mentions. An empty array means either
# "nothing to report" or "could not measure", and the caller must treat both as
# no finding.
#
# The failure direction is Get-AfPeerEdits', not Get-AfSubagentReturn's: the
# caller blocks on a non-empty result, so returning empty when the measurement
# is impossible leaves today's behaviour in place. A missing interpreter must
# never become an outage -- a watchdog that fails a legitimate workflow gets
# switched off (issue #108).
function Get-AfUndeclaredScratch {
    param(
        [string]$StdinRaw,
        [string]$Agent,
        [string]$CodeRoot,
        [string]$MainRoot
    )

    if (-not $StdinRaw -or -not $Agent) { return @() }

    try { $payload = $StdinRaw | ConvertFrom-Json } catch { return @() }
    $sid = $payload.session_id
    $transcript = $payload.transcript_path
    if (-not $sid -or -not $transcript) { return @() }

    # <ws>/GitHub.copilot-chat/transcripts/<sid>.jsonl -> .../debug-logs/<sid>
    $chatDir = Split-Path -Parent (Split-Path -Parent $transcript)
    if (-not $chatDir) { return @() }
    $sessionDir = Join-Path (Join-Path $chatDir 'debug-logs') $sid
    if (-not (Test-Path $sessionDir)) { return @() }

    $reader = Join-Path $MainRoot '.github/hooks/scripts/undeclared-scratch.py'
    if (-not (Test-Path $reader)) { return @() }

    $python = Join-Path $CodeRoot '.venv/Scripts/python.exe'
    if (-not (Test-Path $python)) {
        $python = Get-AfPython
    }
    if (-not $python) { return @() }

    $out = & $python $reader '--session-dir' $sessionDir '--agent' $Agent '--repo-root' $CodeRoot 2>$null
    if ($LASTEXITCODE -ne 0) { return @() }

    return @($out | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() })
}

# ---------------------------------------------------------------------------
# Stop-hook loop guard (issue #298)
#
# A blocking stop hook forces the agent to try again, and the editor re-invokes
# the hook on that attempt with `stop_hook_active: true` in the input. Nothing
# read that field: implementer-stop.ps1 carried a comment describing this guard
# while 31 blocking sites across four stop hooks ran without one, so a gate the
# retry cannot clear blocks the very retry it demanded.
#
# Read the field the way af_tool_name_from_json reads its own: by string
# surgery, not by parsing. Here the argument is stronger than there, because the
# value is a JSON boolean literal -- `true` or `false`, never a string -- so no
# escape, quote or nesting can appear inside it. Parsing properly would mean an
# interpreter, and making Python a hard dependency of every stop hook is the
# defect #168 is already open about.
function Test-AfStopHookActive {
    param([string]$StdinRaw)
    if (-not $StdinRaw) { return $false }
    $hits = [regex]::Matches($StdinRaw, '"stop_hook_active"\s*:\s*(true|false)')
    # Two occurrences mean a nested object carries the key as well, and this
    # cannot say which one the editor meant. Report unreadable rather than
    # guess -- the rule af_tool_name_from_json already follows.
    if ($hits.Count -ne 1) { return $false }
    return ($hits[0].Groups[1].Value -eq 'true')
}

# Returns control to the agent when a stop hook is already active, otherwise
# returns normally so the caller's gates run. Same contract as af_require_python
# on the bash side: the happy path is a plain return, the unhappy path emits the
# verdict and exits.
#
# Two decisions worth stating, because neither is obvious:
#
#   * It speaks. A silent pass is indistinguishable from a gate that ran and
#     found nothing, and the only thing worse than a skipped gate is a skipped
#     gate nobody can see.
#   * An unreadable or absent field does NOT guard. The gates run exactly as
#     they do today. A loop is a cost; an unenforced gate is a defect, and the
#     rule here is to fail rather than pass on an unanswered question. Only a
#     single, explicit `true` turns the gates off.
function Invoke-AfStopLoopGuard {
    param([string]$StdinRaw, [string]$Agent, [string]$Gates)
    if (-not (Test-AfStopHookActive $StdinRaw)) { return }
    $output = @{
        systemMessage = "${Agent}:Stop -- gates NOT run: the input carries stop_hook_active true, so this is a re-invocation after a block and blocking again would loop. Skipped: $Gates. The verdict from the previous invocation stands -- act on it."
    } | ConvertTo-Json -Compress
    Write-Output $output
    exit 0
}
