<#
.SYNOPSIS
    Destroy the entire CyberArk lab environment
#>

param(
    [string]$ConfigPath = "$PSScriptRoot\..\Config\LabConfig.psd1",
    [switch]$Force,
    [switch]$IncludeTemplate
)

$Config = Import-PowerShellDataFile $ConfigPath

Import-Module "$PSScriptRoot\..\Helpers\ProxmoxHelper.psm1" -Force
Initialize-ProxmoxHelper -Config $Config.Proxmox

if (-not $Force) {
    Write-Host "WARNING: This will destroy ALL lab VMs!" -ForegroundColor Red
    Write-Host "VMs to destroy: $(($Config.VMs.Name) -join ', ')" -ForegroundColor Yellow
    $confirm = Read-Host "Type 'DESTROY' to confirm"
    if ($confirm -ne 'DESTROY') {
        Write-Host "Aborted." -ForegroundColor Yellow
        return
    }
}

# Stop and delete all VMs
foreach ($vm in $Config.VMs) {
    $existing = Get-LabVMByName -VMName $vm.Name

    if ($existing) {
        Write-Host "Destroying: $($vm.Name) (vmid $($existing.vmid))" -ForegroundColor Red
        Remove-LabVM -Vmid ([int]$existing.vmid) -Force
        Write-Host "  Deleted: $($vm.Name)" -ForegroundColor DarkRed
    }
}

if ($IncludeTemplate) {
    $templateVM = Get-LabVMByName -VMName $Config.Proxmox.TemplateName
    if ($templateVM) {
        Write-Host "Destroying template VM..." -ForegroundColor Red
        Remove-LabVM -Vmid ([int]$templateVM.vmid) -Force
    }
}

# Clean up config files
Remove-Item "$PSScriptRoot\..\Config\DeployedVMs.xml" -Force -ErrorAction SilentlyContinue

Write-Host "`nLab environment destroyed." -ForegroundColor Red
