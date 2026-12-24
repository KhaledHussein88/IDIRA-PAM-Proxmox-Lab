# Changelog

All notable changes to this project are documented here.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versioning is [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Fixed
- `Restart-LabVM` now requests a graceful Proxmox reboot by default, preserving pending Windows servicing and domain-join changes. Hard reset requires explicit `-Hard`; a failed reboot stops the deployment rather than falling back to a reset.

### Added
- Offline restart regression tests in `Tests/Restart-LabVM.Regression.ps1`.

## [2.0.0] - 2026-07-17

### Changed
- **Ported the entire lab from VMware Workstation Pro to Proxmox VE.** This is a breaking change to the config schema and helper module surface — see Migration notes below.
- `Helpers/VMwareHelper.psm1` replaced by `Helpers/ProxmoxHelper.psm1`: VM lifecycle (create/clone/start/stop/snapshot/delete), QEMU Guest Agent-based guest exec and file transfer, and Windows setup/OOBE polling, all via the Proxmox REST API (API token auth) instead of `vmrun`/VIX.
- `Helpers/GuestHelper.psm1` and `Helpers/CyberArkHelper.psm1` — `-VMXPath` (string) parameters replaced with `-Vmid` (int); VMs are now identified by Proxmox vmid, not a `.vmx` file path.
- `Scripts/01-CreateBaseVM.ps1` — builds the Windows Server base template on Proxmox: SATA disk + e1000 NIC (so Windows Setup needs no injected drivers, same rationale as the VMware version's SATA choice), autounattend ISO built locally then uploaded to Proxmox storage, QEMU Guest Agent installed from `virtio-win.iso` (mounted as a second CD-ROM) in place of VMware Tools.
- `Scripts/02-09`, `Teardown.ps1` — mechanical port of VM addressing (clone via Proxmox API, resize via config API instead of VMX text editing, guest scripts via Guest Agent exec) with no change to CyberArk installation logic.
- `Scripts/10-CreatePTAVM.ps1` / `Scripts/12-CreatePSMPVM.ps1` — Rocky Linux VMs now use **QEMU direct kernel boot** (`-kernel`/`-initrd`/`-append inst.ks=cdrom`), extracted from the Rocky Linux ISO and staged on the Proxmox node over SSH, replacing the old `WScript.Shell` isolinux keystroke-injection hack (which only worked because VMware Workstation has a GUI window to send keys into). Kickstart now ends with `poweroff` instead of `reboot` so the host detects install completion via VM power state alone, then clears the boot override and restarts normally into the installed OS from disk — fully headless throughout, no console interaction at any point.
- `Scripts/11-InstallPTA-Primary.ps1` / `11-InstallPTA-Secondary.ps1` / `13-InstallPSMP.ps1` / `Configure-PTACertificates.ps1` / `Configure-VaultSyslogToPTA.ps1` — Linux-side install steps are unchanged (pure SSH), Windows-side VM lookups (e.g. COMP01 cert import) now go through the Proxmox API.
- `Deploy-Lab.ps1`, `Setup-Lab.ps1` — orchestrator text and the config wizard now target Proxmox connection settings (API URL, node, token, storage, bridge) instead of VMware Workstation paths.
- `Config/LabConfig.psd1` — `VMware` block replaced by `Proxmox` block (`ApiUrl`, `Node`, `TokenId`, `TokenSecret`, `DiskStorage`, `IsoStorage`, `Bridge`, `TemplateFolder`, `TemplateName`, `SshHost`/`SshUser`/`SshKeyPath`/`PxebootPath` for the kickstart direct-kernel-boot flow); added `ISOs.VirtioWin`.
- `Templates/unattend-base.xml` — VMware Tools first-logon install step replaced with QEMU Guest Agent (from `virtio-win.iso`).

### Added
- `Helpers/ProxmoxHelper.psm1` functions: `Initialize-ProxmoxHelper`, `Invoke-ProxmoxAPI`, `Wait-ProxmoxTask`, `Get-NextVmid`, `Get-LabVMByName`, `Import-ProxmoxISO`, `New-LabVM`, `New-LabLinuxVM`, `New-LabVMFromTemplate`, `Start-LabVM`, `Stop-LabVM`, `Restart-LabVM`, `Remove-LabVM`, `New-LabVMSnapshot`, `Restore-LabVMSnapshot`, `Remove-AllLabVMSnapshots`, `Get-RunningLabVMs`, `Add-LabVMDisk`, `Set-LabVMResources`, `Set-LabVMCDRom`, `Wait-LabVMReady`, `Get-LabVMIPAddress`, `Invoke-LabVMGuestExec`, `Copy-FileToLabVM`, `Copy-FileFromLabVM`, `Invoke-LabVMPowerShell`, `Test-LabVMSetupComplete`, `Wait-LabVMSetupComplete`, `Send-ProxmoxNodeFile`, `Invoke-ProxmoxNodeSSH`, `Set-LabVMBootArgs`, `Clear-LabVMBootArgs`, `Get-LabVMPowerState`, `Wait-LabVMStopped`.
- `qemu-guest-agent` added to the PTA01/PSMP01 kickstart `%packages` (enabled in `%post`) — not required by the creation scripts themselves (which use SSH-based readiness polling, unchanged from the VMware version) but available for other Proxmox tooling.
- README: new "Direct Kernel Boot Prerequisites (PTA / PSMP)" section documenting the SSH-to-node requirement; Proxmox-specific prerequisites, config table, and script docs throughout.

### Migration notes
- `Config/LabConfig.psd1` needs its `Proxmox` block filled in (API URL, node, token, storage, bridge) before running any script — see README Configuration section.
- `10-CreatePTAVM.ps1`/`12-CreatePSMPVM.ps1` additionally need SSH access to the Proxmox node itself (`Proxmox.SshHost`/`SshUser`/`SshKeyPath`), separate from the API token.
- `Config/DeployedVMs.xml` now stores `name -> vmid` instead of `name -> vmxPath`; delete any existing file from a prior VMware-based run before redeploying.

## [1.4.0] - 2026-07-04

### Added
- `Deploy-Optional.ps1` — single menu/parameter-driven entry point for opt-in optional features, using supported tooling only (ActiveDirectory module + PVWA REST), idempotent, with WinRM retry and version-safe (PS 5.1/7) PVWA calls:
  - **VaultADObjects** — AD OU + Vault role groups + users.
  - **LDAPBindUser** — least-privilege AD bind user (List-Contents) stored as a PVWA account.
  - **ReconcileAccount** — AD reconcile account (Reset-Password + pwdLastSet rights) stored in PVWA.
  - **DiscoveryAccount** — AD accounts-discovery scan account (`svc-discovery`) stored in PVWA.
  - **PTACertificates** / **VaultPTASyslog** — expose the PTA-certificate and Vault→PTA-syslog scripts as Deploy-Optional features (dispatch to the backend scripts).

### Changed
- Renamed `Scripts/11b-ConfigurePTACertificates.ps1` → `Scripts/Configure-PTACertificates.ps1` and `Scripts/11c-ConfigureVaultSyslogToPTA.ps1` → `Scripts/Configure-VaultSyslogToPTA.ps1` (drop the b/c suffix; now dispatched from `Deploy-Optional.ps1`).

### Removed
- `Scripts/20-CreateVaultADObjects.ps1` (folded into `Deploy-Optional.ps1`) and the `Deploy-Lab.ps1` `CreateVaultADObjects` + `VaultPTASyslog` steps — optional features now live in `Deploy-Optional.ps1`.

## [1.3.0] - 2026-07-04

### Added
- `Scripts/20-CreateVaultADObjects.ps1` — optional, opt-in feature that creates an AD OU + the four Vault role groups (Admins/Users/Auditors/SafeManagers) and populates them with users (`vault_admin1..N`, etc.) for the Vault LDAP integration. Supported ActiveDirectory module only (redeploy/upgrade safe); idempotent.
- `Deploy-Lab.ps1` `CreateVaultADObjects` step (opt-in only — never auto-runs in `All`/`Full`).

## [1.2.0] - 2026-07-04

### Added
- `Scripts/11c-ConfigureVaultSyslogToPTA.ps1` — configures the complete Vault→PTA syslog chain for PSM session / Vault audit monitoring:
  - PTA side: `syslog_inbound` plain-TCP listener on 11514 + `enable_client_verification=false`, restart `appmgr`.
  - Vault side: `AllowNonStandardFWAddresses` firewall rule in `dbparm.ini [MAIN]` (required — the Vault firewall otherwise blocks its own outbound syslog) + `[SYSLOG]` section (`Syslog\PTA.xsl`), restart the Vault.
  - Verifies Vault→PTA reachability; backs up both config files. Defaults to `11514/TCP` (unsecured).
- `Deploy-Lab.ps1` `VaultPTASyslog` step (runs after `PTAInstall` in a Full deploy).

## [1.1.0] - 2026-07-04

### Added
- **PTA Disaster Recovery** support (Primary + Secondary with MongoDB replication).
  - `Scripts/11-InstallPTA-Primary.ps1` and `Scripts/11-InstallPTA-Secondary.ps1` (split from the former `11-InstallPTA.ps1`).
  - `Scripts/11b-ConfigurePTACertificates.ps1` — end-to-end CA certificate automation against the DC01 Enterprise CA (CSR generation, `certreq` submission, signed-chain install), shared DR DNS record creation, and Vault-admin credential storage via PVWA REST API.
  - `Scripts/README-PTA-DR.md` — full DR deployment and troubleshooting guide.
  - `PTA02` VM definition (192.168.100.41) in `Config/LabConfig.psd1`.
- `10-CreatePTAVM.ps1` supports multiple PTAs via `-PTANames`, with chrony time sync from DC01 and TCP 27017 opened in the kickstart firewall.

### Changed
- **PTA VMs bumped from 4 GB to 8 GB RAM.** At 4 GB the post-install JVM utilities (CSR generation, DR wizards) exhaust heap and hang once all PTA services are running.
- WebServer certificate template now carries **Client Authentication** EKU (required — MongoDB DR replication uses the PTA cert as a client cert for X.509 member auth).
- README documents PTA DR, the certificate automation, and the reconnect procedure for a re-imaged PTA.

### Fixed
- `Helpers/VMwareHelper.psm1` — removed manual quote-wrapping of vmrun path arguments that broke under .NET `ArgumentList` ("unknown file suffix").
- Scripts are ASCII-only so they parse under Windows PowerShell 5.1 (non-ASCII glyphs desynced string parsing).
- `certreq` submission uses `-q` (no GUI hang under WinRM) and republishes the CA CRL to avoid `CRYPT_E_REVOCATION_OFFLINE` denials.
- Root CA exported as PEM (PTA's openssl-based chain validation rejects DER).

### Removed
- `Scripts/11-InstallPTA.ps1` (superseded by the Primary/Secondary split).

## [1.0.0]

### Added
- Initial unattended deployment of the full CyberArk self-hosted lab on VMware Workstation: DC01, VAULT01, COMP01 (PVWA + CPM + PSM), PTA01, PSMP01.
- Master orchestrator `Deploy-Lab.ps1` with per-step execution.
- Teardown script and helper modules.

[2.0.0]: #200---2026-07-17
[1.4.0]: #140---2026-07-04
[1.3.0]: #130---2026-07-04
[1.2.0]: #120---2026-07-04
[1.1.0]: #110---2026-07-04
[1.0.0]: #100
