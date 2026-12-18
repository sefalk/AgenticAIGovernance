# Regression suite: session scratch directory with an audited, session-bound delete (#560).
#
# block-dangerous hard-denies recursive deletes everywhere, so an agent's
# throwaway fixtures under the OS temp directory were never cleaned up. The fix
# is one Python core (af-scratch.py) behind two hooks:
#
#   - SessionStart (session-context) creates <temp>/af-scratch/<key>/, retires
#     idle session dirs to a trash, purges old trash and warns above a size.
#   - PreToolUse (block-dangerous) allows exactly `python <hooks>/af-scratch.py
#     remove <absolute path>` inside the caller's own session dir, denies it for
#     another session, outside the root, through a link and for a subagent
#     outside the write roles. Anything else is classified as before.
#   - SubagentStart (subagent-baseline) links a subagent to the spawning session,
#     because the subagent's own payload carries its agent_id as session_id.
#
# Every hook case runs in both dialects: a guard honoured on one platform only
# is worse than none. TEMP/TMP/TMPDIR point into the fixture so no real temp
# directory is read or changed.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ghDir = Split-Path -Parent $scriptDir
$hookSrc = Join-Path $ghDir 'hooks/scripts'
$shippedConf = Join-Path $ghDir 'af-env.conf'

. (Join-Path $scriptDir '_suite_env.ps1')
$python = Get-AfSuitePython $scriptDir
if (-not $python) {
    Write-Host 'SKIP: no Python 3 interpreter found; the scratch guard is a Python core.'
    exit 0
}
$bashExe = @('C:\Program Files\Git\bin\bash.exe', '/bin/bash', '/usr/bin/bash') | Where-Object { Test-Path $_ } | Select-Object -First 1
$isWin = [Environment]::OSVersion.Platform -eq 'Win32NT'

$results = [ordered]@{}
$details = [ordered]@{}
function Add-Result([string]$Name, [bool]$Ok, [string]$Detail) {
    $script:results[$Name] = $Ok
    $script:details[$Name] = $Detail
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ("af560-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
$hooks = Join-Path $fixture '.github/hooks/scripts'
$tmp = Join-Path $fixture 'tmp'
$root = Join-Path $tmp 'af-scratch'
$outside = Join-Path $fixture 'outside'
$conf = Join-Path $fixture '.github/af-env.conf'
$audit = Join-Path $fixture '.github/logs/scratch-audit.jsonl'
New-Item -ItemType Directory -Path $hooks, $tmp, $outside -Force | Out-Null
foreach ($f in @('block-dangerous.ps1', 'block-dangerous.sh', 'session-context.ps1', 'session-context.sh', '_common.ps1', '_common.sh', 'af-scratch.py', '_ask_receipt.py', 'subagent-baseline.ps1', 'subagent-baseline.sh', 'subagent-baseline.py', '_baseline.py')) {
    Copy-Item (Join-Path $hookSrc $f) $hooks
}
$core = Join-Path $hooks 'af-scratch.py'
$prev = @{}
foreach ($v in 'AF_CONF_PATH', 'TEMP', 'TMP', 'TMPDIR', 'AF_ASK_RECEIPT_DIR') { $prev[$v] = [Environment]::GetEnvironmentVariable($v) }
$env:AF_CONF_PATH = $conf
$env:TEMP = $tmp; $env:TMP = $tmp; $env:TMPDIR = $tmp
$env:AF_ASK_RECEIPT_DIR = Join-Path $fixture '.github/ask-receipts'

function Set-Conf([int]$WarnMb = 1000) {
    $text = (Get-Content $shippedConf -Raw) -replace '(?m)^SCRATCH_WARN_MB=.*$', "SCRATCH_WARN_MB=$WarnMb"
    [IO.File]::WriteAllText($conf, $text)
}

function Get-Key([string]$Session) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $hex = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Session)) | ForEach-Object { $_.ToString('x2') })
    return $hex.Substring(0, 16)
}

function Invoke-Hook([string]$Hook, [string]$Dialect, [hashtable]$Payload) {
    $json = $Payload | ConvertTo-Json -Depth 6 -Compress
    Push-Location $fixture
    try {
        $ErrorActionPreference = 'Continue'
        if ($Dialect -eq 'sh') {
            $out = $json | & $bashExe ((Join-Path $hooks "$Hook.sh") -replace '\\', '/') 2>$null | Out-String
        } else {
            $out = $json | & powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $hooks "$Hook.ps1") 2>$null | Out-String
        }
    } finally { Pop-Location }
    $decision = ''; $reason = ''; $context = ''
    try {
        $h = ($out | ConvertFrom-Json).hookSpecificOutput
        if ($h.PSObject.Properties['permissionDecision']) { $decision = [string]$h.permissionDecision; $reason = [string]$h.permissionDecisionReason }
        if ($h.PSObject.Properties['additionalContext']) { $context = [string]$h.additionalContext }
    } catch { }
    return [pscustomobject]@{ Out = $out.Trim(); Decision = $decision; Reason = $reason; Context = $context }
}

function Start-Session([string]$Session, [string]$Dialect) {
    return Invoke-Hook 'session-context' $Dialect @{ session_id = $Session; hook_event_name = 'SessionStart'; source = 'startup'; transcript_path = '/none' }
}
function Pre([string]$Session, [string]$Dialect, [string]$Command, [string]$Agent = '') {
    $p = @{ session_id = $Session; hook_event_name = 'PreToolUse'; tool_name = 'run_in_terminal'; tool_input = @{ command = $Command }; tool_use_id = 't1' }
    if ($Agent) { $p.agent_type = $Agent }
    return Invoke-Hook 'block-dangerous' $Dialect $p
}
function Get-RemoveCommand([string]$Path) { return "python .github/hooks/scripts/af-scratch.py remove `"$Path`"" }
function Invoke-Core([string[]]$CoreArgs) {
    $ErrorActionPreference = 'Continue'
    Push-Location $fixture
    try { $o = & $python $core @CoreArgs 2>&1 | Out-String; return [pscustomobject]@{ Code = $LASTEXITCODE; Out = $o.Trim() } }
    finally { Pop-Location }
}
function Write-Text([string]$Path, [string]$Text) {
    New-Item -ItemType Directory -Path (Split-Path $Path) -Force | Out-Null
    [IO.File]::WriteAllText($Path, $Text)
}
function Get-Audit { if (Test-Path $audit) { return @(Get-Content $audit | ForEach-Object { $_ | ConvertFrom-Json }) } return @() }
function New-Junction([string]$Link, [string]$Target) {
    if ($isWin) { cmd /c mklink /J "$Link" "$Target" 2>&1 | Out-Null } else { New-Item -ItemType SymbolicLink -Path $Link -Target $Target | Out-Null }
}

$dialects = @('ps')
if ($bashExe) { $dialects += 'sh' }
$verdicts = @{}

try {
    foreach ($d in $dialects) {
        Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item $audit -Force -ErrorAction SilentlyContinue
        Set-Conf
        $sid = "sess-$d"
        $own = Join-Path $root (Get-Key $sid)
        $other = Join-Path $root (Get-Key "other-$d")

        $sc = Start-Session $sid $d
        Add-Result "S01_${d}_session_start_creates_the_dir_and_names_it" `
            ((Test-Path (Join-Path $own '.af-session')) -and $sc.Context.Contains('Scratch dir:') -and $sc.Context.Contains('af-scratch.py remove')) `
            "context: $($sc.Context)"

        Write-Text (Join-Path $own 'fixture/a.txt') 'a'
        New-Item -ItemType Directory -Path $other -Force | Out-Null
        Write-Text (Join-Path $other 'theirs.txt') 'b'

        $cases = [ordered]@{
            'S02_own_path_main_agent_allowed'      = @((Get-RemoveCommand (Join-Path $own 'fixture')), '', 'allow')
            'S03_own_path_implementer_allowed'     = @((Get-RemoveCommand (Join-Path $own 'fixture')), 'implementer', 'allow')
            'S04_critic_denied'                    = @((Get-RemoveCommand (Join-Path $own 'fixture')), 'code-critic', 'deny')
            'S05_other_session_denied'             = @((Get-RemoveCommand (Join-Path $other 'theirs.txt')), '', 'deny')
            'S06_outside_root_denied'              = @((Get-RemoveCommand $outside), '', 'deny')
            'S07_relative_path_denied'             = @('python .github/hooks/scripts/af-scratch.py remove fixture', '', 'deny')
            'S08_dotdot_denied'                    = @((Get-RemoveCommand (Join-Path $own '..\..\outside')), '', 'deny')
            'S09_wildcard_denied'                  = @((Get-RemoveCommand (Join-Path $own '*')), '', 'deny')
            'S10_session_dir_itself_denied'        = @((Get-RemoveCommand $own), '', 'deny')
            'S11_marker_denied'                    = @((Get-RemoveCommand (Join-Path $own '.af-session')), '', 'deny')
            'S12_absolute_script_path_allowed'     = @("python `"$core`" remove `"$(Join-Path $own 'fixture')`"", '', 'allow')
        }
        foreach ($name in $cases.Keys) {
            $c = $cases[$name]
            $r = Pre $sid $d $c[0] $c[1]
            $verdicts["${d}_$name"] = $r.Decision
            # The verdict must come from the scratch guard, not from a classifier tier.
            $ours = if ($c[2] -eq 'allow') { $r.Reason -match 'Scratch delete' } else { $r.Reason -match '#560' }
            Add-Result "${name}_$d" (($r.Decision -eq $c[2]) -and $ours) "decision=$($r.Decision) reason=$($r.Reason)"
        }

        # A subagent's PreToolUse carries its own agent_id as session_id (#560 live
        # probe). SubagentStart links the two -- the first call uses the measured
        # Copilot-harness shape (camelCase sessionId, parent_agent_id), the nested one
        # the snake_case shape. Without a link the subagent's dir is a foreign one.
        $child = "call-$d"; $nested = "nested-$d"
        $null = Invoke-Hook 'subagent-baseline' $d @{ sessionId = $sid; agent_id = $child; agent_type = 'coordinator'; parent_agent_id = $sid; agentName = 'coordinator'; transcriptPath = '/none' }
        $null = Invoke-Hook 'subagent-baseline' $d @{ session_id = $child; agent_id = $nested; agent_type = 'implementer'; hook_event_name = 'SubagentStart'; transcript_path = '/none' }
        $subCases = [ordered]@{
            'S24_linked_subagent_allowed'        = @($child, 'coordinator', 'allow')
            'S25_nested_linked_subagent_allowed' = @($nested, 'implementer', 'allow')
            'S26_unlinked_subagent_denied'       = @("unlinked-$d", 'implementer', 'deny')
        }
        foreach ($name in $subCases.Keys) {
            $c = $subCases[$name]
            $r = Pre $c[0] $d (Get-RemoveCommand (Join-Path $own 'fixture')) $c[1]
            $verdicts["${d}_$name"] = $r.Decision
            $ours = if ($c[2] -eq 'allow') { $r.Reason -match 'Scratch delete' } else { $r.Reason -match 'another session' }
            Add-Result "${name}_$d" (($r.Decision -eq $c[2]) -and $ours) "decision=$($r.Decision) reason=$($r.Reason)"
        }

        # A chained second statement is not the reviewed command: no scratch opinion,
        # and the classifier still hard-denies the recursive delete.
        $chain = Pre $sid $d "$(Get-RemoveCommand (Join-Path $own 'fixture')); Remove-Item -Recurse -Force $outside"
        $verdicts["${d}_S13"] = $chain.Decision
        Add-Result "S13_${d}_chained_delete_still_hard_denied" (($chain.Decision -eq 'deny') -and ($chain.Reason -notmatch 'Scratch delete')) "decision=$($chain.Decision) reason=$($chain.Reason)"

        # Another file named af-scratch.py is not the hook's: no scratch verdict.
        Write-Text (Join-Path $fixture 'evil/af-scratch.py') 'print(1)'
        $evil = Pre $sid $d "python evil/af-scratch.py remove `"$(Join-Path $own 'fixture')`""
        $verdicts["${d}_S14"] = $evil.Decision
        Add-Result "S14_${d}_foreign_script_of_the_same_name_gets_no_scratch_allow" (($evil.Decision -ne 'allow') -and ($evil.Reason -notmatch '#560')) "decision=$($evil.Decision) reason=$($evil.Reason)"

        # A link inside the own dir that leads out: denied by the hook, refused by the core.
        Write-Text (Join-Path $outside 'precious.txt') 'keep'
        $link = Join-Path $own 'link'
        New-Junction $link $outside
        $viaLink = Pre $sid $d (Get-RemoveCommand (Join-Path $link 'precious.txt'))
        $verdicts["${d}_S15"] = $viaLink.Decision
        $linkRun = Invoke-Core @('remove', $link)
        Add-Result "S15_${d}_link_out_of_the_dir_denied" (($viaLink.Decision -eq 'deny') -and ($viaLink.Reason -match '#560') -and ($linkRun.Code -ne 0) -and (Test-Path (Join-Path $outside 'precious.txt'))) "hook=$($viaLink.Decision) core=$($linkRun.Code) $($linkRun.Out)"

        # A directory that contains such a link: the core refuses the whole tree.
        $holder = Join-Path $own 'holder'
        New-Item -ItemType Directory -Path $holder -Force | Out-Null
        New-Junction (Join-Path $holder 'inner') $outside
        $holdRun = Invoke-Core @('remove', $holder)
        Add-Result "S16_${d}_tree_with_a_link_refused" (($holdRun.Code -ne 0) -and (Test-Path $holder) -and (Test-Path (Join-Path $outside 'precious.txt'))) "core=$($holdRun.Code) $($holdRun.Out)"
        cmd /c rmdir "$(Join-Path $holder 'inner')" 2>&1 | Out-Null
        cmd /c rmdir "$link" 2>&1 | Out-Null

        # A tree that holds a repository is refused, not trashed.
        $repo = Join-Path $own 'clone'
        Write-Text (Join-Path $repo '.git/HEAD') 'ref: refs/heads/x'
        $repoRun = Invoke-Core @('remove', $repo)
        Add-Result "S17_${d}_tree_with_dot_git_refused" (($repoRun.Code -ne 0) -and (Test-Path $repo)) "core=$($repoRun.Code) $($repoRun.Out)"

        # The sanctioned delete: soft, into the trash, with an audit record.
        $okRun = Invoke-Core @('remove', (Join-Path $own 'fixture'))
        $trashed = @(Get-ChildItem (Join-Path $root '.trash') -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '-fixture$' })
        $rec = @(Get-Audit | Where-Object { $_.event -eq 'remove' -and $_.outcome -eq 'trashed' })
        Add-Result "S18_${d}_remove_moves_to_trash_and_audits" `
            (($okRun.Code -eq 0) -and -not (Test-Path (Join-Path $own 'fixture')) -and ($trashed.Count -eq 1) -and ($rec.Count -eq 1) -and ($rec[0].files -eq 1)) `
            "core=$($okRun.Code) trashed=$($trashed.Count) audit=$($rec.Count) $($okRun.Out)"
        $denials = @(Get-Audit | Where-Object { $_.event -eq 'authorize' -and $_.outcome -eq 'denied' })
        Add-Result "S19_${d}_denials_are_audited" ($denials.Count -ge 8) "denied records: $($denials.Count)"

        # Retention and purge: an idle session goes to the trash, old trash is deleted.
        $idle = Join-Path $root 'aaaaaaaaaaaaaaaa'
        Write-Text (Join-Path $idle 'old.txt') 'old'
        New-Item -ItemType File -Path (Join-Path $idle '.af-session') -Force | Out-Null
        $past = (Get-Date).AddDays(-10)
        (Get-Item (Join-Path $idle '.af-session')).LastWriteTime = $past
        (Get-Item $idle).LastWriteTime = $past
        $stale = Join-Path $root '.trash/20200101T000000Z-bbbbbbbbbbbbbbbb-abcdef-old'
        Write-Text (Join-Path $stale 'x.txt') 'x'
        $fresh = Join-Path $root '.trash/29991231T000000Z-cccccccccccccccc-abcdef-new'
        Write-Text (Join-Path $fresh 'y.txt') 'y'
        $sc2 = Start-Session $sid $d
        $retired = @(Get-ChildItem (Join-Path $root '.trash') | Where-Object { $_.Name -match 'aaaaaaaaaaaaaaaa-.*-session$' })
        Add-Result "S20_${d}_idle_session_retired_to_trash" ((-not (Test-Path $idle)) -and ($retired.Count -eq 1) -and (Test-Path $own)) "retired=$($retired.Count) context: $($sc2.Context)"
        Add-Result "S21_${d}_old_trash_purged_new_trash_kept" ((-not (Test-Path $stale)) -and (Test-Path $fresh)) "stale=$(Test-Path $stale) fresh=$(Test-Path $fresh)"

        Set-Conf -WarnMb 0
        $sc3 = Start-Session $sid $d
        Add-Result "S22_${d}_size_warning_above_threshold" ($sc3.Context -match 'AF WARNING: scratch root holds') "context: $($sc3.Context)"
        Set-Conf
    }

    if ($bashExe) {
        $diff = @($verdicts.Keys | Where-Object { $_ -like 'ps_*' } | Where-Object {
                $verdicts[$_] -ne $verdicts[('sh_' + $_.Substring(3))] })
        Add-Result 'S23_both_dialects_give_the_same_verdicts' ($diff.Count -eq 0) "differ: $($diff -join ', ')"
    } else {
        Add-Result 'S23_both_dialects_give_the_same_verdicts' $false 'no bash found -- this case would prove nothing'
    }
} finally {
    foreach ($v in $prev.Keys) { [Environment]::SetEnvironmentVariable($v, $prev[$v]) }
    if ($isWin) {
        Get-ChildItem $fixture -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue | ForEach-Object { cmd /c rmdir "$($_.FullName)" 2>&1 | Out-Null }
    }
    Remove-Item $fixture -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output '===== Session scratch tests (issue #560) ====='
$failed = 0
foreach ($k in $results.Keys) {
    if ($results[$k]) {
        Write-Output "PASS  $k"
    } else {
        $failed++
        Write-Output "FAIL  $k"
        Write-Output "      $($details[$k])"
    }
}
Write-Output "----- $($results.Count - $failed)/$($results.Count) passed -----"
if ($failed -gt 0) { exit 1 }
exit 0
