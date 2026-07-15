# Parallels RAS CFP Proxmox Provider Setup Guide

**Script:** `Parallels-RAS-CFP-Proxmox-Advanced-Versioning.ps1`  
**Target version:** `v2.4.2`  
**Mode:** API-only native Proxmox snapshot versioning  
**Default install folder:** `C:\CFP Script`

---

## 1. Overview

This provider script connects Parallels RAS to Proxmox VE through the Proxmox API.

The current design is deliberately simple:

- RAS template versions use **native Proxmox snapshots**.
- The RAS source template remains a **normal Proxmox VM**.
- RAS clones are created from the selected Proxmox snapshot.
- Clone delete/recreate is handled through the Proxmox API.
- Recreate can preserve the VM network adapter config/MAC address.
- Maintenance mode waits for Proxmox rollback locks before starting the VM.
- Local JSON state is reconciled against live Proxmox inventory.

---

## 2. Required files

Only these two files need to be copied to the RAS server script folder:

```text
C:\CFP Script\Parallels-RAS-CFP-Proxmox-Advanced-Versioning.ps1
C:\CFP Script\Proxmox-RAS-CFP-Config.json
```

The RAS Console custom provider should point to:

```text
C:\CFP Script\Parallels-RAS-CFP-Proxmox-Advanced-Versioning.ps1
```

Supporting documentation files can be kept anywhere.

---

## 3. Runtime files created by the provider

These files are created automatically beside the script:

| File | Purpose |
|---|---|
| `Proxmox-RAS-Provider.log` | Provider log. |
| `Proxmox-RAS-CloneState.json` | Clone task and tracked clone state. |
| `Proxmox-RAS-VersionRegistry.json` | RAS version to Proxmox snapshot mapping. |
| `Proxmox-RAS-MaintenanceState.json` | Maintenance-mode tracking. |
| `Proxmox-RAS-TemplateState.json` | Logical RAS template state. |
| `Proxmox-RAS-RecreateMacState.json` | Temporary network config state for recreate. |

Do not manually edit these during active provisioning.

---

## 4. Proxmox source VM requirements

Create a normal Proxmox VM first. The provider does not create the original gold image.

| Requirement | Value |
|---|---|
| VM type | Normal Proxmox VM |
| Proxmox template conversion | Do not use |
| Snapshot support | Required |
| Disk state | Normal `vm-<VMID>-disk-*` volumes |
| VM power state for version/clone work | Powered off |
| Guest agent | Recommended |
| RAS Agent | Installed/prepared as required for your RAS workflow |

Check snapshot support:

```bash
pvesh get /nodes/pve1/qemu/<VMID>/feature --feature snapshot
```

Expected:

```text
hasFeature 1
```

---

## 5. Provider connection settings

The Proxmox API connection details are entered in the RAS provider settings.

| Field | Example | Purpose |
|---|---|---|
| Host / endpoint | `172.16.0.25:8006` | Proxmox API endpoint |
| Username | `ras@pam` | API token user |
| Token name | `ras` | API token ID/name |
| Token secret | `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx` | API token secret |
| Node | `pve1` | Proxmox node name, if exposed by the RAS provider UI |

The config file does not contain real token secrets.

---

## 6. Recommended config file

Create:

```text
C:\CFP Script\Proxmox-RAS-CFP-Config.json
```

Recommended testing config:

```json
{
  "log_level": "Debug",
  "native_snapshot_versioning": true,
  "treat_stop_as_delete_for_tracked_clones": true,
  "auto_start_completed_tracked_clones": false,
  "post_clone_reboot": true,
  "post_clone_reboot_method": "reboot",
  "post_clone_reboot_settle_seconds": 60,
  "preserve_mac_on_recreate": true,
  "preserve_mac_state_ttl_minutes": 240,
  "rollback_lock_wait_on_start": true
}
```

For stable running, change:

```json
"log_level": "Error"
```

---

## 7. Log level options

| Level | Aliases | Use |
|---|---|---|
| `Error` | — | Normal running. Keeps logs small. |
| `Warn` | `Warning` | Light troubleshooting. |
| `Info` | `Information` | General diagnostics. |
| `Debug` | `Verbose`, `Trace` | Full troubleshooting: RAS JSON-RPC, API calls, clone/delete/state flow. |

`PROVIDER-START` always logs so you can confirm version and config.

---

## 8. Config option reference

| Option | Type | Recommended | Description |
|---|---:|---:|---|
| `log_level` | string | `Debug` for testing, `Error` for stable running | Controls provider log verbosity. |
| `native_snapshot_versioning` | boolean | `true` | Keeps the provider in native snapshot mode. |
| `treat_stop_as_delete_for_tracked_clones` | boolean | `true` | Treats a RAS stop request for a tracked clone as a remove/delete request. |
| `auto_start_completed_tracked_clones` | boolean | `false` | Prevents completed clones from being restarted by provider polling after RAS stops/removes them. |
| `post_clone_reboot` | boolean | `true` | Reboots a new clone once after it first gets an IP address. |
| `post_clone_reboot_method` | string | `reboot` | Use `reboot` or `reset`. `reboot` is preferred. |
| `post_clone_reboot_settle_seconds` | integer | `60` | Wait time after the post-clone reboot. Valid range is clamped internally. |
| `preserve_mac_on_recreate` | boolean | `true` | Captures the old VM network adapter config during recreate and applies it to the replacement VM. |
| `preserve_mac_state_ttl_minutes` | integer | `240` | How long recreate network state is kept before cleanup. |
| `rollback_lock_wait_on_start` | boolean | `true` | Documents that rollback-lock wait behaviour is enabled for maintenance mode starts. |

There are no shell/SSH/LVM-style options in the recommended current config.

---

## 9. Deployment

```powershell
New-Item -Path "C:\CFP Script" -ItemType Directory -Force

Copy-Item ".\Parallels-RAS-CFP-Proxmox-Advanced-Versioning.ps1" `
  "C:\CFP Script\Parallels-RAS-CFP-Proxmox-Advanced-Versioning.ps1" -Force

Copy-Item ".\Proxmox-RAS-CFP-Config.json" `
  "C:\CFP Script\Proxmox-RAS-CFP-Config.json" -Force

Get-Content "C:\CFP Script\Proxmox-RAS-CFP-Config.json" -Raw | ConvertFrom-Json

Clear-Content "C:\CFP Script\Proxmox-RAS-Provider.log" -ErrorAction SilentlyContinue
Restart-Service "RAS Provider Service"
```

Expected startup marker:

```text
[v2.4.2] [Status] PROVIDER-START: version=[2.4.2] ... provider_mode=[api_only]
```

---

## 10. Main workflow

```text
1. Create a normal VM in Proxmox.
2. Install Windows, updates, apps, and the required RAS components.
3. Shut the VM down.
4. Add the Proxmox custom provider in RAS Console.
5. Select the VM as the source template.
6. Create the first RAS template version.
7. The provider creates a native Proxmox snapshot.
8. RAS clones hosts from the selected snapshot.
```

---

## 11. Useful log filters

### General

```powershell
Select-String -Path "C:\CFP Script\Proxmox-RAS-Provider.log" `
  -Pattern "PROVIDER-START|CONFIG:|STATE-RECONCILE|STATE-CLEANUP|OUT:" `
  -CaseSensitive:$false
```

### Template/maintenance

```powershell
Select-String -Path "C:\CFP Script\Proxmox-RAS-Provider.log" `
  -Pattern "NATIVE-SNAPSHOT|NATIVE-SNAPSHOT-REVERT|rollback|lock|MAINTENANCE" `
  -CaseSensitive:$false
```

### Clone

```powershell
Select-String -Path "C:\CFP Script\Proxmox-RAS-Provider.log" `
  -Pattern "NATIVE-SNAPSHOT-CLONE|PROVISIONING-REBOOT|CLONE-AWARE|TRACKED CLONE|tasks/get" `
  -CaseSensitive:$false
```

### Delete/recreate

```powershell
Select-String -Path "C:\CFP Script\Proxmox-RAS-Provider.log" `
  -Pattern "DELETE:|STATE-CLEANUP|RECREATE-MAC|STATE-RECONCILE" `
  -CaseSensitive:$false
```

---

## 12. Clean reset procedure

Use only when no provisioning or maintenance operation is active.

```powershell
Stop-Service "RAS Provider Service"

$files = @(
  "C:\CFP Script\Proxmox-RAS-CloneState.json",
  "C:\CFP Script\Proxmox-RAS-VersionRegistry.json",
  "C:\CFP Script\Proxmox-RAS-MaintenanceState.json",
  "C:\CFP Script\Proxmox-RAS-TemplateState.json",
  "C:\CFP Script\Proxmox-RAS-RecreateMacState.json"
)

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"

foreach ($file in $files) {
  if (Test-Path $file) {
    Copy-Item $file "$file.bak-$stamp" -Force
    Set-Content $file "{}" -Encoding UTF8
  }
}

Clear-Content "C:\CFP Script\Proxmox-RAS-Provider.log" -ErrorAction SilentlyContinue
Start-Service "RAS Provider Service"
```

---

## 13. Troubleshooting quick reference

| Symptom | Likely cause | Check |
|---|---|---|
| `VM is locked (rollback)` | RAS tried to start while Proxmox rollback was still active. | Search log for `rollback`, `lock`, `NATIVE-SNAPSHOT-REVERT`. |
| Snapshot not available | Source VM disk/config is not snapshot-capable. | Run the Proxmox snapshot feature check. |
| Recreated VM gets new IP | MAC/network config was not preserved or old VM was removed outside the provider. | Search for `RECREATE-MAC`. |
| Clone exists in Proxmox but RAS says failed | RAS did not map the pending clone handle to the provider VM. | Search for `tasks/get`, `OUT:`, and RAS VDI Agent logs. |
| Stale JSON records | VMs or snapshots were manually removed. | `STATE-RECONCILE` should clean stale state during connect/list. |

---

## 14. Version notes

| Version | Main change |
|---|---|
| `v2.4.2` | Cleaned active config/script/docs to remove legacy setting references and corrected stale header comments. |
| `v2.4.1` | Added rollback-lock wait/guard for maintenance mode starts. |
| `v2.4.0` | Added MAC preservation during recreate. |
| `v2.3.9` | Added state reconciliation. |
| `v2.3.8` | Moved to API-only delete path. |
