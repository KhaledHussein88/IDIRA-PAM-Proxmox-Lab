<#
.SYNOPSIS
    Create and provision PTA Rocky Linux 9 virtual machines on Proxmox VE.
.DESCRIPTION
    By default creates only PTA01. To create multiple PTAs for DR testing:
      .\10-CreatePTAVM.ps1 -PTANames @("PTA01","PTA02")

    Steps per VM:
    1. Creates the VM on Proxmox (virtio-scsi disk + virtio NIC - Rocky 9's installer
       initrd has these drivers built in, unlike Windows)
    2. Creates a kickstart ISO (ks.cfg) and uploads it to Proxmox storage as a second CD-ROM
    3. Boots the VM via QEMU direct kernel boot (-kernel/-initrd/-append inst.ks=cdrom),
       extracted from the Rocky Linux ISO's images\pxeboot\ folder and staged on the
       Proxmox node over SSH. This is the headless, Proxmox-native replacement for the
       old VMware version's WScript.Shell isolinux keystroke injection - no GUI needed.
    4. Kickstart ends with 'poweroff' (not 'reboot') so the host can detect completion
       via the VM's power state alone - no guest agent required for this step.
    5. Clears the direct-kernel-boot override, ejects both CD-ROMs, and starts the VM
       again so it boots normally into the freshly-installed OS from disk.
    6. Waits for SSH key auth, then registers the VM in DeployedVMs.xml

    Run this before 11-InstallPTA-Primary.ps1 or 11-InstallPTA-Secondary.ps1.
    Installation takes 20-35 minutes per VM; the script waits automatically.
.NOTES
    Requires SSH access to the Proxmox node itself (Proxmox.SshHost/SshUser/SshKeyPath
    in LabConfig.psd1) - distinct from the API token - to stage the extracted
    vmlinuz/initrd.img files under Proxmox.PxebootPath.
#>

param(
    [string]$ConfigPath        = "$PSScriptRoot\..\Config\LabConfig.psd1",
    [int]   $InstallTimeoutMin = 60,
    [switch]$Force,
    [string[]]$PTANames        = @("PTA01")  # Override with @("PTA01","PTA02") to deploy multiple
)

$ErrorActionPreference = 'Stop'
$startTime = Get-Date

Import-Module "$PSScriptRoot\..\Helpers\ProxmoxHelper.psm1" -Force

$Config = Import-PowerShellDataFile $ConfigPath
Initialize-ProxmoxHelper -Config $Config.Proxmox

$allPTAVMs = @($Config.VMs | Where-Object { $_.Role -eq 'PTA' -or $_.Role -contains 'PTA' })
if (-not $allPTAVMs) { throw "No VM with Role 'PTA' found in LabConfig.psd1" }

$ptaVMs = @($allPTAVMs | Where-Object { $_.Name -in $PTANames })
if (-not $ptaVMs) { throw "No PTA VMs found matching names: $($PTANames -join ', ')" }

Write-Host ("=" * 60) -ForegroundColor Cyan
Write-Host "Creating PTA VMs: $($ptaVMs.Name -join ', ')" -ForegroundColor Cyan
Write-Host ("=" * 60) -ForegroundColor Cyan

# ================================================================
# Helper: build the OEMDRV kickstart ISO locally (unchanged from the VMware
# version - this is plain Windows IMAPI2, not hypervisor-specific)
# ================================================================
function New-OemdrvIso {
    param(
        [Parameter(Mandatory)][string]$SourceFolder,
        [Parameter(Mandatory)][string]$OutputIso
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
            var pRead  = Marshal.AllocHGlobal(sizeof(int));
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
"@ -Language CSharp -ReferencedAssemblies @(
            'System.dll',
            'System.Core.dll',
            'Microsoft.CSharp.dll'
        )
    }

    if (Test-Path $OutputIso) {
        Remove-Item -Path $OutputIso -Force
    }

    $fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
    $fsi.FileSystemsToCreate = 1
    $fsi.VolumeName = 'OEMDRV'
    $fsi.Root.AddTreeWithNamedStreams($SourceFolder, $false)
    $image = $fsi.CreateResultImage()
    [Imapi2Helper]::WriteIsoStream($image.ImageStream, $OutputIso)

    # Anaconda checks the ISO9660 primary volume descriptor. Patch it directly
    # so the volume label is exactly OEMDRV even when IMAPI2 only sets Joliet.
    $isoBytes = [System.IO.File]::ReadAllBytes($OutputIso)
    $labelBytes = [System.Text.Encoding]::ASCII.GetBytes('OEMDRV'.PadRight(32))
    [System.Buffer]::BlockCopy($labelBytes, 0, $isoBytes, 0x8028, 32)
    [System.IO.File]::WriteAllBytes($OutputIso, $isoBytes)

    $written = [System.Text.Encoding]::ASCII.GetString($isoBytes[0x8028..0x8047]).TrimEnd()
    Write-Host "  OEMDRV ISO label: '$written'" -ForegroundColor DarkGray
    if ($written -ne 'OEMDRV') {
        throw "Failed to write OEMDRV label into kickstart ISO."
    }
}

# ================================================================
# Helper: extract vmlinuz/initrd.img from the Rocky Linux ISO so they can be
# staged on the Proxmox node for direct kernel boot.
# ================================================================
function Export-KickstartKernelFiles {
    param(
        [Parameter(Mandatory)][string]$IsoPath,
        [Parameter(Mandatory)][string]$OutputDir
    )

    if ((Test-Path (Join-Path $OutputDir "vmlinuz")) -and (Test-Path (Join-Path $OutputDir "initrd.img"))) {
        Write-Host "  [SKIP] Kernel/initrd already extracted to $OutputDir" -ForegroundColor DarkGray
        return
    }

    New-Item -Path $OutputDir -ItemType Directory -Force | Out-Null
    Write-Host "  Mounting $IsoPath to extract installer kernel/initrd..." -ForegroundColor DarkGray
    $mountResult = Mount-DiskImage -ImagePath $IsoPath -PassThru
    try {
        $vol = $mountResult | Get-Volume
        $drive = "$($vol.DriveLetter):"
        $vmlinuzSrc = Join-Path $drive "images\pxeboot\vmlinuz"
        $initrdSrc  = Join-Path $drive "images\pxeboot\initrd.img"
        if (-not (Test-Path $vmlinuzSrc) -or -not (Test-Path $initrdSrc)) {
            throw "Could not find images\pxeboot\vmlinuz / initrd.img on $IsoPath - is this a standard Rocky/RHEL install DVD?"
        }
        Copy-Item $vmlinuzSrc (Join-Path $OutputDir "vmlinuz") -Force
        Copy-Item $initrdSrc  (Join-Path $OutputDir "initrd.img") -Force
        Write-Host "  [OK] Extracted vmlinuz + initrd.img" -ForegroundColor Green
    } finally {
        Dismount-DiskImage -ImagePath $IsoPath | Out-Null
    }
}

$rockyISO = $Config.ISOs.RockyLinux
if (-not (Test-Path $rockyISO)) {
    throw "Rocky Linux ISO not found: '$rockyISO' - update ISOs.RockyLinux in LabConfig.psd1"
}

# ================================================================
# Shared prep (once, not per-VM): upload the Rocky ISO and extract the
# installer kernel/initrd for direct-kernel-boot.
# ================================================================
Write-Host "`n[Prep] Uploading Rocky Linux ISO to Proxmox storage..." -ForegroundColor Yellow
$rockyIsoVolId = Import-ProxmoxISO -LocalIsoPath $rockyISO

$kernelStageDir = Join-Path $Config.Proxmox.TemplateFolder "rocky9-pxeboot"
Write-Host "`n[Prep] Extracting installer kernel/initrd..." -ForegroundColor Yellow
Export-KickstartKernelFiles -IsoPath $rockyISO -OutputDir $kernelStageDir

foreach ($ptaVM in $ptaVMs) {
    Write-Host "`n[PTA VM] Creating $($ptaVM.Name) ($($ptaVM.IPAddress), Rocky Linux 9)" -ForegroundColor Cyan

    # ================================================================
    # Step 0: Idempotency / -Force teardown
    # ================================================================
    $existing = Get-LabVMByName -VMName $ptaVM.Name
    if ($existing) {
        if (-not $Force) {
            throw "$($ptaVM.Name) VM already exists (vmid $($existing.vmid)). Use -Force to remove and recreate it."
        }
        Write-Host "`n[Step 0] Tearing down existing $($ptaVM.Name) VM (-Force)..." -ForegroundColor Yellow
        Remove-LabVM -Vmid ([int]$existing.vmid) -Force
        Write-Host "  [OK] $($ptaVM.Name) removed" -ForegroundColor Green
    }

    # ================================================================
    # Step 1: Lab SSH key (used for post-install access, unrelated to hypervisor)
    # ================================================================
    $labKeyPath = Join-Path $PSScriptRoot "..\Config\pta_lab_key"
    $labKeyPath = (Resolve-Path -LiteralPath (Split-Path $labKeyPath)).Path + "\pta_lab_key"
    if (-not (Test-Path $labKeyPath)) {
        Write-Host "  Generating lab SSH key at $labKeyPath ..." -ForegroundColor DarkGray
        & ssh-keygen.exe -t ed25519 -f $labKeyPath -N '""' -C "pta-lab-automation" | Out-Null
        if (-not (Test-Path $labKeyPath)) { throw "ssh-keygen failed to create $labKeyPath" }
    }
    $labPubKey = (Get-Content "$labKeyPath.pub" -Raw).Trim()

    # ================================================================
    # Step 2: Build kickstart ISO and upload to Proxmox storage
    # ================================================================
    Write-Host "`n[Step 2] Generating OEMDRV kickstart ISO..." -ForegroundColor Yellow

    $ksDir  = Join-Path $env:TEMP "pta_oemdrv_$(Get-Random)"
    $ksFile = Join-Path $ksDir "ks.cfg"
    $ksISOLocal = Join-Path $Config.Proxmox.TemplateFolder "$($ptaVM.Name)-ks.iso"
    New-Item -Path $ksDir -ItemType Directory -Force | Out-Null

    try {
        $ksText = @"
#version=RHEL9
cmdline
lang en_US.UTF-8
keyboard --vckeymap=us --xlayouts=us
timezone UTC --utc --ntpservers=$($Config.Network.DNS)
network --bootproto=static --device=link --ip=$($ptaVM.IPAddress) --netmask=$($Config.Network.SubnetMask) --gateway=$($Config.Network.Gateway) --nameserver=$($Config.Network.DNS),8.8.8.8 --hostname=$($ptaVM.Name.ToLower()).$($Config.Domain.Name) --activate
rootpw --plaintext $($Config.LocalAdmin.Password)
selinux --permissive
firewall --enabled --service=ssh --port=80:tcp --port=443:tcp --port=8080:tcp --port=8443:tcp --port=514:tcp --port=514:udp --port=11514:tcp --port=11514:udp --port=27017:tcp
bootloader --location=mbr --boot-drive=sda
clearpart --all --initlabel --drives=sda
autopart --type=lvm
%packages
@^minimal-environment
tar
unzip
glibc-common
logrotate
iproute
chrony
qemu-guest-agent
%end
%post
echo "PermitRootLogin yes" > /etc/ssh/sshd_config.d/10-lab.conf
echo "PasswordAuthentication yes" >> /etc/ssh/sshd_config.d/10-lab.conf
systemctl enable sshd
systemctl enable qemu-guest-agent
mkdir -p /root/.ssh && chmod 700 /root/.ssh
echo "$labPubKey" > /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
# Time sync from DC01 (domain time source) - CA-issued certs fail with clock skew
cat > /etc/chrony.conf <<CHRONYCONF
server $($Config.Network.DNS) iburst
driftfile /var/lib/chrony/drift
makestep 1.0 -1
rtcsync
logdir /var/log/chrony
CHRONYCONF
systemctl enable chronyd
%end
poweroff
"@
        # 'poweroff' (not 'reboot') is deliberate: with direct kernel boot, a reboot
        # would just re-run this same installer kernel again. The host detects this
        # poweroff via Wait-LabVMStopped, then clears the boot override and restarts
        # the VM normally so it boots the installed OS from disk.

        $lfText = $ksText -replace "`r`n", "`n" -replace "`r", "`n"
        $utf8NoBom = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllText($ksFile, $lfText, $utf8NoBom)
        New-OemdrvIso -SourceFolder $ksDir -OutputIso $ksISOLocal
    } finally {
        Remove-Item $ksDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    $ksIsoVolId = Import-ProxmoxISO -LocalIsoPath $ksISOLocal
    Write-Host "  [OK] Kickstart ISO uploaded: $ksIsoVolId" -ForegroundColor Green

    # ================================================================
    # Step 3: Create the VM
    # ================================================================
    Write-Host "`n[Step 3] Creating $($ptaVM.Name) VM..." -ForegroundColor Yellow

    $vmid = New-LabLinuxVM -VMName $ptaVM.Name `
        -CPUs $ptaVM.CPUs -MemoryMB $ptaVM.MemoryMB -DiskGB $ptaVM.DiskGB `
        -InstallIsoVolId $rockyIsoVolId -KickstartIsoVolId $ksIsoVolId

    # ================================================================
    # Step 4: Stage vmlinuz/initrd on the Proxmox node, set direct-kernel-boot args
    # ================================================================
    Write-Host "`n[Step 4] Staging installer kernel/initrd on the Proxmox node..." -ForegroundColor Yellow

    $remoteDir = "$($Config.Proxmox.PxebootPath)/$($ptaVM.Name)"
    $remoteVmlinuz = "$remoteDir/vmlinuz"
    $remoteInitrd  = "$remoteDir/initrd.img"

    Send-ProxmoxNodeFile -LocalPath (Join-Path $kernelStageDir "vmlinuz") -RemotePath $remoteVmlinuz -CreateRemoteDir
    Send-ProxmoxNodeFile -LocalPath (Join-Path $kernelStageDir "initrd.img") -RemotePath $remoteInitrd
    Write-Host "  [OK] Staged at ${remoteDir} on $($Config.Proxmox.SshHost)" -ForegroundColor Green

    $bootArgs = "-kernel $remoteVmlinuz -initrd $remoteInitrd -append `"inst.ks=cdrom console=tty0 net.ifnames=0`""
    Set-LabVMBootArgs -Vmid $vmid -BootArgs $bootArgs

    # ================================================================
    # Step 5: Boot and wait for the fully unattended kickstart install
    # ================================================================
    Write-Host "`n[Step 5] Booting $($ptaVM.Name) - kickstart installs headlessly (up to $InstallTimeoutMin min)..." -ForegroundColor Yellow

    if ((Get-LabVMPowerState -Vmid $vmid) -ne 'running') {
        Start-LabVM -Vmid $vmid
    }

    Wait-LabVMStopped -Vmid $vmid -TimeoutSeconds ($InstallTimeoutMin * 60)
    Write-Host "  [OK] Kickstart completed - VM powered off as expected" -ForegroundColor Green

    # ================================================================
    # Step 6: Clear the boot override, eject media, boot the installed OS
    # ================================================================
    Write-Host "`n[Step 6] Restoring normal boot (disk, not installer kernel)..." -ForegroundColor Yellow

    Clear-LabVMBootArgs -Vmid $vmid
    Set-LabVMCDRom -Vmid $vmid -IdeSlot "ide2" -IsoVolId $null
    Set-LabVMCDRom -Vmid $vmid -IdeSlot "ide3" -IsoVolId $null
    Start-LabVM -Vmid $vmid
    Write-Host "  [OK] $($ptaVM.Name) booting installed OS from disk" -ForegroundColor Green

    # ================================================================
    # Step 7: Wait for SSH (unchanged logic from the VMware version - IP/SSH
    # based, so it needed no hypervisor-specific changes)
    # ================================================================
    Write-Host "`n[Step 7] Waiting for SSH to come up..." -ForegroundColor Yellow

    $installDeadline  = (Get-Date).AddMinutes(10)
    $ready            = $false
    $port22FirstSeen  = $null
    $keyInstallTried  = $false

    $rootPass     = $Config.LocalAdmin.Password
    $sshOptsCheck = @("-i", $labKeyPath, "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=NUL", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8")
    $sshOptsPw    = @("-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=NUL",
                      "-o", "BatchMode=no", "-o", "ConnectTimeout=10",
                      "-o", "PreferredAuthentications=keyboard-interactive,password")

    while ((Get-Date) -lt $installDeadline) {
        Start-Sleep -Seconds 15
        $elapsed = [math]::Round(((Get-Date) - $startTime).TotalMinutes, 0)

        $tcpUp = $false
        try {
            $tcp = New-Object System.Net.Sockets.TcpClient
            $tcpUp = $tcp.ConnectAsync($ptaVM.IPAddress, 22).Wait(3000)
            $tcp.Close()
        } catch {}

        if ($tcpUp) {
            if (-not $port22FirstSeen) { $port22FirstSeen = Get-Date }

            $savedEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try { $null = & ssh.exe @sshOptsCheck "root@$($ptaVM.IPAddress)" "echo ready" 2>&1 } catch {}
            $keyExit = $LASTEXITCODE
            $ErrorActionPreference = $savedEAP

            if ($keyExit -eq 0) {
                Write-Host "  [OK] SSH key auth confirmed at $elapsed min" -ForegroundColor Green
                $ready = $true
                break
            }

            $port22Age = if ($port22FirstSeen) { ((Get-Date) - $port22FirstSeen).TotalMinutes } else { 0 }
            if ($port22Age -ge 3 -and -not $keyInstallTried) {
                $keyInstallTried = $true
                Write-Host ""
                Write-Host "  Key auth not working after 3 min on port 22." -ForegroundColor Yellow
                Write-Host "  Installing lab SSH key via password SSH (one-time prompt)..." -ForegroundColor Yellow
                Write-Host "  >>> Enter root password when prompted: $rootPass <<<" -ForegroundColor Cyan
                $addKeyCmd = "mkdir -p /root/.ssh && chmod 700 /root/.ssh && echo '$labPubKey' >> /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys && echo key_installed"
                $savedEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
                $null = & ssh.exe @sshOptsPw "root@$($ptaVM.IPAddress)" $addKeyCmd 2>&1
                $pwExit = $LASTEXITCODE
                $ErrorActionPreference = $savedEAP
                if ($pwExit -eq 0) {
                    Write-Host "  [OK] Lab key installed -- retrying key auth..." -ForegroundColor Green
                } else {
                    Write-Host "  Password SSH exited $pwExit - will keep retrying key auth" -ForegroundColor DarkGray
                }
                continue
            }

            Write-Host "  [$elapsed min] Port 22 up - waiting for key auth..." -ForegroundColor DarkGray
        } else {
            Write-Host "  [$elapsed min] Booting installed OS..." -ForegroundColor DarkGray
        }
    }

    if (-not $ready) {
        throw "Timeout: SSH did not become reachable after the kickstart install. Check the VM console via the Proxmox UI."
    }

    # ================================================================
    # Step 8: Register in DeployedVMs.xml
    # ================================================================
    Write-Host "`n[Step 8] Registering $($ptaVM.Name)..." -ForegroundColor Yellow

    $deployedXml = "$PSScriptRoot\..\Config\DeployedVMs.xml"
    $deployedVMs = if (Test-Path $deployedXml) { Import-Clixml $deployedXml } else { @{} }
    $deployedVMs[$ptaVM.Name] = $vmid
    $deployedVMs | Export-Clixml $deployedXml

    Write-Host "  [OK] Registered in DeployedVMs.xml" -ForegroundColor Green

    # ================================================================
    # Step 9: Add DNS A record on DC01
    # ================================================================
    Write-Host "`n[Step 9] Adding $($ptaVM.Name) DNS A record on DC01..." -ForegroundColor Yellow
    $dcIP     = $Config.Network.DNS
    $dcUser   = "$($Config.Domain.NetBIOSName)\$($Config.Domain.DomainAdminUser)"
    $dcPass   = $Config.Domain.DomainAdminPass
    $ptaShort = $ptaVM.Name.ToLower()
    $zoneName = $Config.Domain.Name

    $dcCred = New-Object PSCredential($dcUser, (ConvertTo-SecureString $dcPass -AsPlainText -Force))
    try {
        Invoke-Command -ComputerName $dcIP -Credential $dcCred -ErrorAction Stop -ScriptBlock {
            param($name, $zone, $ip)
            Get-DnsServerResourceRecord -ZoneName $zone -Name $name -RRType A -ErrorAction SilentlyContinue |
                Remove-DnsServerResourceRecord -ZoneName $zone -Force -ErrorAction SilentlyContinue
            Add-DnsServerResourceRecordA -Name $name -ZoneName $zone -IPv4Address $ip `
                -TimeToLive ([TimeSpan]::FromHours(1))
            Write-Output "Created: $name.$zone -> $ip"
        } -ArgumentList $ptaShort, $zoneName, $ptaVM.IPAddress |
            ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
        Write-Host "  [OK] DNS A record: $ptaShort.$zoneName -> $($ptaVM.IPAddress)" -ForegroundColor Green
    } catch {
        Write-Warning "DNS record creation failed: $($_.Exception.Message)"
        Write-Warning "Add manually on DC01: Add-DnsServerResourceRecordA -Name $ptaShort -ZoneName $zoneName -IPv4Address $($ptaVM.IPAddress)"
    }

    $elapsed = (Get-Date) - $startTime
    Write-Host "`n$("=" * 60)" -ForegroundColor Green
    Write-Host "$($ptaVM.Name) ready - Rocky Linux 9 installed ($($elapsed.ToString('hh\:mm\:ss')))" -ForegroundColor Green
    Write-Host "  IP:   $($ptaVM.IPAddress)" -ForegroundColor Green
    Write-Host ("=" * 60) -ForegroundColor Green
}

Write-Host "`nAll PTA VMs created successfully." -ForegroundColor Green
if ($ptaVMs.Count -eq 1 -and $ptaVMs[0].Name -eq "PTA01") {
    Write-Host "Next: .\Scripts\11-InstallPTA-Primary.ps1 -PTANames @(""PTA01"")" -ForegroundColor Green
} elseif ($ptaVMs.Count -eq 1 -and $ptaVMs[0].Name -eq "PTA02") {
    Write-Host "Next: .\Scripts\11-InstallPTA-Secondary.ps1 -PTANames @(""PTA02"")" -ForegroundColor Green
} else {
    Write-Host "Next step 1: .\Scripts\11-InstallPTA-Primary.ps1 -PTANames @(""PTA01"")" -ForegroundColor Green
    Write-Host "Next step 2: .\Scripts\11-InstallPTA-Secondary.ps1 -PTANames @(""PTA02"")" -ForegroundColor Green
}
