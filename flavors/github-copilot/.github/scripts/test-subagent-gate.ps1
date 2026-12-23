# Regression suite: the workspace SubagentStop dispatcher runs the AF worker
# gates (#586).
#
# Under the Copilot harness the worker gates registered in .agent.md
# frontmatter never ran for a task-tool subagent. The dispatcher routes the
# workspace SubagentStop on agent_type to the role gate and lifts its block to
# the top level -- the only verdict form measured to force a retry.
#
# Routing cases run a copy of the dispatcher next to stub role gates, so each
# verdict is known in advance; one case runs the real implementer gate.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ghDir = Split-Path -Parent $scriptDir
$hookScripts = Join-Path $ghDir 'hooks/scripts'
. (Join-Path $scriptDir '_suite_env.ps1')
$python = Get-AfSuitePython -ScriptsDir $scriptDir
if (-not $python) { throw 'No Python interpreter for native dispatcher tests' }

$results = [ordered]@{}
$details = [ordered]@{}
function Add-Result([string]$Name, [bool]$Ok, [string]$Detail) {
    $script:results[$Name] = $Ok
    $script:details[$Name] = $Detail
}

$bashExe = $null
foreach ($b in @('C:\Program Files\Git\bin\bash.exe', '/bin/bash')) {
    if (Test-Path $b) { $bashExe = $b; break }
}
if ($bashExe) { $env:PATH = (Split-Path $bashExe) + [IO.Path]::PathSeparator + $env:PATH }
$utf8 = New-Object Text.UTF8Encoding $false

function Invoke-Gate {
    param([string]$Dir, [string]$Payload, [string]$Dialect, [string]$ReceiptDir = '')
    $shell = if ($Dialect -eq 'sh') { 'bash' } else { 'powershell' }
    if (-not $ReceiptDir) { $ReceiptDir = Join-Path $work 'receipts' }
    $arguments = '"' + (Join-Path $Dir 'subagent-gate.py') + '" --shell ' + $shell + ' --receipt-dir "' + $ReceiptDir + '"'
    $psi = New-Object Diagnostics.ProcessStartInfo $python, $arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $bytes = $script:utf8.GetBytes($Payload)
    $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    $p.StandardInput.Close()
    $ms = New-Object IO.MemoryStream
    $p.StandardOutput.BaseStream.CopyTo($ms)
    $p.WaitForExit()
    $err = $errTask.Result
    $out = $script:utf8.GetString($ms.ToArray()).Trim()
    $json = $null
    try { $json = $out | ConvertFrom-Json } catch { $json = $null }
    return [pscustomobject]@{ Exit = $p.ExitCode; Out = $out; Err = "$err".Trim(); Json = $json }
}

function Get-Prop($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($prop) { return $prop.Value }
    return $null
}

function New-StopPayload {
    param([string]$Type, [string]$Name, [bool]$Active = $false, [string]$Extra = '')
    $parts = @('"hook_event_name":"SubagentStop"', '"session_id":"s586"', ('"agent_id":"' + [guid]::NewGuid().ToString() + '"'), '"parent_agent_id":"p586"')
    if ($Type) { $parts += '"agent_type":"' + $Type + '"' }
    if ($Name) { $parts += '"agent_name":"' + $Name + '"' }
    $parts += '"last_assistant_message":"done"'
    $parts += '"stop_hook_active":' + ($(if ($Active) { 'true' } else { 'false' }))
    if ($Extra) { $parts += $Extra }
    return '{' + ($parts -join ',') + '}'
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('af586-gate-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    foreach ($module in @('subagent-gate.py', '_native_adapter.py', '_baseline.py')) {
        Copy-Item (Join-Path $hookScripts $module) $work
    }
    $nestedBlock = '{"hookSpecificOutput":{"hookEventName":"Stop","decision":"block","reason":"Green gate: run tests"}}'
    $stubs = @{
        'implementer'        = @{ Ps = "Write-Output '$nestedBlock'"; Sh = "echo '$nestedBlock'" }
        'test-writer'        = @{
            Ps = "Add-Content -LiteralPath (Join-Path `$PSScriptRoot 'calls.txt') -Value 'called'; Write-Output '{`"systemMessage`":`"test-writer:Stop -- PASS`"}'"
            Sh = 'echo called >> "$(dirname "$0")/calls.txt"; echo ''{"systemMessage":"test-writer:Stop -- PASS"}'''
        }
        'refactorer'         = @{ Ps = "Write-Output 'not json'; exit 3"; Sh = "echo 'not json'; exit 3" }
        'documenter'         = @{ Ps = "Write-Output ([Console]::In.ReadToEnd())"; Sh = 'cat' }
        # The checker is owned by compliance-checker.json; this stub records any
        # dispatcher call and would block, so a routed checker stop is visible.
        'compliance-checker' = @{
            Ps = "Add-Content -LiteralPath (Join-Path `$PSScriptRoot 'checker-calls.txt') -Value 'called'; Write-Output '{`"decision`":`"block`",`"reason`":`"checker stub ran`"}'"
            Sh = 'echo called >> "$(dirname "$0")/checker-calls.txt"; echo ''{"decision":"block","reason":"checker stub ran"}'''
        }
    }
    foreach ($role in $stubs.Keys) {
        [IO.File]::WriteAllText((Join-Path $work "$role-stop.ps1"), $stubs[$role].Ps, $utf8)
        [IO.File]::WriteAllText((Join-Path $work "$role-stop.sh"), ($stubs[$role].Sh + "`n"), $utf8)
    }

    $dialects = @('ps')
    if ($bashExe) { $dialects += 'sh' } else { Add-Result 'G0_bash_available' $false 'no bash found -- the bash twin would go unproven' }

    foreach ($d in $dialects) {
        $r = Invoke-Gate $work (New-StopPayload 'implementer' 'implementer') $d
        Add-Result "G1_${d}_a_nested_block_is_lifted_to_the_top_level" `
            ((Get-Prop $r.Json 'decision') -eq 'block' -and (Get-Prop $r.Json 'reason') -match '^Green gate: run tests' -and
             (Get-Prop $r.Json 'reason') -match 'restate your complete result' -and
             $r.Json.hookSpecificOutput.reason -eq $r.Json.reason -and $r.Json.hookSpecificOutput.hookEventName -eq 'SubagentStop') "out=$($r.Out)"

        $r = Invoke-Gate $work (New-StopPayload 'test-writer' 'test-writer') $d
        Add-Result "G2_${d}_a_passing_verdict_reaches_the_host_unchanged" `
            ((Get-Prop $r.Json 'systemMessage') -eq 'test-writer:Stop -- PASS' -and @($r.Json.PSObject.Properties).Count -eq 1) "out=$($r.Out)"

        $r = Invoke-Gate $work (New-StopPayload 'Explore' 'Explore') $d
        Add-Result "G3_${d}_a_subagent_that_is_no_AF_worker_is_left_alone" ($r.Out -eq '{}') "out=$($r.Out)"

        $r = Invoke-Gate $work (New-StopPayload '' '') $d
        Add-Result "G4_${d}_no_identity_is_blocked_not_passed" `
            ((Get-Prop $r.Json 'decision') -eq 'block' -and (Get-Prop $r.Json 'reason') -match 'missing or invalid agent_type') "out=$($r.Out)"

        $r = Invoke-Gate $work (New-StopPayload '' '' $true) $d
        Add-Result "G5_${d}_no_identity_on_a_retry_is_reported_not_looped" `
            ($null -eq (Get-Prop $r.Json 'decision') -and (Get-Prop $r.Json 'additionalContext') -match 'NOT run') "out=$($r.Out)"

        $r = Invoke-Gate $work (New-StopPayload 'helper' 'implementer') $d
        Add-Result "G6_${d}_a_contradictory_identity_naming_a_worker_is_blocked" `
            ((Get-Prop $r.Json 'decision') -eq 'block' -and (Get-Prop $r.Json 'reason') -match 'contradicts') "out=$($r.Out)"

        $r = Invoke-Gate $work (New-StopPayload 'implementer' 'implementer' $false '"agent_type":"Explore"') $d
        Add-Result "G7_${d}_a_duplicated_identity_key_is_blocked" `
            ((Get-Prop $r.Json 'decision') -eq 'block' -and (Get-Prop $r.Json 'reason') -match 'duplicate JSON key') "out=$($r.Out)"

        $r = Invoke-Gate $work (New-StopPayload 'refactorer' 'refactorer') $d
        Add-Result "G8_${d}_a_crashed_gate_is_reported_as_unknown_not_passed" `
            ((Get-Prop $r.Json 'decision') -eq 'block' -and (Get-Prop $r.Json 'reason') -match 'refactorer gate failed') "out=$($r.Out)"

        $missingGatePath = Join-Path $work "documenter-stop.$(if ($d -eq 'sh') { 'sh' } else { 'ps1' })"
        $parkedGatePath = "$missingGatePath.parked"
        try {
            Move-Item -LiteralPath $missingGatePath -Destination $parkedGatePath
            $r = Invoke-Gate $work (New-StopPayload 'documenter' 'documenter') $d
        } finally {
            if (Test-Path -LiteralPath $parkedGatePath) { Move-Item -LiteralPath $parkedGatePath -Destination $missingGatePath }
        }
        Add-Result "G9_${d}_a_missing_role_gate_is_reported" `
            ((Get-Prop $r.Json 'decision') -eq 'block' -and (Get-Prop $r.Json 'reason') -match 'documenter-stop.*missing') "out=$($r.Out)"

        # Single ownership: compliance-checker.json runs the checker gate, so a
        # checker stop is no AF worker for the dispatcher in either payload shape.
        foreach ($style in @('camel', 'pascal')) {
            $childId = [guid]::NewGuid().ToString()
            $checkerPayload = if ($style -eq 'camel') {
                '{"sessionId":"s586","agentId":"' + $childId + '","parentAgentId":"p586","agentName":"compliance-checker","agentType":"compliance-checker","response":"done","stopHookActive":false}'
            } else {
                New-StopPayload 'compliance-checker' 'compliance-checker'
            }
            $checkerReceipts = Join-Path $work "receipts-checker-$d-$style"
            $checkerCalls = Join-Path $work 'checker-calls.txt'
            Remove-Item -LiteralPath $checkerCalls -ErrorAction SilentlyContinue
            $r = Invoke-Gate $work $checkerPayload $d $checkerReceipts
            $stubInvoked = Test-Path -LiteralPath $checkerCalls
            $receiptFiles = if (Test-Path -LiteralPath $checkerReceipts) { @(Get-ChildItem -LiteralPath $checkerReceipts -Recurse -File -Force) } else { @() }
            Add-Result "G31_${d}_${style}_compliance_checker_stop_is_left_to_its_own_registration" `
                ($r.Out -eq '{}' -and -not $stubInvoked -and $receiptFiles.Count -eq 0) `
                "out=$($r.Out) stubInvoked=$stubInvoked receipts=$($receiptFiles.Count)"
        }

        $payload = New-StopPayload 'documenter' 'documenter'
        $r = Invoke-Gate $work $payload $d
        Add-Result "G10_${d}_the_role_gate_receives_the_whole_payload" `
            ((Get-Prop $r.Json 'agent_id') -eq (($payload | ConvertFrom-Json).agent_id) -and
             (Get-Prop $r.Json 'agent_type') -eq 'documenter' -and
             (Get-Prop $r.Json 'last_assistant_message') -eq 'done' -and
             (Get-Prop $r.Json 'stop_hook_active') -is [bool] -and
             @($r.Json.PSObject.Properties).Count -eq @(($payload | ConvertFrom-Json).PSObject.Properties).Count) "out=$($r.Out)"

        $r = Invoke-Gate $hookScripts (New-StopPayload 'implementer' 'implementer' $true) $d
        Add-Result "G11_${d}_the_real_implementer_gate_runs_behind_the_dispatcher" `
            ((Get-Prop $r.Json 'systemMessage') -match '^implementer:Stop -- gates NOT run: the input carries stop_hook_active true') "exit=$($r.Exit) out=$($r.Out) err=$($r.Err)"

        foreach ($style in @('camel', 'pascal')) {
            $payload = New-StopPayload 'implementer' 'implementer' | ConvertFrom-Json
            $converted = @{}
            foreach ($property in $payload.PSObject.Properties) {
                $key = $property.Name
                if ($key -ne 'stop_hook_active') {
                    $key = [regex]::Replace($key, '_([a-z])', { param($m) $m.Groups[1].Value.ToUpperInvariant() })
                    if ($style -eq 'pascal') { $key = $key.Substring(0,1).ToUpperInvariant() + $key.Substring(1) }
                }
                $converted[$key] = $property.Value
            }
            $r = Invoke-Gate $work ($converted | ConvertTo-Json -Compress) $d
            Add-Result "G12_${d}_${style}_mixed_identity_is_routed" ((Get-Prop $r.Json 'reason') -match '^Green gate') "out=$($r.Out)"
        }

        $r = Invoke-Gate $work ((New-StopPayload 'implementer' 'implementer') -replace '"last_assistant_message":"done"', '"last_assistant_message":"quoted \"agent_type\":\"Explore\""') $d
        Add-Result "G13_${d}_quoted_identity_in_response_does_not_affect_routing" ((Get-Prop $r.Json 'reason') -match '^Green gate') "out=$($r.Out)"

        $r = Invoke-Gate $work (New-StopPayload 'implementer' 'implementer' $false '"agentType":"Explore"') $d
        Add-Result "G14_${d}_conflicting_case_alias_is_blocked" ((Get-Prop $r.Json 'reason') -match 'conflicting aliases') "out=$($r.Out)"

        $r = Invoke-Gate $work '{not json}' $d
        Add-Result "G15_${d}_malformed_input_is_not_a_pass" ((Get-Prop $r.Json 'decision') -eq 'block') "out=$($r.Out)"

        $before = @(Get-Content (Join-Path $work 'calls.txt')).Count
        $payload = New-StopPayload 'test-writer' 'test-writer'
        $first = Invoke-Gate $work $payload $d
        $second = Invoke-Gate $work $payload $d
        $after = @(Get-Content (Join-Path $work 'calls.txt')).Count
        Add-Result "G16_${d}_duplicate_child_replays_verdict_without_rerunning" ($after -eq ($before + 1) -and $first.Out -eq $second.Out) "calls=$before->$after first=$($first.Out) second=$($second.Out)"

        $retry = Invoke-Gate $work ($payload -replace '"stop_hook_active":false', '"stop_hook_active":true') $d
        $afterRetry = @(Get-Content (Join-Path $work 'calls.txt')).Count
        Add-Result "G17_${d}_retry_has_its_own_once_only_phase" ($afterRetry -eq ($after + 1) -and $retry.Out -eq $first.Out) "calls=$after->$afterRetry"

        $payload = New-StopPayload 'implementer' 'implementer'
        $first = Invoke-Gate $work $payload $d
        $second = Invoke-Gate $work $payload $d
        Add-Result "G18_${d}_duplicate_block_is_not_replaced_by_empty_pass" ((Get-Prop $second.Json 'decision') -eq 'block' -and $first.Out -eq $second.Out) "second=$($second.Out)"

        $escapedReason = "quoted `"gate`"`nsecond line"
        $escapedOutput = @{ hookSpecificOutput = @{ decision='block'; reason=$escapedReason } } | ConvertTo-Json -Depth 4 -Compress
        $stubPath = Join-Path $work "implementer-stop.$(if ($d -eq 'sh') { 'sh' } else { 'ps1' })"
        $body = if ($d -eq 'sh') { "echo '$escapedOutput'" } else { "Write-Output '$escapedOutput'" }
        [IO.File]::WriteAllText($stubPath, $body, $utf8)
        $r = Invoke-Gate $work (New-StopPayload 'implementer' 'implementer') $d
        Add-Result "G19_${d}_quoted_multiline_reason_remains_valid_and_complete" `
            ((Get-Prop $r.Json 'reason').StartsWith($escapedReason) -and (Get-Prop $r.Json 'reason') -match 'restate your complete result' -and
             $r.Json.hookSpecificOutput.reason -eq $r.Json.reason) "out=$($r.Out)"
        $originalStub = if ($d -eq 'sh') { $stubs.implementer.Sh } else { $stubs.implementer.Ps }
        [IO.File]::WriteAllText($stubPath, $originalStub, $utf8)

        $r = Invoke-Gate $work ((New-StopPayload 'implementer' 'implementer') -replace '"stop_hook_active":false', '"stop_hook_active":"true"') $d
        Add-Result "G20_${d}_invalid_retry_flag_is_not_silently_coerced" ((Get-Prop $r.Json 'decision') -eq 'block' -and (Get-Prop $r.Json 'reason') -match 'JSON boolean') "out=$($r.Out)"

        $r = Invoke-Gate $work (New-StopPayload 'implementer' 'implementer' $false '"stopHookActive":true') $d
        Add-Result "G21_${d}_conflicting_retry_aliases_cannot_bypass_the_gate" ((Get-Prop $r.Json 'decision') -eq 'block' -and (Get-Prop $r.Json 'reason') -match 'conflicting aliases') "out=$($r.Out)"

        $badStub = Join-Path $work "refactorer-stop.$(if ($d -eq 'sh') { 'sh' } else { 'ps1' })"
        $badBody = if ($d -eq 'sh') { "echo '{invalid}'" } else { "Write-Output '{invalid}'" }
        [IO.File]::WriteAllText($badStub, $badBody, $utf8)
        $r = Invoke-Gate $work (New-StopPayload 'refactorer' 'refactorer') $d
        Add-Result "G22_${d}_exit_zero_with_invalid_json_is_not_a_pass" ((Get-Prop $r.Json 'decision') -eq 'block' -and (Get-Prop $r.Json 'reason') -match 'refactorer gate failed') "out=$($r.Out)"
        $originalBad = if ($d -eq 'sh') { $stubs.refactorer.Sh } else { $stubs.refactorer.Ps }
        [IO.File]::WriteAllText($badStub, $originalBad, $utf8)

        foreach ($nonWorker in @(@('Code Critic', 'Code Critic'), @('plugin:x', 'Plugin X'), @('Explore', 'Explore agent'))) {
            $r = Invoke-Gate $work (New-StopPayload $nonWorker[0] $nonWorker[1]) $d
            Add-Result "G23_${d}_nonworker_$($nonWorker[0])_is_left_alone" ($r.Out -eq '{}') "out=$($r.Out)"
        }

        $r = Invoke-Gate $work ((New-StopPayload 'implementer' 'implementer') -replace ',"stop_hook_active":false', '') $d
        Add-Result "G24_${d}_missing_phase_metadata_cannot_replay_a_stale_block" `
            ((Get-Prop $r.Json 'decision') -eq 'block' -and (Get-Prop $r.Json 'reason') -match 'receipt phase cannot be determined') "out=$($r.Out)"

        $r = Invoke-Gate $work (New-StopPayload 'implementer' 'implementer' $true) $d
        Add-Result "G25_${d}_a_block_on_an_active_retry_is_escalated_not_looped" `
            ($null -eq (Get-Prop $r.Json 'decision') -and (Get-Prop $r.Json 'additionalContext') -match 'remains BLOCKED on retry' -and
             (Get-Prop $r.Json 'additionalContext') -notmatch 'next final message replaces') "out=$($r.Out)"

        $r = Invoke-Gate $work (New-StopPayload 'Implementer' 'Implementer') $d
        Add-Result "G26_${d}_case_variant_of_worker_is_not_silently_ignored" `
            ((Get-Prop $r.Json 'decision') -eq 'block' -and (Get-Prop $r.Json 'reason') -match 'exact allowlist') "out=$($r.Out)"

        $dispatcherPath = Join-Path $work 'subagent-gate.py'
        $originalDispatcher = [IO.File]::ReadAllText($dispatcherPath)
        $fastDispatcher = [regex]::Replace($originalDispatcher, '(?m)^GATE_TIMEOUT_SECONDS = \d+$', 'GATE_TIMEOUT_SECONDS = 1')
        $timeoutGatePath = Join-Path $work "documenter-stop.$(if ($d -eq 'sh') { 'sh' } else { 'ps1' })"
        $originalTimeoutGate = [IO.File]::ReadAllText($timeoutGatePath)
        $timeoutGate = if ($d -eq 'sh') {
            'exec python -c "import time; time.sleep(5)"'
        } else {
            "Start-Sleep -Seconds 5; Write-Output '{}'"
        }
        try {
            [IO.File]::WriteAllText($dispatcherPath, $fastDispatcher, $utf8)
            [IO.File]::WriteAllText($timeoutGatePath, $timeoutGate, $utf8)
            $r = Invoke-Gate $work (New-StopPayload 'documenter' 'documenter') $d
        } finally {
            [IO.File]::WriteAllText($dispatcherPath, $originalDispatcher, $utf8)
            [IO.File]::WriteAllText($timeoutGatePath, $originalTimeoutGate, $utf8)
        }
        Add-Result "G27_${d}_an_inner_timeout_blocks_instead_of_passing" `
            ($fastDispatcher -ne $originalDispatcher -and (Get-Prop $r.Json 'decision') -eq 'block' -and
             (Get-Prop $r.Json 'reason') -match 'documenter gate failed.*timed out') "out=$($r.Out)"

        # The descendant helper inherits the gate's standard streams, records its
        # PID, outlives every elapsed limit below and only then writes a marker.
        $descendantHelperPath = Join-Path $work "descendant-$d.py"
        $pidPath = Join-Path $work "descendant-$d.pid"
        $markerPath = Join-Path $work "descendant-$d-late.marker"
        $helperContents = @'
import os
import time

with open(os.environ["AF586_DESCENDANT_PID_PATH"], "w", encoding="utf-8") as pid_file:
    pid_file.write(str(os.getpid()))
time.sleep(8)
with open(os.environ["AF586_DESCENDANT_MARKER_PATH"], "w", encoding="utf-8") as marker_file:
    marker_file.write("late")
'@
        [IO.File]::WriteAllText($descendantHelperPath, $helperContents, $utf8)
        $bashHelperPath = $descendantHelperPath.Replace('\', '/')
        $bashPython = $python.Replace('\', '/')
        $descendantGate = if ($d -eq 'sh') {
            "`"$bashPython`" `"$bashHelperPath`""
        } else {
            "& `"$python`" `"$descendantHelperPath`""
        }

        $dispatcherPath = Join-Path $work 'subagent-gate.py'
        $originalDispatcher = [IO.File]::ReadAllText($dispatcherPath)
        $treeDispatcher = [regex]::Replace($originalDispatcher, '(?m)^GATE_TIMEOUT_SECONDS = \d+$', 'GATE_TIMEOUT_SECONDS = 2')
        $timeoutGatePath = Join-Path $work "documenter-stop.$(if ($d -eq 'sh') { 'sh' } else { 'ps1' })"
        $originalTimeoutGate = [IO.File]::ReadAllText($timeoutGatePath)
        $env:AF586_DESCENDANT_PID_PATH = $pidPath
        $env:AF586_DESCENDANT_MARKER_PATH = $markerPath
        $descendantPid = 0
        $descendantAlive = $false
        $markerExists = $false
        $elapsedSeconds = 0.0
        $r = $null
        try {
            [IO.File]::WriteAllText($dispatcherPath, $treeDispatcher, $utf8)
            [IO.File]::WriteAllText($timeoutGatePath, $descendantGate, $utf8)
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-Gate $work (New-StopPayload 'documenter' 'documenter') $d
            $elapsedSeconds = $clock.Elapsed.TotalSeconds
            if (Test-Path -LiteralPath $pidPath) {
                [void][int]::TryParse((Get-Content -LiteralPath $pidPath -Raw).Trim(), [ref]$descendantPid)
            }
            if ($descendantPid -gt 0) {
                $descendantAlive = $null -ne (Get-Process -Id $descendantPid -ErrorAction SilentlyContinue)
            }
            # Only a descendant that survived would write the marker, at ~8 s.
            $remainingMs = [int](9500 - $clock.Elapsed.TotalMilliseconds)
            if ($remainingMs -gt 0) { Start-Sleep -Milliseconds $remainingMs }
            $markerExists = Test-Path -LiteralPath $markerPath
        } finally {
            if ($descendantPid -gt 0 -and $descendantPid -ne $PID -and
                $null -ne (Get-Process -Id $descendantPid -ErrorAction SilentlyContinue)) {
                Stop-Process -Id $descendantPid -Force -ErrorAction SilentlyContinue
            }
            Remove-Item Env:AF586_DESCENDANT_PID_PATH -ErrorAction SilentlyContinue
            Remove-Item Env:AF586_DESCENDANT_MARKER_PATH -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText($dispatcherPath, $originalDispatcher, $utf8)
            [IO.File]::WriteAllText($timeoutGatePath, $originalTimeoutGate, $utf8)
        }
        Add-Result "G28_${d}_timeout_terminates_descendant_without_pipe_drain" `
            ($treeDispatcher -ne $originalDispatcher -and $elapsedSeconds -le 6 -and
             (Get-Prop $r.Json 'decision') -eq 'block' -and
             (Get-Prop $r.Json 'reason') -match 'documenter gate failed.*timed out after 2 seconds' -and
             (Get-Prop $r.Json 'reason') -notmatch 'could not be verified' -and
             $descendantPid -gt 0 -and -not $descendantAlive -and -not $markerExists) `
            "elapsed=${elapsedSeconds}s descendantPid=$descendantPid alive=$descendantAlive marker=$markerExists out=$($r.Out)"

        $dispatcherPath = Join-Path $work 'subagent-gate.py'
        $originalDispatcher = [IO.File]::ReadAllText($dispatcherPath)
        $fastDispatcher = [regex]::Replace($originalDispatcher, '(?m)^GATE_TIMEOUT_SECONDS = \d+$', 'GATE_TIMEOUT_SECONDS = 2')
        $windowsHost = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT
        if ($windowsHost) {
            $killPattern = '(?ms)^def _kill_windows_process_tree\(proc: subprocess\.Popen\[bytes\]\) -> None:\r?\n.*?(?=^def _kill_posix_process_group)'
            $killStub = "def _kill_windows_process_tree(proc: subprocess.Popen[bytes]) -> None:`n    raise OSError('simulated process-tree termination failure')`n`n"
        } else {
            $killPattern = '(?ms)^def _kill_posix_process_group\(proc: subprocess\.Popen\[bytes\]\) -> None:\r?\n.*?(?=^def _kill_direct_process)'
            $killStub = "def _kill_posix_process_group(proc: subprocess.Popen[bytes]) -> None:`n    raise OSError('simulated process-tree termination failure')`n`n"
        }
        $failureDispatcher = [regex]::Replace($fastDispatcher, $killPattern, $killStub)
        $timeoutGatePath = Join-Path $work "documenter-stop.$(if ($d -eq 'sh') { 'sh' } else { 'ps1' })"
        $originalTimeoutGate = [IO.File]::ReadAllText($timeoutGatePath)
        $env:AF586_DESCENDANT_PID_PATH = $pidPath
        $env:AF586_DESCENDANT_MARKER_PATH = $markerPath
        Remove-Item -LiteralPath $pidPath -ErrorAction SilentlyContinue
        $survivorPid = 0
        $survivorAlive = $false
        $elapsedSeconds = 0.0
        $r = $null
        try {
            [IO.File]::WriteAllText($dispatcherPath, $failureDispatcher, $utf8)
            [IO.File]::WriteAllText($timeoutGatePath, $descendantGate, $utf8)
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-Gate $work (New-StopPayload 'documenter' 'documenter') $d
            $elapsedSeconds = $clock.Elapsed.TotalSeconds
            if (Test-Path -LiteralPath $pidPath) {
                [void][int]::TryParse((Get-Content -LiteralPath $pidPath -Raw).Trim(), [ref]$survivorPid)
            }
            if ($survivorPid -gt 0) {
                $survivorAlive = $null -ne (Get-Process -Id $survivorPid -ErrorAction SilentlyContinue)
            }
        } finally {
            if ($survivorPid -gt 0 -and $survivorPid -ne $PID -and
                $null -ne (Get-Process -Id $survivorPid -ErrorAction SilentlyContinue)) {
                Stop-Process -Id $survivorPid -Force -ErrorAction SilentlyContinue
            }
            Remove-Item Env:AF586_DESCENDANT_PID_PATH -ErrorAction SilentlyContinue
            Remove-Item Env:AF586_DESCENDANT_MARKER_PATH -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText($dispatcherPath, $originalDispatcher, $utf8)
            [IO.File]::WriteAllText($timeoutGatePath, $originalTimeoutGate, $utf8)
        }
        # The tree kill is stubbed out, so the descendant survives holding the
        # gate's streams; the verdict must still arrive without waiting for it.
        Add-Result "G29_${d}_failed_tree_termination_blocks_closed" `
            ($failureDispatcher -ne $fastDispatcher -and $elapsedSeconds -le 6 -and
             (Get-Prop $r.Json 'decision') -eq 'block' -and
             (Get-Prop $r.Json 'reason') -match 'process-tree termination could not be verified' -and
             $survivorPid -gt 0 -and $survivorAlive) `
            "elapsed=${elapsedSeconds}s survivorPid=$survivorPid alive=$survivorAlive out=$($r.Out)"

        # A gate that answers and exits while a background child still holds its
        # streams: the verdict is returned at once, not when the child exits.
        $passGatePath = Join-Path $work "test-writer-stop.$(if ($d -eq 'sh') { 'sh' } else { 'ps1' })"
        $originalPassGate = [IO.File]::ReadAllText($passGatePath)
        $backgroundGate = if ($d -eq 'sh') {
            "`"$bashPython`" `"$bashHelperPath`" &`necho '{`"systemMessage`":`"test-writer:Stop -- PASS`"}'`n"
        } else {
            "Start-Process -FilePath `"$python`" -ArgumentList '`"$descendantHelperPath`"' -NoNewWindow`nWrite-Output '{`"systemMessage`":`"test-writer:Stop -- PASS`"}'"
        }
        $env:AF586_DESCENDANT_PID_PATH = $pidPath
        $env:AF586_DESCENDANT_MARKER_PATH = $markerPath
        Remove-Item -LiteralPath $pidPath -ErrorAction SilentlyContinue
        $backgroundPid = 0
        $backgroundAlive = $false
        $elapsedSeconds = 0.0
        $r = $null
        try {
            [IO.File]::WriteAllText($passGatePath, $backgroundGate, $utf8)
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-Gate $work (New-StopPayload 'test-writer' 'test-writer') $d
            $elapsedSeconds = $clock.Elapsed.TotalSeconds
            while ($backgroundPid -le 0 -and $clock.Elapsed.TotalSeconds -lt 5) {
                if (Test-Path -LiteralPath $pidPath) {
                    [void][int]::TryParse("$(Get-Content -LiteralPath $pidPath -Raw -ErrorAction SilentlyContinue)".Trim(), [ref]$backgroundPid)
                }
                if ($backgroundPid -le 0) { Start-Sleep -Milliseconds 100 }
            }
            if ($backgroundPid -gt 0) {
                $backgroundAlive = $null -ne (Get-Process -Id $backgroundPid -ErrorAction SilentlyContinue)
            }
        } finally {
            if ($backgroundPid -gt 0 -and $backgroundPid -ne $PID -and
                $null -ne (Get-Process -Id $backgroundPid -ErrorAction SilentlyContinue)) {
                Stop-Process -Id $backgroundPid -Force -ErrorAction SilentlyContinue
            }
            Remove-Item Env:AF586_DESCENDANT_PID_PATH -ErrorAction SilentlyContinue
            Remove-Item Env:AF586_DESCENDANT_MARKER_PATH -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText($passGatePath, $originalPassGate, $utf8)
        }
        Add-Result "G30_${d}_a_finished_gate_is_not_held_by_a_background_child" `
            ($elapsedSeconds -le 5 -and (Get-Prop $r.Json 'systemMessage') -eq 'test-writer:Stop -- PASS' -and
             @($r.Json.PSObject.Properties).Count -eq 1 -and $backgroundPid -gt 0 -and $backgroundAlive) `
            "elapsed=${elapsedSeconds}s backgroundPid=$backgroundPid alive=$backgroundAlive out=$($r.Out)"
    }

    $hooks = Get-Content (Join-Path $ghDir 'hooks/agent-hooks.json') -Raw | ConvertFrom-Json
    $activePath = Join-Path $ghDir 'hooks/subagent-gate.json'
    $templatePath = Join-Path $ghDir 'hooks/subagent-gate.json.template'
    $registration = if (Test-Path -LiteralPath $activePath) { Get-Content -LiteralPath $activePath -Raw | ConvertFrom-Json } else { $null }
    $stopEntries = @()
    if ($null -ne $registration -and $null -ne $registration.PSObject.Properties['hooks'] -and
        $null -ne $registration.hooks.PSObject.Properties['subagentStop']) {
        $stopEntries = @($registration.hooks.subagentStop)
    }
    $dispatcherHook = if ($stopEntries.Count -gt 0) { $stopEntries[0] } else { $null }
    $hasExecField = $null -ne $dispatcherHook -and $null -ne $dispatcherHook.PSObject.Properties['exec']
    $hasArgsField = $null -ne $dispatcherHook -and $null -ne $dispatcherHook.PSObject.Properties['args']
    Add-Result 'R1_dispatcher_registration_is_active_and_uses_measured_command_fields' `
        ($null -ne $registration -and -not (Test-Path -LiteralPath $templatePath) -and
            (Get-Prop $registration 'version') -eq 1 -and $stopEntries.Count -eq 1 -and
            ($hooks | ConvertTo-Json -Depth 10) -notmatch 'subagent-gate' -and
            (Get-Prop $dispatcherHook 'type') -eq 'command' -and
            (Get-Prop $dispatcherHook 'bash') -eq 'python .github/hooks/scripts/subagent-gate.py' -and
            (Get-Prop $dispatcherHook 'powershell') -eq 'python .github\hooks\scripts\subagent-gate.py' -and
            [int](Get-Prop $dispatcherHook 'timeoutSec') -eq 300 -and
            -not $hasExecField -and -not $hasArgsField) `
        "active=$(Test-Path -LiteralPath $activePath) template=$(Test-Path -LiteralPath $templatePath) entries=$($stopEntries.Count) hook=$($dispatcherHook | ConvertTo-Json -Compress)"
    $dispatcherText = Get-Content (Join-Path $hookScripts 'subagent-gate.py') -Raw
    $innerTimeoutMatch = [regex]::Match($dispatcherText, '(?m)^GATE_TIMEOUT_SECONDS\s*=\s*(\d+)\s*$')
    $innerTimeout = if ($innerTimeoutMatch.Success) { [int]$innerTimeoutMatch.Groups[1].Value } else { 0 }
    $cleanupMatch = [regex]::Match($dispatcherText, '(?m)^PROCESS_TERMINATION_TIMEOUT_SECONDS\s*=\s*(\d+)\s*$')
    $cleanupTimeout = if ($cleanupMatch.Success) { [int]$cleanupMatch.Groups[1].Value } else { 0 }
    $hostTimeout = [int](Get-Prop $dispatcherHook 'timeoutSec')
    # Worst case: the inner deadline, then taskkill, the tree wait and the
    # direct-kill wait, each bounded by the cleanup timeout.
    $worstCase = $innerTimeout + 3 * $cleanupTimeout
    Add-Result 'R3_inner_timeout_is_60_seconds_with_host_headroom' `
        ($innerTimeout -eq 60 -and $cleanupTimeout -gt 0 -and $hostTimeout -eq 300 -and $hostTimeout -ge ($worstCase + 30)) `
        "inner=${innerTimeout}s cleanup=${cleanupTimeout}s worst=${worstCase}s host=${hostTimeout}s"

    $scoped = @(foreach ($role in 'implementer', 'test-writer', 'refactorer', 'documenter', 'compliance-checker') {
            $text = Get-Content (Join-Path $ghDir "agents/$role.agent.md") -Raw
            $front = [regex]::Match($text, '(?s)^---.*?\n---').Value
            if ($front -notmatch '(?m)^\s+SubagentStop:') { $role }
        })
    Add-Result 'R2_worker_frontmatter_is_retained_for_the_hybrid_path' ($scoped.Count -eq 0) "missing: $($scoped -join ', ')"

    # Single ownership: no role the dispatcher routes may also be routed by
    # another native registration, and the checker has exactly one owner.
    $rolesProbe = "import importlib.util, json, sys; sys.path.insert(0, sys.argv[1]); " +
        "spec = importlib.util.spec_from_file_location('subagent_gate', sys.argv[2]); " +
        "m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); print(json.dumps(sorted(m.ROLES)))"
    $rolesJson = & $python -c $rolesProbe $hookScripts (Join-Path $hookScripts 'subagent-gate.py')
    $dispatcherRoles = @(($rolesJson | ConvertFrom-Json) | ForEach-Object { $_ })
    $owners = @{}
    foreach ($role in $dispatcherRoles) { $owners[$role] = @('subagent-gate.json') }
    foreach ($file in Get-ChildItem -LiteralPath (Join-Path $ghDir 'hooks') -Filter '*.json' -File) {
        if ($file.Name -eq 'subagent-gate.json') { continue }
        $config = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
        if ($null -eq $config.PSObject.Properties['hooks']) { continue }
        $routed = @{}
        foreach ($hookEvent in $config.hooks.PSObject.Properties) {
            if ($hookEvent.Name -ne 'subagentStop' -and $hookEvent.Name -ne 'SubagentStop') { continue }
            foreach ($entry in @($hookEvent.Value)) {
                $entryJson = $entry | ConvertTo-Json -Depth 10 -Compress
                # A second registration of the dispatcher owns every role it routes.
                if ($entryJson -match 'subagent-gate\.py') { foreach ($dr in $dispatcherRoles) { $routed[$dr] = $true } }
                $matcher = Get-Prop $entry 'matcher'
                if ($matcher -is [string]) { foreach ($m in $matcher -split '\|') { if ($m.Trim()) { $routed[$m.Trim()] = $true } } }
                foreach ($m in [regex]::Matches($entryJson, '([A-Za-z][A-Za-z0-9-]*)-stop\.(?:ps1|sh)\b')) {
                    $routed[$m.Groups[1].Value] = $true
                }
            }
        }
        foreach ($role in $routed.Keys) { $owners[$role] = @($owners[$role]) + @($file.Name) | Where-Object { $_ } }
    }
    $shared = @($dispatcherRoles | Where-Object { @($owners[$_]).Count -gt 1 })
    $checkerOwners = @($owners['compliance-checker'])
    Add-Result 'R4_every_worker_role_has_exactly_one_native_owner' `
        ($dispatcherRoles.Count -gt 0 -and $shared.Count -eq 0 -and
         $checkerOwners.Count -eq 1 -and $checkerOwners[0] -eq 'compliance-checker.json') `
        "roles=$($dispatcherRoles -join ',') shared=$($shared -join ',') checkerOwners=$($checkerOwners -join ',')"

    $manifestLines = @(Get-Content -LiteralPath (Join-Path $ghDir '.af-manifest') |
            Where-Object { ($_ -replace '\s*\[[^\]]*\]\s*$', '').Trim() -eq 'hooks/subagent-gate.json' })
    Add-Result 'R5_manifest_ships_the_active_registration_once' ($manifestLines.Count -eq 1) "entries=$($manifestLines.Count)"
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output '===== workspace SubagentStop dispatcher tests (issue #586) ====='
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
