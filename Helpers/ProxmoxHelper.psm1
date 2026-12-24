#Requires -Version 5.1

<#
.SYNOPSIS
    Proxmox VE automation helper using the REST API + QEMU Guest Agent.
.DESCRIPTION
    Replaces VMwareHelper.psm1 for lab automation running on Proxmox VE.
    - VM lifecycle (create/clone/start/stop/snapshot) goes through the PVE REST API.
    - "Is the VM up / what's its IP / run this script inside it" goes through the
      QEMU Guest Agent (agent must be installed in the guest - see Install-QemuGuestAgentRemote
      pattern in 01-CreateBaseVM.ps1, analogous to how VMware Tools was installed before).
    - Function names intentionally match VMwareHelper.psm1 where the concept carries over
      (Start-LabVM, Stop-LabVM, New-LabVMSnapshot, etc.) but they now take a -Vmid (int)
      instead of a -VMXPath (string), since Proxmox has no VMX file - the VM is identified
      by its numeric ID on a given node.
.NOTES
    Auth: API token only (Authorization: PVEAPIToken=user@realm!tokenid=secret).
    Requires the token to have PVEVMAdmin (or similar) on the target VMs/pool.
#>

$Script:ProxmoxConfig = $null
$Script:AuthHeader    = $null

function Initialize-ProxmoxHelper {
    <#
    .SYNOPSIS
        Configure API endpoint/auth and verify connectivity.
    .EXAMPLE
        Initialize-ProxmoxHelper -Config $Config.Proxmox
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Config
    )

    foreach ($required in @('ApiUrl', 'Node', 'TokenId', 'TokenSecret', 'DiskStorage', 'IsoStorage', 'Bridge')) {
        if (-not $Config.ContainsKey($required) -or [string]::IsNullOrWhiteSpace($Config[$required])) {
            throw "Proxmox config is missing required key '$required'."
        }
    }

    $Script:ProxmoxConfig = $Config
    $Script:AuthHeader    = "PVEAPIToken=$($Config.TokenId)=$($Config.TokenSecret)"

    # PS5.1's ServicePointManager needs a global bypass; PS7+ uses -SkipCertificateCheck per-call instead.
    if ($Config.IgnoreTlsErrors -and $PSVersionTable.PSVersion.Major -lt 6) {
        if (-not ('TrustAllCertsPolicy' -as [type])) {
            Add-Type -TypeDefinition @"
using System.Net;
using System.Net.Security;
public static class TrustAllCertsPolicy {
    public static void Ignore() {
        ServicePointManager.ServerCertificateValidationCallback = delegate { return true; };
    }
}
"@ -Language CSharp
        }
        [TrustAllCertsPolicy]::Ignore()
    }

    $version = Invoke-ProxmoxAPI -Method GET -Path "/version"
    Write-Host "Connected to Proxmox VE $($version.data.version) (node: $($Config.Node))" -ForegroundColor Green
}

function Invoke-ProxmoxAPI {
    <#
    .SYNOPSIS
        Low-level REST call against the PVE API. Body is form-encoded (PVE's native expectation).
    #>
    [CmdletBinding()]
    param(
        [ValidateSet("GET", "POST", "PUT", "DELETE")]
        [string]$Method = "GET",
        [Parameter(Mandatory)][string]$Path,
        [hashtable]$Body = $null,
        [int]$TimeoutSeconds = 60
    )

    if (-not $Script:ProxmoxConfig) {
        throw "ProxmoxHelper not initialized. Call Initialize-ProxmoxHelper first."
    }

    $uri = "$($Script:ProxmoxConfig.ApiUrl)$Path"
    $params = @{
        Method     = $Method
        Uri        = $uri
        Headers    = @{ Authorization = $Script:AuthHeader }
        TimeoutSec = $TimeoutSeconds
        ErrorAction = 'Stop'
    }
    if ($Body) { $params.Body = $Body }
    if ($PSVersionTable.PSVersion.Major -ge 6 -and $Script:ProxmoxConfig.IgnoreTlsErrors) {
        $params.SkipCertificateCheck = $true
    }

    try {
        return Invoke-RestMethod @params
    } catch {
        $detail = $_.Exception.Message
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $detail = $_.ErrorDetails.Message }
        throw "Proxmox API $Method $Path failed: $detail"
    }
}

function Wait-ProxmoxTask {
    <#
    .SYNOPSIS
        Poll a PVE task (UPID) until it stops; throws if it didn't finish OK.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Upid,
        [int]$TimeoutSeconds = 1200,
        [int]$PollSeconds = 3
    )

    $node = $Script:ProxmoxConfig.Node
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    while ((Get-Date) -lt $deadline) {
        $status = Invoke-ProxmoxAPI -Method GET -Path "/nodes/$node/tasks/$Upid/status"
        if ($status.data.status -eq 'stopped') {
            if ($status.data.exitstatus -ne 'OK') {
                throw "Proxmox task $Upid failed: $($status.data.exitstatus)"
            }
            return
        }
        Start-Sleep -Seconds $PollSeconds
    }

    throw "Proxmox task $Upid did not complete within $TimeoutSeconds seconds"
}

function Get-NextVmid {
    (Invoke-ProxmoxAPI -Method GET -Path "/cluster/nextid").data
}

function Get-LabVMByName {
    <#
    .SYNOPSIS
        Idempotency helper - equivalent to VMwareHelper's "does the VMX folder already exist" check.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VMName)

    $node = $Script:ProxmoxConfig.Node
    $all = (Invoke-ProxmoxAPI -Method GET -Path "/nodes/$node/qemu").data
    return $all | Where-Object { $_.name -eq $VMName } | Select-Object -First 1
}

function Import-ProxmoxISO {
    <#
    .SYNOPSIS
        Upload a local ISO to Proxmox storage (no-op if it's already there).
        Returns the volid to use in ideN/sataN config, e.g. "local:iso/foo.iso".
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LocalIsoPath,
        [string]$Storage = $Script:ProxmoxConfig.IsoStorage
    )

    if (-not (Test-Path $LocalIsoPath)) {
        throw "ISO not found: $LocalIsoPath"
    }

    $node = $Script:ProxmoxConfig.Node
    $fileName = Split-Path $LocalIsoPath -Leaf

    $existing = Invoke-ProxmoxAPI -Method GET -Path "/nodes/$node/storage/$Storage/content"
    if ($existing.data | Where-Object { $_.volid -eq "$Storage`:iso/$fileName" }) {
        Write-Host "  ISO already on Proxmox storage '$Storage': $fileName" -ForegroundColor DarkGray
        return "$Storage`:iso/$fileName"
    }

    Write-Host "  Uploading $fileName to Proxmox storage '$Storage' (this can take a while)..." -ForegroundColor Cyan

    Add-Type -AssemblyName System.Net.Http
    $handler = [System.Net.Http.HttpClientHandler]::new()
    if ($Script:ProxmoxConfig.IgnoreTlsErrors) {
        $handler.ServerCertificateCustomValidationCallback = [System.Net.Http.HttpClientHandler]::DangerousAcceptAnyServerCertificateValidationCallback
    }
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.DefaultRequestHeaders.Add("Authorization", $Script:AuthHeader)
    $client.Timeout = [TimeSpan]::FromMinutes(45)

    $fileStream = [System.IO.File]::OpenRead($LocalIsoPath)
    try {
        $content = [System.Net.Http.MultipartFormDataContent]::new()
        $content.Add([System.Net.Http.StringContent]::new("iso"), "content")
        $fileContent = [System.Net.Http.StreamContent]::new($fileStream)
        $fileContent.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse("application/octet-stream")
        $content.Add($fileContent, "filename", $fileName)

        $uri = "$($Script:ProxmoxConfig.ApiUrl)/nodes/$node/storage/$Storage/upload"
        $response = $client.PostAsync($uri, $content).GetAwaiter().GetResult()
        $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()

        if (-not $response.IsSuccessStatusCode) {
            throw "Upload failed ($($response.StatusCode)): $body"
        }

        $upid = ($body | ConvertFrom-Json).data
        if ($upid) { Wait-ProxmoxTask -Upid $upid -TimeoutSeconds 1800 }
    } finally {
        $fileStream.Dispose()
        $client.Dispose()
    }

    Write-Host "  Upload complete: $fileName" -ForegroundColor Green
    return "$Storage`:iso/$fileName"
}

function New-LabVM {
    <#
    .SYNOPSIS
        Creates a new VM via the PVE API. SATA disk + e1000 NIC by default so Windows
        Setup needs no injected drivers (mirrors the VMware version's rationale exactly).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [int]$CPUs = 2,
        [int]$MemoryMB = 4096,
        [int]$DiskGB = 60,
        [string]$Bridge,
        [Parameter(Mandatory)][string]$InstallIsoVolId,     # e.g. "local:iso/SERVER_EVAL....iso"
        [string]$UnattendIsoVolId,                          # e.g. "local:iso/unattend.iso"
        [string]$GuestOSType = "win11"                       # PVE ostype hint: win11 covers Server 2022/2025
    )

    $existing = Get-LabVMByName -VMName $VMName
    if ($existing) {
        Write-Warning "VM '$VMName' already exists (vmid $($existing.vmid)) - skipping creation"
        return [int]$existing.vmid
    }

    $node       = $Script:ProxmoxConfig.Node
    $vmid       = Get-NextVmid
    $bridgeName = if ($Bridge) { $Bridge } else { $Script:ProxmoxConfig.Bridge }
    $diskStore  = $Script:ProxmoxConfig.DiskStorage

    Write-Host "Creating VM '$VMName' (vmid $vmid) on node $node..." -ForegroundColor Cyan

    $body = @{
        vmid   = $vmid
        name   = $VMName
        cores  = $CPUs
        memory = $MemoryMB
        ostype = $GuestOSType
        agent  = "1"                                # enable QGA channel (still needs installing in-guest)
        sata0  = "$diskStore`:$DiskGB"
        ide2   = "$InstallIsoVolId,media=cdrom"
        net0   = "e1000,bridge=$bridgeName"
        boot   = "order=ide2;sata0"
        scsihw = "virtio-scsi-pci"                  # controller must be declared even if unused by sata0
    }

    if ($UnattendIsoVolId) {
        $body.ide3 = "$UnattendIsoVolId,media=cdrom"
    }

    $result = Invoke-ProxmoxAPI -Method POST -Path "/nodes/$node/qemu" -Body $body
    if ($result.data) { Wait-ProxmoxTask -Upid $result.data -TimeoutSeconds 120 }

    Write-Host "  Created VM $vmid" -ForegroundColor Green
    return [int]$vmid
}

function New-LabVMFromTemplate {
    <#
    .SYNOPSIS
        Clones a VM from a template vmid (full or linked).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$TemplateVmid,
        [Parameter(Mandatory)][string]$NewVMName,
        [ValidateSet("full", "linked")][string]$CloneType = "full",
        [string]$SnapshotName = "CleanInstall"
    )

    $existing = Get-LabVMByName -VMName $NewVMName
    if ($existing) {
        Write-Warning "VM '$NewVMName' already exists (vmid $($existing.vmid)) - skipping clone"
        return [int]$existing.vmid
    }

    $node   = $Script:ProxmoxConfig.Node
    $newid  = Get-NextVmid

    Write-Host "Cloning VM '$NewVMName' from template $TemplateVmid ($CloneType)..." -ForegroundColor Cyan

    $body = @{
        newid = $newid
        name  = $NewVMName
        full  = if ($CloneType -eq "full") { 1 } else { 0 }
    }
    if ($SnapshotName) { $body.snapname = $SnapshotName }

    $result = Invoke-ProxmoxAPI -Method POST -Path "/nodes/$node/qemu/$TemplateVmid/clone" -Body $body
    if ($result.data) { Wait-ProxmoxTask -Upid $result.data -TimeoutSeconds 1200 }

    Write-Host "  Clone complete: vmid $newid" -ForegroundColor Green
    return [int]$newid
}

function Start-LabVM {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Vmid, [switch]$NoWait)

    $node = $Script:ProxmoxConfig.Node
    Write-Host "Starting VM $Vmid..." -ForegroundColor Cyan
    $result = Invoke-ProxmoxAPI -Method POST -Path "/nodes/$node/qemu/$Vmid/status/start"
    if (-not $NoWait -and $result.data) { Wait-ProxmoxTask -Upid $result.data -TimeoutSeconds 120 }
}

function Stop-LabVM {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Vmid, [switch]$Hard)

    $node   = $Script:ProxmoxConfig.Node
    $action = if ($Hard) { "stop" } else { "shutdown" }
    Write-Host "Stopping VM $Vmid [$action]..." -ForegroundColor Yellow

    $body = if ($action -eq 'shutdown') { @{ timeout = 120 } } else { $null }
    $result = Invoke-ProxmoxAPI -Method POST -Path "/nodes/$node/qemu/$Vmid/status/$action" -Body $body
    if ($result.data) {
        try { Wait-ProxmoxTask -Upid $result.data -TimeoutSeconds 180 }
        catch { Write-Warning $_.Exception.Message }
    }
}

function Restart-LabVM {
    <#
    .SYNOPSIS
        Gracefully reboot a VM; use -Hard only for an unresponsive guest.
    .DESCRIPTION
        Allow Windows servicing and domain changes to finish during shutdown.
        A failed graceful reboot is reported to the caller, never retried as a
        hard reset. Callers should still wait for guest-agent readiness afterward.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Vmid, [switch]$Hard)

    $node   = $Script:ProxmoxConfig.Node
    $action = if ($Hard) { 'reset' } else { 'reboot' }
    $body   = if ($Hard) { $null } else { @{ timeout = 300 } }
    # Leave time for the Proxmox task to report its result after shutdown.
    $taskTimeout = if ($Hard) { 120 } else { 360 }

    $result = Invoke-ProxmoxAPI -Method POST -Path "/nodes/$node/qemu/$Vmid/status/$action" -Body $body
    if (-not $result.data) { throw "Proxmox $action for VM $Vmid returned no task UPID" }
    Wait-ProxmoxTask -Upid $result.data -TimeoutSeconds $taskTimeout
}

function New-LabVMSnapshot {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Vmid, [Parameter(Mandatory)][string]$SnapshotName)

    $node = $Script:ProxmoxConfig.Node
    Write-Host "Creating snapshot '$SnapshotName' on VM $Vmid..." -ForegroundColor Cyan
    $result = Invoke-ProxmoxAPI -Method POST -Path "/nodes/$node/qemu/$Vmid/snapshot" -Body @{ snapname = $SnapshotName }
    if ($result.data) { Wait-ProxmoxTask -Upid $result.data -TimeoutSeconds 600 }
    Write-Host "  Snapshot created." -ForegroundColor Green
}

function Restore-LabVMSnapshot {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Vmid, [Parameter(Mandatory)][string]$SnapshotName)

    $node = $Script:ProxmoxConfig.Node
    Write-Host "Reverting VM $Vmid to snapshot '$SnapshotName'..." -ForegroundColor Yellow
    $result = Invoke-ProxmoxAPI -Method POST -Path "/nodes/$node/qemu/$Vmid/snapshot/$SnapshotName/rollback"
    if ($result.data) { Wait-ProxmoxTask -Upid $result.data -TimeoutSeconds 300 }
}

function Remove-AllLabVMSnapshots {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Vmid)

    $node  = $Script:ProxmoxConfig.Node
    $snaps = (Invoke-ProxmoxAPI -Method GET -Path "/nodes/$node/qemu/$Vmid/snapshot").data |
        Where-Object { $_.name -ne 'current' }

    if (-not $snaps) {
        Write-Host "  VM $Vmid`: no snapshots" -ForegroundColor DarkGray
        return
    }

    foreach ($snap in $snaps) {
        Write-Host "  VM $Vmid`: removing snapshot '$($snap.name)'..." -ForegroundColor DarkGray
        $result = Invoke-ProxmoxAPI -Method DELETE -Path "/nodes/$node/qemu/$Vmid/snapshot/$($snap.name)"
        if ($result.data) { Wait-ProxmoxTask -Upid $result.data -TimeoutSeconds 300 }
    }
    Write-Host "  VM $Vmid`: $($snaps.Count) snapshot(s) removed" -ForegroundColor Green
}

function Send-ProxmoxNodeFile {
    <#
    .SYNOPSIS
        SCP a local file to a path on the Proxmox node's own filesystem.
        Used to stage the vmlinuz/initrd extracted from an install ISO so they can be
        referenced by a VM's 'args' config for direct kernel boot (kickstart automation).
    .NOTES
        Requires SSH reachability to the node (Proxmox.SshHost/SshUser/SshKeyPath in config) -
        distinct from the API token, since this touches the node's filesystem, not the API.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LocalPath,
        [Parameter(Mandatory)][string]$RemotePath,
        [switch]$CreateRemoteDir
    )

    $sshHost = $Script:ProxmoxConfig.SshHost
    if (-not $sshHost) { throw "Proxmox.SshHost is not set in config - required for staging kickstart boot files." }
    $sshUser = if ($Script:ProxmoxConfig.SshUser) { $Script:ProxmoxConfig.SshUser } else { "root" }
    $sshOpts = @()
    if ($Script:ProxmoxConfig.SshKeyPath) { $sshOpts += @("-i", $Script:ProxmoxConfig.SshKeyPath) }
    $sshOpts += @("-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=NUL")

    if ($CreateRemoteDir) {
        $remoteDirUnix = ($RemotePath -replace '\\', '/')
        $remoteDirUnix = $remoteDirUnix.Substring(0, $remoteDirUnix.LastIndexOf('/'))
        & ssh.exe @sshOpts "$sshUser@$sshHost" "mkdir -p '$remoteDirUnix'" 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Failed to create remote directory '$remoteDirUnix' on $sshHost" }
    }

    & scp.exe @sshOpts $LocalPath "${sshUser}@${sshHost}:${RemotePath}" 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "scp to Proxmox node failed (exit $LASTEXITCODE): $LocalPath -> ${sshHost}:${RemotePath}"
    }
}

function Invoke-ProxmoxNodeSSH {
    <#
    .SYNOPSIS
        Run a shell command on the Proxmox node itself via SSH (not the API).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Command,
        [switch]$NoThrow
    )

    $sshHost = $Script:ProxmoxConfig.SshHost
    if (-not $sshHost) { throw "Proxmox.SshHost is not set in config." }
    $sshUser = if ($Script:ProxmoxConfig.SshUser) { $Script:ProxmoxConfig.SshUser } else { "root" }
    $sshOpts = @()
    if ($Script:ProxmoxConfig.SshKeyPath) { $sshOpts += @("-i", $Script:ProxmoxConfig.SshKeyPath) }
    $sshOpts += @("-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=NUL")

    $output = & ssh.exe @sshOpts "$sshUser@$sshHost" $Command 2>&1
    $exit = $LASTEXITCODE
    if ($exit -ne 0 -and -not $NoThrow) {
        throw "SSH command failed on Proxmox node (exit $exit): $Command`n$output"
    }
    return @{ ExitCode = $exit; Output = $output }
}

function Set-LabVMBootArgs {
    <#
    .SYNOPSIS
        Set the VM's raw qemu 'args' (e.g. direct kernel boot: -kernel/-initrd/-append).
        Used to drive a headless kickstart install without any GUI/keystroke interaction.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Vmid, [Parameter(Mandatory)][string]$BootArgs)

    $node = $Script:ProxmoxConfig.Node
    Invoke-ProxmoxAPI -Method PUT -Path "/nodes/$node/qemu/$Vmid/config" -Body @{ args = $BootArgs } | Out-Null
}

function Clear-LabVMBootArgs {
    <#
    .SYNOPSIS
        Remove the VM's 'args' override so it boots normally (BIOS -> disk bootloader)
        on its next start. Call this after a direct-kernel-boot kickstart install completes,
        or every restart would just re-run the installer kernel again.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Vmid)

    $node = $Script:ProxmoxConfig.Node
    Invoke-ProxmoxAPI -Method PUT -Path "/nodes/$node/qemu/$Vmid/config" -Body @{ delete = "args" } | Out-Null
}

function Get-LabVMPowerState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Vmid)

    $node = $Script:ProxmoxConfig.Node
    (Invoke-ProxmoxAPI -Method GET -Path "/nodes/$node/qemu/$Vmid/status/current").data.status
}

function Wait-LabVMStopped {
    <#
    .SYNOPSIS
        Poll until the VM reaches 'stopped' state. Used to detect that a kickstart
        install has finished (kickstart ends with 'poweroff' instead of 'reboot',
        specifically so this is detectable without needing a guest agent).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Vmid, [int]$TimeoutSeconds = 3600, [int]$PollSeconds = 15)

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if ((Get-LabVMPowerState -Vmid $Vmid) -eq 'stopped') { return $true }
        Start-Sleep -Seconds $PollSeconds
    }
    throw "VM $Vmid did not power off within $TimeoutSeconds seconds (kickstart may have failed - check the console)"
}

function New-LabLinuxVM {
    <#
    .SYNOPSIS
        Create a Linux VM for kickstart-based install: virtio-scsi disk + virtio NIC
        (Rocky/RHEL 9's installer initrd has these drivers built in, so no injection
        needed - unlike the Windows SATA/e1000 path). ide2 = install ISO, ide3 = kickstart ISO.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VMName,
        [int]$CPUs = 2,
        [int]$MemoryMB = 4096,
        [int]$DiskGB = 40,
        [string]$Bridge,
        [Parameter(Mandatory)][string]$InstallIsoVolId,
        [Parameter(Mandatory)][string]$KickstartIsoVolId,
        [string]$GuestOSType = "l26"
    )

    $existing = Get-LabVMByName -VMName $VMName
    if ($existing) {
        Write-Warning "VM '$VMName' already exists (vmid $($existing.vmid)) - skipping creation"
        return [int]$existing.vmid
    }

    $node       = $Script:ProxmoxConfig.Node
    $vmid       = Get-NextVmid
    $bridgeName = if ($Bridge) { $Bridge } else { $Script:ProxmoxConfig.Bridge }
    $diskStore  = $Script:ProxmoxConfig.DiskStorage

    Write-Host "Creating Linux VM '$VMName' (vmid $vmid) on node $node..." -ForegroundColor Cyan

    $body = @{
        vmid   = $vmid
        name   = $VMName
        cores  = $CPUs
        memory = $MemoryMB
        ostype = $GuestOSType
        agent  = "1"
        scsihw = "virtio-scsi-pci"
        scsi0  = "$diskStore`:$DiskGB"
        net0   = "virtio,bridge=$bridgeName"
        ide2   = "$InstallIsoVolId,media=cdrom"
        ide3   = "$KickstartIsoVolId,media=cdrom"
        boot   = "order=scsi0"
    }

    $result = Invoke-ProxmoxAPI -Method POST -Path "/nodes/$node/qemu" -Body $body
    if ($result.data) { Wait-ProxmoxTask -Upid $result.data -TimeoutSeconds 120 }

    Write-Host "  Created VM $vmid" -ForegroundColor Green
    return [int]$vmid
}

function Remove-LabVM {
    <#
    .SYNOPSIS
        Stops (if running) and permanently deletes a VM and its disks.
        Replaces the VMware version's "vmrun deleteVM + Remove-Item VM folder" combo.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Vmid, [switch]$Force)

    $node = $Script:ProxmoxConfig.Node

    try {
        $status = Invoke-ProxmoxAPI -Method GET -Path "/nodes/$node/qemu/$Vmid/status/current"
        if ($status.data.status -eq 'running') {
            Stop-LabVM -Vmid $Vmid -Hard
            Start-Sleep -Seconds 3
        }
    } catch {
        # VM may already be gone - fall through to delete attempt below
    }

    Write-Host "Deleting VM $Vmid..." -ForegroundColor Red
    $body = if ($Force) { @{ purge = 1; 'destroy-unreferenced-disks' = 1 } } else { $null }
    $result = Invoke-ProxmoxAPI -Method DELETE -Path "/nodes/$node/qemu/$Vmid" -Body $body
    if ($result.data) { Wait-ProxmoxTask -Upid $result.data -TimeoutSeconds 300 }
}

function Get-RunningLabVMs {
    $node = $Script:ProxmoxConfig.Node
    $all = (Invoke-ProxmoxAPI -Method GET -Path "/nodes/$node/qemu").data
    return $all | Where-Object { $_.status -eq 'running' }
}

function Add-LabVMDisk {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Vmid,
        [Parameter(Mandatory)][int]$DiskGB,
        [int]$DiskIndex = 1
    )

    $node    = $Script:ProxmoxConfig.Node
    $storage = $Script:ProxmoxConfig.DiskStorage
    $body    = @{ "sata$DiskIndex" = "$storage`:$DiskGB" }

    $result = Invoke-ProxmoxAPI -Method PUT -Path "/nodes/$node/qemu/$Vmid/config" -Body $body
    if ($result.data) { Wait-ProxmoxTask -Upid $result.data }
}

function Set-LabVMResources {
    <#
    .SYNOPSIS
        Update CPU/memory on an existing VM. Replaces the VMware version's approach of
        editing numvcpus/memsize lines directly in the VMX file - Proxmox takes this
        straight through the config API instead. VM should be stopped for a clean apply.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Vmid,
        [int]$CPUs,
        [int]$MemoryMB
    )

    $node = $Script:ProxmoxConfig.Node
    $body = @{}
    if ($CPUs)    { $body.cores  = $CPUs }
    if ($MemoryMB) { $body.memory = $MemoryMB }
    if ($body.Count -eq 0) { return }

    Invoke-ProxmoxAPI -Method PUT -Path "/nodes/$node/qemu/$Vmid/config" -Body $body | Out-Null
}

function Set-LabVMCDRom {
    <#
    .SYNOPSIS
        Attach/detach an ISO on a given IDE slot (e.g. "ide2", "ide3"). Pass -IsoVolId $null to eject.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Vmid,
        [Parameter(Mandatory)][string]$IdeSlot,
        [string]$IsoVolId
    )

    $node  = $Script:ProxmoxConfig.Node
    $value = if ($IsoVolId) { "$IsoVolId,media=cdrom" } else { "none,media=cdrom" }
    Invoke-ProxmoxAPI -Method PUT -Path "/nodes/$node/qemu/$Vmid/config" -Body @{ $IdeSlot = $value } | Out-Null
}

# ================================================================
# QEMU Guest Agent - the Proxmox analog of VMware Tools / VGAuth.
# Must be installed in-guest first (see 01-CreateBaseVM.ps1's
# Install-QemuGuestAgentRemote for the initial bootstrap install).
# ================================================================

function Wait-LabVMReady {
    <#
    .SYNOPSIS
        Waits until the QEMU Guest Agent responds to a ping.
    .NOTES
        -GuestUser/-GuestPassword are accepted but ignored - kept only so scripts ported
        from VMwareHelper (which needed creds for VGAuth) don't need every call site edited.
        Guest Agent exec runs as SYSTEM regardless of credentials.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Vmid,
        [int]$TimeoutSeconds = 900,
        [string]$GuestUser,
        [string]$GuestPassword
    )

    $node = $Script:ProxmoxConfig.Node
    Write-Host "Waiting for QEMU Guest Agent on VM $Vmid..." -ForegroundColor Cyan

    $elapsed = 0
    $interval = 15
    while ($elapsed -lt $TimeoutSeconds) {
        try {
            Invoke-ProxmoxAPI -Method POST -Path "/nodes/$node/qemu/$Vmid/agent/ping" -TimeoutSeconds 15 | Out-Null
            Write-Host "  Guest agent responding." -ForegroundColor Green
            return $true
        } catch {
            Start-Sleep -Seconds $interval
            $elapsed += $interval
            Write-Host "  Still waiting for guest agent... ($elapsed/$TimeoutSeconds sec)" -ForegroundColor DarkGray
        }
    }

    throw "Guest agent on VM $Vmid did not respond within $TimeoutSeconds seconds"
}

function Get-LabVMIPAddress {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Vmid, [int]$TimeoutSeconds = 300)

    $node = $Script:ProxmoxConfig.Node
    $elapsed = 0
    $interval = 10

    while ($elapsed -lt $TimeoutSeconds) {
        try {
            $result = Invoke-ProxmoxAPI -Method GET -Path "/nodes/$node/qemu/$Vmid/agent/network-get-interfaces"
            foreach ($iface in $result.data.result) {
                if ($iface.name -eq 'lo') { continue }
                foreach ($addr in $iface.'ip-addresses') {
                    if ($addr.'ip-address-type' -eq 'ipv4' -and $addr.'ip-address' -notlike '169.254.*') {
                        Write-Host "  Guest IP: $($addr.'ip-address')" -ForegroundColor Green
                        return $addr.'ip-address'
                    }
                }
            }
        } catch {
            # Agent not ready yet / no interfaces reported yet - keep polling.
        }

        Start-Sleep -Seconds $interval
        $elapsed += $interval
    }

    Write-Warning "Could not get IP address within $TimeoutSeconds seconds"
    return $null
}

function Invoke-LabVMGuestExec {
    <#
    .SYNOPSIS
        Run a command inside the guest via QEMU Guest Agent exec (no WinRM needed).
        Roughly equivalent to vmrun's runProgramInGuest.
    .NOTES
        command elements are form-encoded as repeated 'command=' pairs, since the PVE
        agent/exec endpoint expects an array parameter, not a single string.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Vmid,
        [Parameter(Mandatory)][string[]]$Command,
        [int]$TimeoutSeconds = 300,
        [switch]$NoWait   # fire-and-forget: return the pid without polling exec-status.
                           # Use for commands that shut the VM down (e.g. sysprep /shutdown) -
                           # polling exec-status after the agent socket disappears just throws.
    )

    $node = $Script:ProxmoxConfig.Node
    $rawBody = ($Command | ForEach-Object { "command=$([uri]::EscapeDataString($_))" }) -join '&'

    $params = @{
        Method      = 'POST'
        Uri         = "$($Script:ProxmoxConfig.ApiUrl)/nodes/$node/qemu/$Vmid/agent/exec"
        Headers     = @{ Authorization = $Script:AuthHeader }
        Body        = $rawBody
        ContentType = 'application/x-www-form-urlencoded'
        TimeoutSec  = 30
        ErrorAction = 'Stop'
    }
    if ($PSVersionTable.PSVersion.Major -ge 6 -and $Script:ProxmoxConfig.IgnoreTlsErrors) {
        $params.SkipCertificateCheck = $true
    }

    $execResult = Invoke-RestMethod @params
    $execPid = $execResult.data.pid

    if ($NoWait) {
        return @{ Pid = $execPid }
    }

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $status = Invoke-ProxmoxAPI -Method GET -Path "/nodes/$node/qemu/$Vmid/agent/exec-status?pid=$execPid"
        if ($status.data.exited -eq 1) {
            return @{
                ExitCode = $status.data.exitcode
                StdOut   = $status.data.'out-data'
                StdErr   = $status.data.'err-data'
            }
        }
        Start-Sleep -Seconds 2
    }

    throw "Guest exec (pid $execPid) did not complete within $TimeoutSeconds seconds"
}

function Copy-FileToLabVM {
    <#
    .SYNOPSIS
        Write a local file into the guest via QEMU Guest Agent (base64 over the API).
        Fine for scripts/config; avoid for large binaries (multi-hundred-MB installers) -
        use a shared/mounted path or WinRM/SMB for those instead once the network is up.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Vmid,
        [Parameter(Mandatory)][string]$HostPath,
        [Parameter(Mandatory)][string]$GuestPath,
        [string]$GuestUser,       # accepted, ignored - see Wait-LabVMReady note above
        [string]$GuestPassword
    )

    $node  = $Script:ProxmoxConfig.Node
    $bytes = [System.IO.File]::ReadAllBytes($HostPath)
    $b64   = [System.Convert]::ToBase64String($bytes)

    Invoke-ProxmoxAPI -Method POST -Path "/nodes/$node/qemu/$Vmid/agent/file-write" `
        -Body @{ file = $GuestPath; content = $b64; encode = 1 } -TimeoutSeconds 120 | Out-Null
}

function Copy-FileFromLabVM {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Vmid,
        [Parameter(Mandatory)][string]$GuestPath,
        [Parameter(Mandatory)][string]$HostPath,
        [string]$GuestUser,       # accepted, ignored - see Wait-LabVMReady note above
        [string]$GuestPassword
    )

    $node = $Script:ProxmoxConfig.Node
    $result = Invoke-ProxmoxAPI -Method GET `
        -Path "/nodes/$node/qemu/$Vmid/agent/file-read?file=$([uri]::EscapeDataString($GuestPath))"
    $bytes = [System.Convert]::FromBase64String($result.data.content)
    [System.IO.File]::WriteAllBytes($HostPath, $bytes)
}

function Invoke-LabVMPowerShell {
    <#
    .SYNOPSIS
        Copy a PowerShell script into the guest and run it via Guest Agent exec.
        Use this before WinRM is available; once WinRM is up, prefer RemotingHelper's
        Invoke-LabRemoteScript for anything long-running or output-heavy.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Vmid,
        [Parameter(Mandatory)][string]$ScriptBlock,
        [int]$TimeoutSeconds = 1800,
        [switch]$NoThrow,
        [string]$GuestUser,       # accepted, ignored - see Wait-LabVMReady note above
        [string]$GuestPassword
    )

    $guestPath    = "C:\Windows\Temp\labscript_$(Get-Random).ps1"
    $tempHostPath = Join-Path $env:TEMP "labscript_$(Get-Random).ps1"
    Set-Content -Path $tempHostPath -Value $ScriptBlock -Encoding UTF8

    try {
        Copy-FileToLabVM -Vmid $Vmid -HostPath $tempHostPath -GuestPath $guestPath

        $result = Invoke-LabVMGuestExec -Vmid $Vmid -TimeoutSeconds $TimeoutSeconds -Command @(
            "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe",
            "-ExecutionPolicy", "Bypass", "-NonInteractive", "-File", $guestPath
        )

        if ($result.ExitCode -ne 0 -and -not $NoThrow) {
            throw "Guest PowerShell script failed (exit $($result.ExitCode)): $($result.StdErr)"
        }
        return $result
    } finally {
        Remove-Item $tempHostPath -Force -ErrorAction SilentlyContinue
    }
}

function Test-LabVMSetupComplete {
    <#
    .SYNOPSIS
        Returns $true when Windows setup/OOBE has completed inside the guest.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Vmid,
        [string]$GuestUser,       # accepted, ignored - see Wait-LabVMReady note above
        [string]$GuestPassword
    )

    $checkScript = @'
$oobe = (Get-ItemProperty -Path "HKLM:\SYSTEM\Setup" -ErrorAction SilentlyContinue)
$state = (Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State" -ErrorAction SilentlyContinue)

$oobeInProgress = if ($null -ne $oobe) { [int]$oobe.OOBEInProgress } else { 0 }
$systemSetupInProgress = if ($null -ne $oobe) { [int]$oobe.SystemSetupInProgress } else { 0 }
$imageState = if ($null -ne $state) { [string]$state.ImageState } else { "" }

if ($oobeInProgress -eq 0 -and $systemSetupInProgress -eq 0 -and $imageState -eq 'IMAGE_STATE_COMPLETE') {
    exit 0
}
exit 1
'@

    $result = Invoke-LabVMPowerShell -Vmid $Vmid -ScriptBlock $checkScript -NoThrow
    return ($result.ExitCode -eq 0)
}

function Wait-LabVMSetupComplete {
    <#
    .SYNOPSIS
        Waits until Windows setup/OOBE has completed inside the guest.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Vmid,
        [int]$TimeoutSeconds = 900,
        [string]$GuestUser,       # accepted, ignored - see Wait-LabVMReady note above
        [string]$GuestPassword
    )

    $elapsed = 0
    $interval = 15

    while ($elapsed -lt $TimeoutSeconds) {
        if (Test-LabVMSetupComplete -Vmid $Vmid) {
            Write-Host "Windows setup/OOBE is complete." -ForegroundColor Green
            return $true
        }
        Start-Sleep -Seconds $interval
        $elapsed += $interval
        Write-Host "  Waiting for Windows setup to finish... ($elapsed/$TimeoutSeconds sec)" -ForegroundColor DarkGray
    }

    throw "Windows setup/OOBE did not complete within $TimeoutSeconds seconds"
}

Export-ModuleMember -Function *
