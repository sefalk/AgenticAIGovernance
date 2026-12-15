# Compliance-checker exit gate (issue #286).
#
# Thin dialect wrapper (issue #287). The gate -- a report quoting `path:line`
# with no read_file call behind it is blocked -- lives in
# compliance-checker-stop.py. Everything here is interpreter resolution and
# stdin marshalling.

param([ValidateSet('auto', 'local-only', 'native-only')][string]$Mode = 'auto')

$ErrorActionPreference = 'SilentlyContinue'

. "$PSScriptRoot/_common.ps1"

$raw = Read-AfStdin
$core = Join-Path $PSScriptRoot 'compliance-checker-stop.py'

if (-not $AfPython -or -not (Test-Path $core)) {
    if ($Mode -eq 'native-only') {
        [Console]::Error.WriteLine('compliance-checker:Stop -- read check not measurable (Python or hook core missing)')
        Write-Output '{}'
        exit 0
    }
    # Unmeasured, said out loud: silence would read as a verified report.
    Write-Output (@{ systemMessage = 'compliance-checker:Stop -- read check not measurable (no Python interpreter or compliance-checker-stop.py missing); quotations are unverified, not verified' } | ConvertTo-Json -Compress)
    exit 0
}

$arguments = @($core)
if ($Mode -ne 'auto') { $arguments += "--$Mode" }
$raw | & $AfPython @arguments
exit 0
