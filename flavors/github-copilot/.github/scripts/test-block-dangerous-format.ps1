# PowerShell format operators are not Git flags (#603).
$ErrorActionPreference = 'Stop'
$hooks = Join-Path $PSScriptRoot '..\hooks\scripts'
$AfLazyPython = $true
. (Join-Path $hooks '_common.ps1')
. (Join-Path $hooks 'block-dangerous.ps1') -AfLibrary

function Assert-Classification {
    param([string]$Name, [string]$Command, [bool]$Denied)
    $inputData = [pscustomobject]@{
        tool_name = 'powershell'
        tool_input = [pscustomobject]@{ command = $Command }
    }
    $result = Invoke-AfBlockDangerousPolicy -InputData $inputData -BranchResolver { 'agent/603-format-push' }
    if (-not $result.Output -or (($result.Decision -eq 'deny') -ne $Denied)) {
        throw "$Name -- unexpected classification: $($result.Output)"
    }
    Write-Output "PASS $Name"
}

Assert-Classification 'formatted refspec' `
    'git -C C:\repo push origin ("{0}:{0}" -f $branchRef)' $false
Assert-Classification 'nested formatted refspec' `
    'git -C C:\repo push origin (("{0}" -f $branchRef))' $false
Assert-Classification 'force flag plus format operator' `
    'git -C C:\repo push -f origin ("{0}:{0}" -f $branchRef)' $true
Assert-Classification 'long force flag plus format operator' `
    'git -C C:\repo push --force origin ("{0}:{0}" -f $branchRef)' $true
Assert-Classification 'force-with-lease plus format operator' `
    'git -C C:\repo push --force-with-lease origin ("{0}:{0}" -f $branchRef)' $true
Assert-Classification 'protected target plus format operator' `
    'git -C C:\repo push origin main ("{0}" -f $branchRef)' $true
Assert-Classification 'nested executable force push' `
    'git -C C:\repo push origin ("{0}" -f $(git push -f origin agent/603-format-push))' $true
Assert-Classification 'malformed format expression retains conservative denial' `
    'git -C C:\repo push origin ("{0}" -f $branchRef' $true
