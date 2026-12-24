# Idira PAM Self-Hosted Lab — Proxmox VE

Automated deployment of a full Idira PAM self-hosted environment on Proxmox VE using PowerShell + the Proxmox REST API. Builds Windows Server 2022 and Rocky Linux 9 VMs from scratch, promotes a domain controller, and installs Vault, PVWA, CPM, PSM, PTA, and PSMP — all unattended.

> **Porting status:** this repo was ported from an earlier VMware Workstation version to Proxmox VE, including the Rocky Linux VM creation scripts (`10-CreatePTAVM.ps1`, `12-CreatePSMPVM.ps1`), which now use QEMU direct kernel boot for a fully headless kickstart install instead of VMware's GUI keystroke injection. See the [Direct Kernel Boot Prerequisites](#direct-kernel-boot-prerequisites-pta--psmp) section below for the one extra piece of setup this needs (SSH access to the Proxmox node itself).

---

## Architecture

| VM | Role | IP | RAM | Disk | OS |
|---|---|---|---|---|---|
| DC01 | Active Directory / DNS | 192.168.100.10 | 4 GB | 30 GB | Windows Server 2022 |
| VAULT01 | CyberArk Vault Server | 192.168.100.20 | 4 GB | 30 GB | Windows Server 2022 |
| COMP01 | PVWA + CPM + PSM | 192.168.100.30 | 8 GB | 60 GB | Windows Server 2022 |
| PTA01 | Privileged Threat Analytics (Primary) | 192.168.100.40 | 8 GB | 60 GB | Rocky Linux 9 |
| PTA02 | Privileged Threat Analytics (Secondary / DR) | 192.168.100.41 | 8 GB | 60 GB | Rocky Linux 9 |
| PSMP01 | PSM for SSH Proxy | 192.168.100.50 | 4 GB | 40 GB | Rocky Linux 9 |

**Network:** Proxmox bridge `vmbr1` (isolated lab segment), subnet `192.168.100.0/24`  
**Domain:** `cyberark.lab`  
**PVWA:** `https://comp01.cyberark.lab/PasswordVault/v10/logon/cyberark`

> PTA01, PTA02, and PSMP01 are optional. The base lab (DC01 + VAULT01 + COMP01) deploys without them. PTA02 is only needed to test PTA Disaster Recovery — see [Scripts/README-PTA-DR.md](Scripts/README-PTA-DR.md).

> **PTA VMs require 8 GB RAM each.** At 4 GB the post-install JVM utilities (CSR generation, DR wizards) run out of heap and hang once all PTA services are running.

---

## Prerequisites

### Software (on the host machine)

- **Proxmox VE** 8.x — a running node reachable over HTTPS from the machine running these scripts, plus an **API token** (Datacenter → Permissions → API Tokens) with VM admin rights on the target node/pool
- **PowerShell 5.1** (built into Windows) or **PowerShell 7+** — run as **Administrator**
- **Windows Server 2022 Evaluation ISO** — free download from Microsoft:  
  [https://www.microsoft.com/en-us/evalcenter/evaluate-windows-server-2022](https://www.microsoft.com/en-us/evalcenter/evaluate-windows-server-2022)  
  Download the **64-bit ISO** edition. Place it at the path configured in `Config\LabConfig.psd1` (`ISOs.WindowsServer`) — this is a local path on the automation host; the script uploads it to Proxmox storage automatically.
- **virtio-win ISO** — provides the QEMU Guest Agent installer (Proxmox's equivalent of VMware Tools):  
  [https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/)  
  Configured as `ISOs.VirtioWin` in `LabConfig.psd1`.
- **Rocky Linux 9 minimal ISO** — required for PTA01 and PSMP01 only:  
  configured as `ISOs.RockyLinux` in `LabConfig.psd1`

### Idira PAM Installation Files

Idira installers require a valid partner or customer account. Download from the **Idira PAM Marketplace**:  
[https://marketplace.cyberark.com](https://marketplace.cyberark.com)

Download the **Self-Hosted PAM** package for your version (v14 or v15). The zip contains separate installer folders for Vault, PVWA, CPM, and PSM — extract them into `Installers\` following the folder structure shown below.

### CyberArk Vault Keys and License

The Vault requires cryptographic key files and a license file before it can start. These are provided separately from the installer.

**License:** Obtained from CyberArk when you register your deployment. Place it at:
```
Installers\License\License.xml
```

**Vault keys:** Generated using the **PAKeyGenerator** utility, included in the Vault installer package. Run it once on any Windows machine to produce the master and operator key sets:

1. Extract the Vault installer package
2. Locate `PAKeyGenerator.exe` (typically in the `Server\` folder)
3. Run it and follow the prompts — it will generate two sets of key files
4. Place the output into:
   ```
   Installers\keys\master\     ← master key set (recprv.key, recpub.key, rndbase.dat, server.key)
   Installers\keys\operator\   ← operator key set (recpub.key, rndbase.dat, server.key)
   ```

Full documentation for PAKeyGenerator:  
[https://docs.cyberark.com/pam-self-hosted/latest/en/content/pasimp/pakeygenerator-utility.htm](https://docs.cyberark.com/pam-self-hosted/latest/en/content/pasimp/pakeygenerator-utility.htm)

> Keep the master key set secure — it is required to recover the Vault if the operator key is lost. In a lab environment, store both sets locally.

### Host WinRM Configuration (required — one-time manual setup)

`01-CreateBaseVM.ps1` connects to the template VM over WinRM once Windows Setup finishes (the QEMU Guest Agent, installed from `virtio-win.iso` during first logon, is what tells the host the VM's IP address — WinRM itself is enabled by the unattended install, same as before). Before running the deployment, run the following commands **on the host machine as Administrator**:

```powershell
# 1. Enable WinRM on the host
winrm quickconfig -q

# 2. Trust hosts for WinRM connections — choose one option:

# Option A (simplest): trust all hosts — safe for a private lab network
Set-Item WSMan:\localhost\Client\TrustedHosts -Value '*' -Force

# Option B (specific IP): trust only the template VM's IP
#   Once the guest agent reports the VM's IP (visible via the Proxmox UI's Summary
#   tab, or Get-LabVMIPAddress), use that IP here
Set-Item WSMan:\localhost\Client\TrustedHosts -Value '<template-vm-ip>' -Force
```

WinRM on the **guest VMs** is configured automatically by the unattended install (`unattend-base.xml` runs `Enable-PSRemoting` and `winrm quickconfig` on first boot) — no manual steps required inside any VM.

### Direct Kernel Boot Prerequisites (PTA / PSMP)

`10-CreatePTAVM.ps1` and `12-CreatePSMPVM.ps1` drive their Rocky Linux kickstart installs via QEMU's direct kernel boot (`-kernel`/`-initrd`/`-append`) — this is what lets the install run fully headless, with no console/keystroke interaction needed. It requires **SSH access to the Proxmox node itself** (separate from the API token), since the scripts extract `vmlinuz`/`initrd.img` from the Rocky Linux ISO and stage them on the node's filesystem before pointing the VM at them.

Set these in `Config\LabConfig.psd1` under `Proxmox`:

| Setting | Default | Description |
|---|---|---|
| `Proxmox.SshHost` | `192.168.1.50` | Proxmox node's IP/hostname for SSH (usually the same host as `ApiUrl`) |
| `Proxmox.SshUser` | `root` | SSH user on the node |
| `Proxmox.SshKeyPath` | *(empty)* | Path to a private key, if not using the default SSH agent/config |
| `Proxmox.PxebootPath` | `/var/lib/vz/pxeboot` | Scratch directory on the node for staged kernel/initrd files |

Passwordless (key-based) root SSH to the node is the simplest setup — add your automation host's public key to the node's `/root/.ssh/authorized_keys` once, the same way you'd set up any other SSH automation target.

### CyberArk Installer Files

You need a valid CyberArk license and installer package (v14+). Place files under `Installers\` with this exact structure:

```
Installers\
├── Server\                        # Vault server
│   ├── setup.exe
│   └── ...
├── Client\Client\                 # PrivateArk Client
│   ├── setup.exe
│   └── ...
├── PVWA\                          # PVWA component
│   └── InstallationAutomation\
│       ├── PVWA_Prerequisites.ps1
│       ├── PVWAInstallation.ps1
│       ├── PVWARegisterComponent.ps1
│       ├── PVWA_Hardening.ps1
│       └── Registration\
│           └── PVWARegisterComponentConfig.xml
├── CPM\                           # Central Policy Manager
│   └── InstallationAutomation\
│       ├── CPM_PreInstallation.ps1
│       ├── CPMInstallation.ps1
│       ├── CPMRegisterCommponent.ps1
│       ├── CPM_Hardening.ps1
│       └── Registration\
│           └── CPMRegisterComponentConfig.xml
├── PSM\                           # Privileged Session Manager
│   └── InstallationAutomation\
│       ├── Execute-Stage.ps1
│       ├── Readiness\
│       ├── Prerequisites\
│       ├── Installation\
│       ├── PostInstallation\
│       ├── Hardening\
│       └── Registration\
│           └── RegistrationConfig.xml
├── PTA\                           # Privileged Threat Analytics (optional)
│   ├── pta_installer.sh
│   ├── pta-<version>.tgz
│   ├── pta-selinux-policy-<version>.el9.noarch.rpm
│   └── sshpass-<version>.el9.x86_64.rpm
├── PSMP\                          # PSM for SSH Proxy (optional)
│   └── ...
├── keys\
│   ├── master\                    # recprv.key, recpub.key, rndbase.dat, server.key
│   └── operator\                  # recpub.key, rndbase.dat, server.key
└── License\
    └── License.xml
```

### Silent Install Response Files

The Vault installer uses two recorded response files (`Helpers\setup.iss` and `Helpers\Setup-client.iss`) to drive the silent install. **Both files are already included in this repo** — no action needed.

If you ever switch to a different CyberArk version and the installer wizard changes, regenerate them by running the installer in record mode:

```powershell
# Record Vault server install
.\Installers\Server\setup.exe /r /f1".\Helpers\setup.iss"

# Record PrivateArk Client install
.\Installers\Client\Client\setup.exe /r /f1".\Helpers\Setup-client.iss"
```

---

## Configuration

### `Config\LabConfig.psd1`
Main configuration — Proxmox connection, VM specs, network, domain, and media paths.

| Setting | Default | Description |
|---|---|---|
| `Proxmox.ApiUrl` | `https://192.168.1.50:8006/api2/json` | Proxmox REST API endpoint |
| `Proxmox.Node` | `pve` | Target Proxmox node name |
| `Proxmox.TokenId` | `automation@pve!labtoken` | API token ID (`user@realm!tokenname`) |
| `Proxmox.TokenSecret` | *(uuid)* | API token secret — from Datacenter → Permissions → API Tokens |
| `Proxmox.DiskStorage` | `local-lvm` | Storage pool for VM disks |
| `Proxmox.IsoStorage` | `local` | Storage pool for uploaded ISOs |
| `Proxmox.Bridge` | `vmbr1` | Isolated bridge the lab VMs attach to |
| `Proxmox.TemplateFolder` | `F:\LabBuild\Templates` | Local scratch folder for building the autounattend ISO |
| `Proxmox.TemplateName` | `WS2022-Tmpl` | Name of the base template VM |
| `Proxmox.SshHost` | `192.168.1.50` | Node SSH access — see [Direct Kernel Boot Prerequisites](#direct-kernel-boot-prerequisites-pta--psmp) |
| `Proxmox.PxebootPath` | `/var/lib/vz/pxeboot` | Node-side scratch dir for staged kickstart kernel/initrd |
| `Domain.Name` | `cyberark.lab` | AD domain FQDN |
| `Domain.DomainAdminPass` | `Cyberark!Local2024` | Domain admin password |
| `LocalAdmin.Password` | `Cyberark!Local2024` | Local admin password on all VMs |
| `CyberArkMedia.BasePath` | `F:\VMWare\CyberArk-VMware-Lab\Installers` | Root of installer files |

### `Config\CyberArkConfig.psd1`
CyberArk-specific settings — Vault address, admin credentials, component install paths.

| Setting | Default | Description |
|---|---|---|
| `Vault.AdminPassword` | `Cyberark1` | Vault Administrator password |
| `Vault.MasterPassword` | `Cyberark1` | Vault Master password |
| `Vault.VaultAddress` | `192.168.100.20` | VAULT01 IP |
| `Vault.VaultPort` | `1858` | Vault communication port |

---

## Deployment

### Base lab (Vault + PVWA + CPM + PSM)

```powershell
.\Deploy-Lab.ps1
```

### Full lab including PTA and PSMP

```powershell
.\Deploy-Lab.ps1 -Steps Full
```

### Individual steps

```powershell
.\Deploy-Lab.ps1 -Steps BaseVM
.\Deploy-Lab.ps1 -Steps DeployVMs
.\Deploy-Lab.ps1 -Steps DomainController
.\Deploy-Lab.ps1 -Steps DomainJoin
.\Deploy-Lab.ps1 -Steps VaultInstall
.\Deploy-Lab.ps1 -Steps PVWAInstall
.\Deploy-Lab.ps1 -Steps CPMInstall
.\Deploy-Lab.ps1 -Steps PSMInstall
.\Deploy-Lab.ps1 -Steps CreatePTAVM, PTAInstall
.\Deploy-Lab.ps1 -Steps CreatePSMPVM, PSMPInstall
```

Multiple steps can be combined:
```powershell
.\Deploy-Lab.ps1 -Steps VaultInstall, PVWAInstall, CPMInstall
```

> **PTA scope of `Deploy-Lab.ps1`:** `CreatePTAVM` builds **PTA01** only and `PTAInstall` runs the **Primary** install (`11-InstallPTA-Primary.ps1`). The PTA **Secondary** and **certificate/DR** steps are intentionally *not* orchestrator steps — run them as standalone scripts when testing Disaster Recovery:
> ```powershell
> .\Scripts\10-CreatePTAVM.ps1 -PTANames @("PTA02")          # add the Secondary VM
> .\Scripts\11-InstallPTA-Secondary.ps1                       # install the Secondary
> .\Deploy-Optional.ps1 -Feature PTACertificates -PTAPrimaryName PTA01 -PTASecondaryName PTA02
> ```
> See [Scripts/README-PTA-DR.md](Scripts/README-PTA-DR.md) for the full DR flow.

---

## What Each Script Does

### `Scripts\01-CreateBaseVM.ps1` — Base Template VM
- Creates a new VM (`WS2022-Tmpl`) on Proxmox via the REST API (SATA disk + e1000 NIC, so Windows Setup needs no injected drivers)
- Generates an unattended install ISO locally using Windows IMAPI2 (no external tools needed), then uploads it to Proxmox storage
- Boots from the Windows Server 2022 ISO and performs a fully unattended OS install
- Installs QEMU Guest Agent from `virtio-win.iso` (mounted as a second CD-ROM) during first logon, then verifies it over WinRM
- Sysprepped and powered off — ready to clone

### `Scripts\02-DeployVMs.ps1` — Deploy Lab VMs
- Clones `WS2022-Tmpl` into DC01, VAULT01, and COMP01 via the Proxmox clone API
- Configures each VM with static IP, hostname, and DNS via guest PowerShell
- Saves VM ids to `Config\DeployedVMs.xml` for use by subsequent scripts

### `Scripts\04-DeployDC.ps1` — Domain Controller
- Installs the AD DS role on DC01
- Promotes DC01 to a domain controller for `cyberark.lab`
- Configures DNS and waits for AD services to stabilise
- Reboots automatically

### `Scripts\05-DomainJoin.ps1` — Domain Join
- Joins COMP01 to `cyberark.lab` (VAULT01 stays standalone — Vault must not be domain-joined)
- Reboots after joining

### `Scripts\06-InstallVault.ps1` — CyberArk Vault
- Copies Vault installer, keys, and license file to VAULT01
- Runs `setup.exe` silently using the recorded `Helpers\setup.iss`
- Installs PrivateArk Client using `Helpers\Setup-client.iss`
- Opens port 1858 in Windows Firewall
- Reboots VAULT01

### `Scripts\07-InstallPVWA.ps1` — PVWA
- Transfers and extracts the PVWA installer to COMP01
- Runs `PVWA_Prerequisites.ps1` (IIS, .NET, Windows features)
- Runs `PVWAInstallation.ps1`
- Patches registration config with Vault IP and admin user
- Runs `PVWARegisterComponent.ps1` to register with Vault
- Runs `PVWA_Hardening.ps1` (TLS, IIS header suppression)
- Adds an Edge bookmark on the host: `https://comp01.cyberark.lab/PasswordVault/v10/logon/cyberark`

### `Scripts\08-InstallCPM.ps1` — CPM
- Transfers and extracts the CPM installer to COMP01
- Runs `CPM_PreInstallation.ps1`
- Runs `CPMInstallation.ps1`
- Patches registration config and runs `CPMRegisterCommponent.ps1`
- Runs `CPM_Hardening.ps1`

### `Scripts\09-InstallPSM.ps1` — PSM
- Installs the RDS-RD-Server Windows role (required by PSM) and reboots if needed
- Transfers and extracts the PSM installer to COMP01
- Pre-reboot stages: Readiness check → Prerequisites → Installation (may trigger another reboot)
- Post-reboot stages: PostInstallation → Hardening → Registration with Vault

### `Scripts\10-CreatePTAVM.ps1` — Create PTA01 VM
- Creates a Rocky Linux 9 VM on Proxmox (virtio-scsi disk + virtio NIC) using a kickstart-based unattended install
- Boots via QEMU direct kernel boot (`-kernel`/`-initrd`/`-append inst.ks=cdrom`) — fully headless, no console interaction needed
- Configures static IP `192.168.100.40`, SSH key pair for automation

### `Scripts\11-InstallPTA-Primary.ps1` — Install PTA Primary
- Copies PTA installer files to PTA01 via SCP
- Runs the PTA installer and post-install configuration wizard
- Registers PTA with Vault and PVWA
- Imports PVWA SSL cert into PTA's JVM cacerts (required for PTA → PVWA HTTPS)
- Imports PTA SSL cert into COMP01's Trusted Root store (required for PVWA → PTA HTTPS)
- Deploys DiamondWebApp (PTA web UI)

### `Scripts\11-InstallPTA-Secondary.ps1` — Install PTA Secondary
- Performs the DR-oriented secondary install flow for PTA02
- Prepares the secondary host for replication and minimal PTA DB operation
- Opens TCP 27017 (MongoDB replication) required for DR pairing

### `Scripts\Configure-PTACertificates.ps1` — PTA CA Certificates (optional / DR)
Exposed as the **`PTACertificates`** feature of `Deploy-Optional.ps1`; also runnable directly.
- Fully automates issuing CA-signed certificates to PTA from the lab's DC01 Enterprise CA — no manual CSR handling
- Configures the CA: enables SAN-from-request, republishes the CRL, and adds **Client Authentication** EKU to the WebServer template (required — MongoDB DR replication uses the cert as a client cert)
- Creates the shared DR DNS record (`pta.cyberark.lab` → Primary IP) on DC01
- Per PTA server: syncs the clock, generates a CSR, submits it to the CA (`certreq`), and installs the signed chain (root exported as PEM)
- Stores the Vault admin credential in a PVWA safe via REST API as a secure-retrieval demonstration
- Usage: `.\Deploy-Optional.ps1 -Feature PTACertificates -PTAPrimaryName PTA01 -PTASecondaryName PTA02` (omit secondary for a single PTA)

### `Scripts\Configure-VaultSyslogToPTA.ps1` — Vault → PTA Syslog (session monitoring)
Exposed as the **`VaultPTASyslog`** feature of `Deploy-Optional.ps1`; also runnable directly. Configures the complete Vault→PTA syslog chain so PSM session and Vault audit events reach PTA:
- **PTA side** (via SSH): sets `syslog_inbound` to a plain-TCP listener on 11514 (drops the same-port TLS entry) and `enable_client_verification=false`, then restarts `appmgr` so the unsecured listener binds
- **Vault side** (via QEMU Guest Agent): adds the `AllowNonStandardFWAddresses` rule to `dbparm.ini [MAIN]` (the Vault's hardened firewall blocks its own outbound syslog without it) and writes the `[SYSLOG]` section (`Syslog\PTA.xsl`, PTA IP/port/protocol, message-code filter), then restarts the Vault
- Verifies `Test-NetConnection` Vault→PTA succeeds; backs up both config files first
- Defaults to `11514/TCP` (unsecured, lab). For a secured channel use TLS + a trusted connection
- Usage: `.\Deploy-Optional.ps1 -Feature VaultPTASyslog` (or `-SyslogPort 11514 -SyslogProtocol TCP`)

### `Scripts\12-CreatePSMPVM.ps1` — Create PSMP01 VM
- Creates a Rocky Linux 9 VM on Proxmox (virtio-scsi disk + virtio NIC) using a kickstart-based unattended install
- Boots via QEMU direct kernel boot, same headless approach as `10-CreatePTAVM.ps1`
- Configures static IP `192.168.100.50`, SSH key pair for automation

### `Scripts\13-InstallPSMP.ps1` — Install PSMP
- Copies PSMP installer to PSMP01 via SCP
- Installs PSMP and registers it with Vault

### `Deploy-Optional.ps1` — Optional lab features (AD / LDAP / reconcile)
Single menu/parameter-driven entry point for **opt-in** add-ons that are not part of the base lab. Supported tooling only (ActiveDirectory module on DC01 + PVWA REST) — nothing edited on the appliances, so it's redeploy/upgrade safe. Every feature is idempotent.
- **VaultADObjects** — AD OU + the four Vault role groups (Admins/Users/Auditors/SafeManagers) populated with users (`vault_admin1..N`, etc.)
- **LDAPBindUser** — least-privilege AD bind user (List-Contents) stored as a PVWA account (for Vault/PTA LDAP); optional `-GrantPTAAppUserRead`
- **ReconcileAccount** — AD reconcile account (Reset-Password + pwdLastSet rights) stored in PVWA
- **DiscoveryAccount** — AD accounts-discovery scan account (`svc-discovery`) stored in PVWA
- **PTACertificates** — issue + install CA-signed PTA certs from DC01 (DR-ready) — dispatches to `Scripts\Configure-PTACertificates.ps1`
- **VaultPTASyslog** — configure Vault→PTA syslog forwarding — dispatches to `Scripts\Configure-VaultSyslogToPTA.ps1`

```powershell
.\Deploy-Optional.ps1                                   # interactive menu
.\Deploy-Optional.ps1 -ListFeatures
.\Deploy-Optional.ps1 -Feature VaultADObjects,LDAPBindUser -GrantPTAAppUserRead
.\Deploy-Optional.ps1 -Feature ReconcileAccount
.\Deploy-Optional.ps1 -Feature DiscoveryAccount
.\Deploy-Optional.ps1 -Feature PTACertificates -PTAPrimaryName PTA01 -PTASecondaryName PTA02
.\Deploy-Optional.ps1 -Feature VaultPTASyslog
```
> The final config — Vault external directory + AD-group→authorization mapping, linking the reconcile account to a platform, and referencing the discovery account in an Accounts Discovery scan (plus scan rights on the targets) — is done in PrivateArk Client / PVWA (supported UI; no REST endpoint), so it is not scripted.

---

## Post-Deployment Steps

### PTA — SSL Certificate Trust

Out of the box PTA uses a self-signed certificate, and PVWA validates it before displaying security events — which fails with self-signed certs (**CAWS00001E**). Two options:

**Quick (lab only):** disable validation in PVWA — **Administration → Options → General → SecurityModuleTrustedConnectionEnabled = `No`**, then Apply.

**Proper (automated):** run `.\Deploy-Optional.ps1 -Feature PTACertificates` to issue PTA a certificate from the lab's DC01 Enterprise CA. COMP01 (domain-joined) already trusts that CA root, so you can leave `SecurityModuleTrustedConnectionEnabled = Yes`. This is also **required for PTA DR** (the MongoDB replica set uses the cert for X.509 member auth).

### PTA Disaster Recovery (optional)

To pair a Primary + Secondary PTA with MongoDB replication, follow [Scripts/README-PTA-DR.md](Scripts/README-PTA-DR.md). Summary:

1. `10-CreatePTAVM.ps1 -PTANames @("PTA01","PTA02")` — create both VMs
2. `11-InstallPTA-Primary.ps1` then `11-InstallPTA-Secondary.ps1`
3. `.\Deploy-Optional.ps1 -Feature PTACertificates -PTAPrimaryName PTA01 -PTASecondaryName PTA02` — certs (with clientAuth EKU) + shared DNS
4. `minimalPrepwiz.sh` on PTA02, then `setupPrimary.sh` on PTA01 (**run each once** — see below)
5. Verify `/opt/pta/mode/primary` (PTA01) and `/opt/pta/mode/secondary` (PTA02)

> **Run the DR wizards once.** `setupPrimary.sh` bootstraps from a clean *standalone* ptadb; a failed re-run leaves ptadb in an uninitialized replica-set state ("not primary"). Recovery without re-imaging: `sed -i '/^replication:/,/replSetName/d' /etc/opt/pta/ptadb/ptadb.conf && systemctl restart ptadb`.

> **Reconnecting a re-imaged PTA to an existing Vault/PVWA:** if PVWA shows the fresh PTA disconnected (JWT `token not valid` / `Error getting Vault Server version`), run `/opt/pta/utility/vaultPermissionsValidation.sh` and answer `y` to recreate the stale `PTAApp` Vault user, restart PTA services, then log in to PVWA to re-sync.

---

## Reboot behavior and regression tests

`Restart-LabVM` now uses Proxmox's graceful reboot endpoint by default. It allows up to 300 seconds for the guest to shut down and waits for the Proxmox task result. The deployment scripts continue to wait for guest-agent readiness after reboot. A failed graceful reboot stops the current deployment step; it never automatically triggers a hard reset. For recovery of an unresponsive lab VM only, use `Restart-LabVM -Vmid <vmid> -Hard` after initializing the helper.

Run the restart regression tests from the repository root in Windows PowerShell 5.1 or PowerShell 7+:

```powershell
.\Tests\Restart-LabVM.Regression.ps1
```

The tests stub REST calls and use a dummy configuration; no Proxmox host, credentials, or running VM is required.

## Teardown

Destroys all lab VMs and frees disk space. The base template is preserved by default.

```powershell
# Destroy lab VMs (prompts for confirmation)
.\Scripts\Teardown.ps1

# Destroy lab VMs without prompt
.\Scripts\Teardown.ps1 -Force

# Also destroy the base template
.\Scripts\Teardown.ps1 -Force -IncludeTemplate
```

If VMs fail to start after a Proxmox node reboot or crash, check for locked disk images or a stale HA/replication state via the Proxmox UI (**Datacenter → node → task log**), or from the CLI:

```bash
# On the Proxmox node - check VM lock state
qm list
qm unlock <vmid>   # only if 'qm list' shows a stuck lock
```

---

## Accessing the Lab

| Resource | URL / Address |
|---|---|
| PVWA | `https://comp01.cyberark.lab/PasswordVault/v10/logon/cyberark` |
| Vault | `192.168.100.20:1858` |
| PTA (Primary) | `https://192.168.100.40:8443` |
| PTA (Secondary / DR) | `192.168.100.41` (ptadb only — no web UI by design) |
| Domain | `cyberark.lab` |
| Admin user | `CYBERARKLAB\Administrator` |

> The PVWA certificate (`comp01.cyberark.lab`) is trusted automatically by Windows during installation. Access via the hostname above to avoid browser warnings.

---

## Repository Structure

```
CyberArk-VMware-Lab\
├── Config\
│   ├── LabConfig.psd1          # Proxmox connection, VM, network, domain settings
│   └── CyberArkConfig.psd1     # CyberArk component settings
├── Helpers\
│   ├── ProxmoxHelper.psm1      # Proxmox REST API wrapper, VM lifecycle + QEMU Guest Agent functions
│   ├── GuestHelper.psm1        # Guest file copy, WinRM helpers
│   ├── RemotingHelper.psm1     # PowerShell remoting helpers
│   ├── CyberArkHelper.psm1     # CyberArk service/credential helpers
│   ├── NetworkHelper.psm1      # Network connectivity helpers
│   ├── setup.iss               # Recorded silent install — Vault server
│   └── Setup-client.iss        # Recorded silent install — PrivateArk Client
├── Scripts\
│   ├── 01-CreateBaseVM.ps1
│   ├── 02-DeployVMs.ps1
│   ├── 04-DeployDC.ps1
│   ├── 05-DomainJoin.ps1
│   ├── 06-InstallVault.ps1
│   ├── 07-InstallPVWA.ps1
│   ├── 08-InstallCPM.ps1
│   ├── 09-InstallPSM.ps1
│   ├── 10-CreatePTAVM.ps1
│   ├── 11-InstallPTA-Primary.ps1
│   ├── 11-InstallPTA-Secondary.ps1
│   ├── Configure-PTACertificates.ps1
│   ├── Configure-VaultSyslogToPTA.ps1
│   ├── README-PTA-DR.md          # PTA Disaster Recovery guide
│   ├── 12-CreatePSMPVM.ps1
│   ├── 13-InstallPSMP.ps1
│   └── Teardown.ps1
├── Templates\
│   └── unattend-base.xml       # Windows unattended install template
├── Installers\                 # CyberArk media — not included, see Prerequisites
├── Setup-Lab.ps1               # Interactive config wizard (Proxmox connection, ISOs, network)
├── Deploy-Lab.ps1              # Master orchestrator (base lab)
└── Deploy-Optional.ps1         # Optional opt-in features (AD/LDAP/reconcile)
```

---

## Notes

- **Deployment time:** ~2–3 hours for base lab; ~3–4 hours for full lab including PTA and PSMP
- **Host RAM:** 16 GB minimum for base lab; 32 GB recommended for full lab. Add a second PTA (PTA02, 8 GB) only when testing DR. (Applies to the Proxmox node, not the machine running these scripts.)
- **Re-runnable:** Every script checks for existing state and skips completed steps, so individual scripts are safe to re-run after a partial failure. **Exception:** the PTA DR wizards (`minimalPrepwiz.sh` / `setupPrimary.sh`) must be run once — see the DR notes above.
- **CyberArk version:** Tested with CyberArk v14/v15 component packages
- **Proxmox bridge:** `vmbr1` (or whatever you set `Proxmox.Bridge` to) should be an isolated bridge with no physical uplink, dedicated to the lab network `192.168.100.0/24` — keep it off your management/home network.
- **PTA DR:** Full Disaster Recovery walkthrough and troubleshooting in [Scripts/README-PTA-DR.md](Scripts/README-PTA-DR.md).
