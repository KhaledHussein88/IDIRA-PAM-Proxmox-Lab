<#
.SYNOPSIS
    Create and install a Windows Server base template VM on Proxmox VE with a fully
    unattended install. Uses IMAPI2 (built-in Windows COM) to create the autounattend
    ISO locally, then uploads it to Proxmox storage - no oscdimg needed.
.NOTES
    Ported from the VMware Workstation version. Key differences:
    - VM identity is a numeric vmid on a Proxmox node, not a local .vmx path.
    - "Is it up / what's its IP" goes through the QEMU Guest Agent instead of VIX/VGAuth.
    - VMware Tools -> QEMU Guest Agent, installed from virtio-win.iso the same way
      VMware Tools used to be installed from its own ISO (see Templates/unattend-base.xml).
    - Disk is still SATA and NIC is still e1000, on purpose: Windows Setup needs zero
      injected drivers this way, exactly like the VMware version.
#>

param(
    [string]$ConfigPath = "$PSScriptRoot\..\Config\LabConfig.psd1"
)

$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot\..\Helpers\ProxmoxHelper.psm1" -Force
Import-Module "$PSScriptRoot\..\Helpers\RemotingHelper.psm1" -Force
$Config = Import-PowerShellDataFile $ConfigPath
Initialize-ProxmoxHelper -Config $Config.Proxmox

$templateName = $Config.Proxmox.TemplateName

Write-Host ("=" * 60) -ForegroundColor Cyan
Write-Host "Creating Base Template VM: $templateName" -ForegroundColor Cyan
Write-Host ("=" * 60) -ForegroundColor Cyan

# ================================================================
# Helper: create a small ISO from a folder using IMAPI2 (no oscdimg needed)
# Runs on the Windows machine executing this script - not on Proxmox itself.
# ================================================================
function New-IsoFromFolder {
    param(
        [string]$SourceFolder,
        [string]$OutputIso,
        [string]$VolumeName = "AUTOUNATTEND"
    )

    if (-not ('Imapi2Helper' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

public static class Imapi2Helper {
    public static void WriteIsoStream(object imageStream, string outputPath) {
        IStream stream = (IStream)imageStream;
        using (var fs = File.Create(outputPath)) {
            var buffer = new byte[65536];
            var pRead = Marshal.AllocHGlobal(sizeof(int));
            try {
                while (true) {
                    stream.Read(buffer, buffer.Length, pRead);
                    int n = Marshal.ReadInt32(pRead);
                    if (n == 0) break;
                    fs.Write(buffer, 0, n);
                }
            } finally {
                Marshal.FreeHGlobal(pRead);
            }
        }
    }
}
"@ -Language CSharp
    }

    $fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
    $fsi.FileSystemsToCreate = 3
    $fsi.VolumeName = $VolumeName
    $fsi.Root.AddTreeWithNamedStreams($SourceFolder, $false)

    $image = $fsi.CreateResultImage()
    [Imapi2Helper]::WriteIsoStream($image.ImageStream, $OutputIso)

    $sizeMB = [math]::Round((Get-Item $OutputIso).Length / 1MB, 2)
    Write-Host "  Created ISO: $OutputIso ($sizeMB MB)" -ForegroundColor Green
}

function Wait-ForLabWinRM {
    param(
        [Parameter(Mandatory)][string]$ComputerName,
        [Parameter(Mandatory)][string]$Username,
        [Parameter(Mandatory)][string]$Password,
        [int]$TimeoutSeconds = 1800
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastError = $null

    while ((Get-Date) -lt $deadline) {
        try {
            $session = New-LabSession -ComputerName $ComputerName -Username $Username -Password $Password
            if ($session) { return $session }
        } catch {
            $lastError = $_.Exception.Message
        }
        Start-Sleep -Seconds 15
    }

    throw "WinRM did not become ready on $ComputerName within $TimeoutSeconds seconds. Last error: $lastError"
}

function Install-QemuGuestAgentRemote {
    <#
    .SYNOPSIS
        WinRM-based fallback/verification install of QEMU Guest Agent. Belt-and-suspenders
        alongside the FirstLogonCommand-driven install baked into the autounattend ISO
        (Templates/unattend-base.xml, Order 4) - same redundancy pattern the VMware
        version used for VMware Tools.
    #>
    param(
        [Parameter(Mandatory)][System.Management.Automation.Runspaces.PSSession]$Session
    )

    Invoke-LabRemoteScript -Session $Session -ScriptBlock {
        $ErrorActionPreference = 'Stop'
        $log = 'C:\Windows\Temp\QemuGuestAgentInstall.log'
        Set-Content -Path $log -Value "QEMU Guest Agent remote install started: $(Get-Date)" -Encoding UTF8

        function Write-ToolsLog { param([string]$Message) Add-Content -Path $log -Value $Message }

        function Test-QemuGuestAgentInstalled {
            $svc = Get-Service -Name 'QEMU-GA' -ErrorAction SilentlyContinue
            return [bool]$svc
        }

        function Get-QgaInstallerPath {
            $cdDisks = @(Get-CimInstance Win32_LogicalDisk -Filter "DriveType = 5" -ErrorAction SilentlyContinue)
            $letters = @($cdDisks | Select-Object -ExpandProperty DeviceID) + @('D:', 'E:', 'F:', 'G:', 'H:', 'I:', 'J:')

            foreach ($drive in ($letters | Where-Object { $_ } | Select-Object -Unique)) {
                if ((Test-Path "$drive\sources\install.wim") -or (Test-Path "$drive\sources\install.esd")) {
                    continue
                }
                foreach ($candidate in @(
                    "$drive\guest-agent\qemu-ga-x86_64.msi",
                    "$drive\guest-agent\qemu-ga-x86.msi"
                )) {
                    if (Test-Path $candidate) { return $candidate }
                }
            }
            return $null
        }

        if (Test-QemuGuestAgentInstalled) {
            Write-ToolsLog 'QEMU Guest Agent already installed.'
            return
        }

        $installerPath = $null
        for ($attempt = 1; $attempt -le 24 -and -not $installerPath; $attempt++) {
            $installerPath = Get-QgaInstallerPath
            if (-not $installerPath) {
                Write-ToolsLog "Attempt $attempt/24: QGA installer not visible yet. Waiting 15 seconds."
                Start-Sleep -Seconds 15
            }
        }

        if (-not $installerPath) {
            throw 'No QEMU Guest Agent installer found after waiting for CD-ROM enumeration.'
        }

        Write-ToolsLog "Installing from: $installerPath"
        $proc = Start-Process -FilePath 'msiexec.exe' `
            -ArgumentList '/i', "`"$installerPath`"", '/qn', 'REBOOT=ReallySuppress' `
            -Wait -NoNewWindow -PassThru
        Write-ToolsLog "ExitCode: $($proc.ExitCode)"

        if ($proc.ExitCode -notin 0, 3010, 1641) {
            throw "Unexpected exit code from QEMU Guest Agent installer: $($proc.ExitCode)"
        }

        Start-Service -Name 'QEMU-GA' -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 10

        if (-not (Test-QemuGuestAgentInstalled)) {
            throw 'Installer exited successfully, but QEMU Guest Agent service was not found after install.'
        }
        Write-ToolsLog 'QEMU Guest Agent install verified.'
    }
}

# ================================================================
# Resolve paths up front
# ================================================================
$templateFolder = $Config.Proxmox.TemplateFolder
$isoSourceDir = Join-Path $templateFolder "unattend_iso"
$autounattendPath = Join-Path $isoSourceDir "autounattend.xml"
$qgaInstallScriptPath = Join-Path $isoSourceDir "Install-QemuGuestAgent.ps1"
$unattendIso = Join-Path $templateFolder "unattend.iso"

if (-not (Test-Path $templateFolder)) {
    New-Item -Path $templateFolder -ItemType Directory -Force | Out-Null
}

# Early exit: CleanInstall snapshot already exists - nothing left to do
$existingVM = Get-LabVMByName -VMName $templateName
if ($existingVM) {
    $snaps = (Invoke-ProxmoxAPI -Method GET -Path "/nodes/$($Config.Proxmox.Node)/qemu/$($existingVM.vmid)/snapshot").data
    if ($snaps | Where-Object { $_.name -eq 'CleanInstall' }) {
        Write-Host "`nCleanInstall snapshot already exists - template is ready!" -ForegroundColor Green
        Write-Host "  VM: $templateName (vmid $($existingVM.vmid))" -ForegroundColor Green
        return
    }
}

# ================================================================
# Step 1: Build autounattend ISO and upload media to Proxmox storage
# ================================================================
Write-Host "`n[Step 1] Building autounattend ISO..." -ForegroundColor Yellow

$qgaInstallScript = @'
$ErrorActionPreference = 'Stop'
$log = 'C:\Windows\Temp\QemuGuestAgentInstall.log'
Set-Content -Path $log -Value "QEMU Guest Agent install started: $(Get-Date)" -Encoding UTF8

function Write-ToolsLog { param([string]$Message) Add-Content -Path $log -Value $Message }

function Test-QemuGuestAgentInstalled {
    $svc = Get-Service -Name 'QEMU-GA' -ErrorAction SilentlyContinue
    return [bool]$svc
}

function Register-QgaRetryTask {
    $taskName = 'InstallQemuGuestAgentRetry'
    $localScript = 'C:\Windows\Temp\Install-QemuGuestAgent-Retry.ps1'
    if ($PSCommandPath -and ($PSCommandPath -ne $localScript)) {
        Copy-Item -Path $PSCommandPath -Destination $localScript -Force
    }
    & schtasks.exe /Query /TN $taskName 2>$null
    if ($LASTEXITCODE -ne 0) {
        $taskCommand = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$localScript`""
        & schtasks.exe /Create /TN $taskName /SC MINUTE /MO 5 /TR $taskCommand /RU SYSTEM /RL HIGHEST /F | Out-Null
        Write-ToolsLog "Registered scheduled task '$taskName' to retry every 5 minutes."
    }
    & schtasks.exe /Run /TN $taskName | Out-Null
}

function Unregister-QgaRetryTask {
    $taskName = 'InstallQemuGuestAgentRetry'
    & schtasks.exe /Query /TN $taskName 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { & schtasks.exe /Delete /TN $taskName /F | Out-Null }
}

function Get-QgaInstallerPath {
    $cdDisks = @(Get-CimInstance Win32_LogicalDisk -Filter "DriveType = 5" -ErrorAction SilentlyContinue)
    $letters = @($cdDisks | Select-Object -ExpandProperty DeviceID) + @('D:','E:','F:','G:','H:','I:','J:')

    foreach ($drive in ($letters | Where-Object { $_ } | Select-Object -Unique)) {
        if ((Test-Path "$drive\sources\install.wim") -or (Test-Path "$drive\sources\install.esd")) {
            Write-ToolsLog "Skipping $drive because it looks like Windows install media."
            continue
        }
        foreach ($candidate in @(
            "$drive\guest-agent\qemu-ga-x86_64.msi",
            "$drive\guest-agent\qemu-ga-x86.msi"
        )) {
            if (Test-Path $candidate) { return $candidate }
        }
    }
    return $null
}

Register-QgaRetryTask

if (Test-QemuGuestAgentInstalled) {
    Write-ToolsLog 'QEMU Guest Agent already installed.'
    Unregister-QgaRetryTask
    exit 0
}

$installerPath = $null
for ($attempt = 1; $attempt -le 24 -and -not $installerPath; $attempt++) {
    $installerPath = Get-QgaInstallerPath
    if (-not $installerPath) {
        Write-ToolsLog "Attempt $attempt/24: QGA installer not visible yet. Waiting 15 seconds."
        Start-Sleep -Seconds 15
    }
}

if (-not $installerPath) {
    Write-ToolsLog 'No QEMU Guest Agent installer found after waiting for CD-ROM enumeration.'
    exit 1
}

Write-ToolsLog "Installing from: $installerPath"

try {
    $proc = Start-Process -FilePath 'msiexec.exe' `
        -ArgumentList '/i', "`"$installerPath`"", '/qn', 'REBOOT=ReallySuppress' `
        -Wait -NoNewWindow -PassThru
    Write-ToolsLog "ExitCode: $($proc.ExitCode)"

    if ($proc.ExitCode -in 0, 3010, 1641) {
        Start-Service -Name 'QEMU-GA' -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 10
        if (Test-QemuGuestAgentInstalled) {
            Write-ToolsLog 'QEMU Guest Agent install verified.'
            Unregister-QgaRetryTask
        } else {
            Write-ToolsLog 'Installer exited successfully, but service was not found. Scheduled task will retry.'
            exit 1
        }
    } else {
        Write-ToolsLog "Unexpected exit code from QEMU Guest Agent installer: $($proc.ExitCode)"
        exit $proc.ExitCode
    }
} catch {
    Write-ToolsLog "Installation failed: $($_.Exception.Message)"
    exit 1
}
'@

$expectedHash = [System.BitConverter]::ToString(
    [System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.Encoding]::UTF8.GetBytes($qgaInstallScript))
).Replace('-', '')
$currentHash = if (Test-Path $qgaInstallScriptPath) { (Get-FileHash -Path $qgaInstallScriptPath -Algorithm SHA256).Hash } else { $null }
$needIsoBuild = (-not (Test-Path $autounattendPath)) -or (-not (Test-Path $qgaInstallScriptPath)) -or ($currentHash -ne $expectedHash)

if (-not (Test-Path $isoSourceDir)) {
    New-Item -Path $isoSourceDir -ItemType Directory -Force | Out-Null
}

$unattendContent = Get-Content "$PSScriptRoot\..\Templates\unattend-base.xml" -Raw
$unattendContent = $unattendContent.Replace('YOURNAME', $templateName)
$unattendContent = $unattendContent.Replace('YOURPASSWORD', $Config.LocalAdmin.Password)

$utf8NoBom = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllText($autounattendPath, $unattendContent, $utf8NoBom)
[System.IO.File]::WriteAllText($qgaInstallScriptPath, $qgaInstallScript, $utf8NoBom)

if ($needIsoBuild) {
    New-IsoFromFolder -SourceFolder $isoSourceDir -OutputIso $unattendIso
} else {
    Write-Host "  Autounattend ISO already matches the current template files." -ForegroundColor DarkGray
}

Write-Host "  Uploading install media to Proxmox storage '$($Config.Proxmox.IsoStorage)'..." -ForegroundColor Cyan
$installIsoVolId  = Import-ProxmoxISO -LocalIsoPath $Config.ISOs.WindowsServer
$virtioIsoVolId   = Import-ProxmoxISO -LocalIsoPath $Config.ISOs.VirtioWin
$unattendIsoVolId = Import-ProxmoxISO -LocalIsoPath $unattendIso -Storage $Config.Proxmox.IsoStorage

# ================================================================
# Step 2: Create the VM (no-op if it already exists)
# ================================================================
Write-Host "`n[Step 2] Creating template VM..." -ForegroundColor Yellow

$vmid = New-LabVM -VMName $templateName `
    -CPUs 2 -MemoryMB 4096 -DiskGB 60 `
    -InstallIsoVolId $installIsoVolId `
    -UnattendIsoVolId $unattendIsoVolId `
    -GuestOSType "win11"

# Attach virtio-win.iso (QEMU Guest Agent installer) as a third CD-ROM
Set-LabVMCDRom -Vmid $vmid -IdeSlot "ide1" -IsoVolId $virtioIsoVolId
Write-Host "  virtio-win ISO attached (ide1) for QEMU Guest Agent install." -ForegroundColor Green

# ================================================================
# Step 3: Start VM - Windows installs fully unattended
# ================================================================
Write-Host "`n[Step 3] Starting VM for unattended Windows installation..." -ForegroundColor Yellow
Write-Host "  Windows will install automatically (15-30 min)." -ForegroundColor DarkGray

Start-LabVM -Vmid $vmid

Write-Host "`nWaiting for QEMU Guest Agent (installed via FirstLogonCommands during OOBE)..." -ForegroundColor Cyan
Wait-LabVMReady -Vmid $vmid -TimeoutSeconds 3600

$vmIp = Get-LabVMIPAddress -Vmid $vmid -TimeoutSeconds 300
if (-not $vmIp) {
    throw "Template VM did not report an IP via Guest Agent."
}

Write-Host "`nWaiting for WinRM to become available on $vmIp..." -ForegroundColor Cyan
$session = $null
try {
    $session = Wait-ForLabWinRM -ComputerName $vmIp `
        -Username $Config.LocalAdmin.Username `
        -Password $Config.LocalAdmin.Password `
        -TimeoutSeconds 1800

    Write-Host "  WinRM ready on $vmIp" -ForegroundColor Green

    Write-Host "`nVerifying QEMU Guest Agent via WinRM (fallback path)..." -ForegroundColor Cyan
    Install-QemuGuestAgentRemote -Session $session

    # ================================================================
    # Step 4: Post-install hardening and lab prep
    # ================================================================
    Write-Host "`n[Step 4] Configuring template..." -ForegroundColor Yellow

    $postInstallScript = @'
$ErrorActionPreference = 'SilentlyContinue'

Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name "fDenyTSConnections" -Value 0
Enable-NetFirewallRule -DisplayGroup "Remote Desktop"

Enable-PSRemoting -Force -SkipNetworkProfileCheck
winrm quickconfig -q

Get-NetConnectionProfile | Set-NetConnectionProfile -NetworkCategory Private

Stop-Service wuauserv -Force -ErrorAction SilentlyContinue
Set-Service wuauserv -StartupType Disabled

Get-ScheduledTask -TaskName ServerManager -ErrorAction SilentlyContinue | Disable-ScheduledTask

$AdminKey = "HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\{A509B1A7-37EF-4b3f-8CFC-4F3A74704073}"
$UserKey  = "HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\{A509B1A8-37EF-4b3f-8CFC-4F3A74704073}"
Set-ItemProperty -Path $AdminKey -Name "IsInstalled" -Value 0 -ErrorAction SilentlyContinue
Set-ItemProperty -Path $UserKey  -Name "IsInstalled" -Value 0 -ErrorAction SilentlyContinue

Set-ExecutionPolicy RemoteSigned -Force -ErrorAction SilentlyContinue

New-Item -Path "C:\LabSetup"         -ItemType Directory -Force | Out-Null
New-Item -Path "C:\LabSetup\Logs"    -ItemType Directory -Force | Out-Null
New-Item -Path "C:\LabSetup\Scripts" -ItemType Directory -Force | Out-Null
New-Item -Path "C:\CyberArkInstall"  -ItemType Directory -Force | Out-Null

Write-Host "Template configuration complete"
'@

    Invoke-LabRemoteScript -Session $session -ScriptBlock ([scriptblock]::Create($postInstallScript))

} finally {
    if ($session) {
        Remove-PSSession -Session $session -ErrorAction SilentlyContinue
    }
}

Write-Host "`nWindows installation, Guest Agent setup, and template config complete!" -ForegroundColor Green

# ================================================================
# Step 5: Shutdown, eject ISOs, snapshot
# ================================================================
Write-Host "`n[Step 5] Creating CleanInstall snapshot..." -ForegroundColor Yellow

Stop-LabVM -Vmid $vmid
Start-Sleep -Seconds 15

Set-LabVMCDRom -Vmid $vmid -IdeSlot "ide1" -IsoVolId $null
Set-LabVMCDRom -Vmid $vmid -IdeSlot "ide2" -IsoVolId $null
Set-LabVMCDRom -Vmid $vmid -IdeSlot "ide3" -IsoVolId $null
Write-Host "  All install media ejected." -ForegroundColor Green

New-LabVMSnapshot -Vmid $vmid -SnapshotName "CleanInstall"

Write-Host "`n$("=" * 60)" -ForegroundColor Green
Write-Host "Template VM ready!" -ForegroundColor Green
Write-Host "  VM:       $templateName (vmid $vmid)" -ForegroundColor Green
Write-Host "  Snapshot: CleanInstall" -ForegroundColor Green
Write-Host ("=" * 60) -ForegroundColor Green
