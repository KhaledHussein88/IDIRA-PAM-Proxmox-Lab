#Requires -Version 5.1
<#
.SYNOPSIS
    Standalone offline regression tests for the Proxmox restart helper.
    Run with powershell/pwsh -NoProfile -File Tests/Restart-LabVM.Regression.ps1.
#>
$ErrorActionPreference = 'Stop'
$modulePath = Join-Path (Join-Path $PSScriptRoot '..') 'Helpers/ProxmoxHelper.psm1'
$module = Import-Module $modulePath -Force -PassThru

# Replace Invoke-RestMethod only inside the imported module. All requests must
# match these fixtures, so the real module can be exercised without network I/O.
& $module {
    $script:TestCalls = @()
    $script:TestExitStatus = 'OK'
    $script:TestNoTask = $false
    $script:TestPostError = $false
    function script:Invoke-RestMethod {
        [CmdletBinding()]
        param($Method, $Uri, $Headers, $TimeoutSec, $Body, [switch]$SkipCertificateCheck)
        $script:TestCalls += [pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $Body }
        if ($Method -eq 'GET' -and $Uri -eq 'https://offline.invalid/api2/json/version') {
            return @{ data = @{ version = 'test' } }
        }
        if ($Method -eq 'POST' -and $Uri -match '^https://offline\.invalid/api2/json/nodes/test-node/qemu/123/status/(reboot|reset)$') {
            if ($script:TestPostError) { throw 'API refused restart' }
            if ($script:TestNoTask) { return @{ data = $null } }
            return @{ data = 'UPID:test-task' }
        }
        if ($Method -eq 'GET' -and $Uri -eq 'https://offline.invalid/api2/json/nodes/test-node/tasks/UPID:test-task/status') {
            return @{ data = @{ status = 'stopped'; exitstatus = $script:TestExitStatus } }
        }
        throw "Unexpected REST call: $Method $Uri"
    }
}

function Assert-True($Condition, [string]$Message) {
    if (-not $Condition) { throw "FAIL: $Message" }
}
function Reset-Fixture {
    & $module {
        $script:TestCalls = @()
        $script:TestExitStatus = 'OK'
        $script:TestNoTask = $false
        $script:TestPostError = $false
    }
}
function Get-Calls { & $module { $script:TestCalls } }
function Assert-Failure([scriptblock]$Action, [string]$Expected) {
    $failure = $null
    try { & $Action } catch { $failure = $_.Exception.Message }
    Assert-True ($failure -like "*$Expected*") "Expected failure '$Expected', got '$failure'"
}

try {
    Initialize-ProxmoxHelper -Config @{
        ApiUrl = 'https://offline.invalid/api2/json'; Node = 'test-node'
        TokenId = 'dummy@pve!test'; TokenSecret = 'not-a-real-secret'
        DiskStorage = 'test-disk'; IsoStorage = 'test-iso'; Bridge = 'test-bridge'
        IgnoreTlsErrors = $false
    }

    Reset-Fixture
    Restart-LabVM -Vmid 123
    $calls = @(Get-Calls)
    Assert-True ($calls.Count -eq 2) 'Graceful restart should POST then poll the task'
    Assert-True ($calls[0].Uri -like '*/status/reboot') 'Default must use reboot, not reset'
    Assert-True ($calls[0].Body.timeout -eq 300) 'Graceful shutdown must receive a 300-second timeout'
    Assert-True ($calls[1].Method -eq 'GET' -and $calls[1].Uri -like '*/tasks/UPID:test-task/status') 'Must wait for returned task'
    Write-Host 'PASS: graceful restart and task polling'

    Reset-Fixture
    Restart-LabVM -Vmid 123 -Hard
    $calls = @(Get-Calls)
    Assert-True ($calls.Count -eq 2 -and $calls[0].Uri -like '*/status/reset') 'Explicit -Hard should use reset and poll its task'
    Assert-True ($null -eq $calls[0].Body) 'Reset must not send a reboot-only timeout'
    Write-Host 'PASS: explicit hard reset'

    Reset-Fixture
    & $module { $script:TestExitStatus = 'shutdown timed out' }
    Assert-Failure { Restart-LabVM -Vmid 123 } 'shutdown timed out'
    $calls = @(Get-Calls)
    Assert-True ($calls.Count -eq 2 -and $calls[0].Uri -like '*/status/reboot') 'Failed task must not fall back to reset'
    Write-Host 'PASS: task failure propagates without hard reset'

    Reset-Fixture
    & $module { $script:TestPostError = $true }
    Assert-Failure { Restart-LabVM -Vmid 123 } 'API refused restart'
    $calls = @(Get-Calls)
    Assert-True ($calls.Count -eq 1 -and $calls[0].Uri -like '*/status/reboot') 'API error must not fall back to reset'
    Write-Host 'PASS: REST failure propagates without hard reset'

    Reset-Fixture
    & $module { $script:TestNoTask = $true }
    Assert-Failure { Restart-LabVM -Vmid 123 } 'returned no task UPID'
    $calls = @(Get-Calls)
    Assert-True ($calls.Count -eq 1 -and $calls[0].Uri -like '*/status/reboot') 'Missing task must fail without further power operations'
    Write-Host 'PASS: missing task is not reported as success'
    # Exercise the PSM installer's actual RDS-reboot branch without running
    # the rest of the installer, sleeping, or querying the guest agent.
    Reset-Fixture
    $psmScript = Join-Path (Join-Path $PSScriptRoot '..') 'Scripts/09-InstallPSM.ps1'
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($psmScript, [ref]$tokens, [ref]$errors)
    Assert-True ($errors.Count -eq 0) 'PSM script must parse'
    $rdBranch = $ast.Find({ param($node)
        $node -is [System.Management.Automation.Language.IfStatementAst] -and
        $node.Clauses[0].Item1.Extent.Text -eq '$rdsCheck.ExitCode -eq 2'
    }, $false)
    Assert-True ($null -ne $rdBranch) 'Expected RDS reboot branch was not found'
    & {
        $rdsCheck = [pscustomobject]@{ ExitCode = 2 }
        $psmVmid = 123
        function Start-Sleep { param($Seconds) }
        function Wait-LabVMReady { param($Vmid, $TimeoutSeconds) Assert-True ($Vmid -eq 123) 'PSM readiness VM ID mismatch' }
        & ([scriptblock]::Create($rdBranch.Extent.Text))
    }
    $calls = @(Get-Calls)
    Assert-True ($calls.Count -eq 2 -and $calls[0].Uri -like '*/status/reboot') 'PSM RDS installation must request graceful reboot'
    Write-Host 'PASS: actual PSM RDS reboot branch uses graceful restart'
    Write-Host 'All six restart regression tests passed.' -ForegroundColor Green
} finally {
    Remove-Module $module.Name -Force
}
