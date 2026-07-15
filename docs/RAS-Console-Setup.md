# Parallels RAS Console Setup Guide for Proxmox CFP Provider

**Provider script:** `Parallels-RAS-CFP-Proxmox-Advanced-Versioning.ps1`  
**Provider version:** `v2.4.2`  
**Provider type:** Custom Provider Framework / script-based provider  
**Target platform:** Proxmox VE through API-only mode

---

## 1. Purpose

This guide covers the **Parallels RAS Console side** of the setup.

The provider presents Proxmox VMs to RAS so RAS can:

- list Proxmox VMs,
- create RAS template versions from native Proxmox snapshots,
- clone RDS/VDI hosts from those snapshots,
- delete or recreate cloned hosts,
- enter and exit template maintenance mode.

---

## 2. Setup order

| Step | Area | Action |
|---:|---|---|
| 1 | Proxmox | Create a normal source VM. |
| 2 | Proxmox | Create an API token for the provider. |
| 3 | RAS server | Copy the provider script and config to `C:\CFP Script`. |
| 4 | RAS Console | Add the custom provider and point it at the script. |
| 5 | RAS Console | Enter Proxmox API connection details. |
| 6 | RAS Console | Refresh/test the provider inventory. |
| 7 | RAS Console | Select the source VM and create a RAS template/version. |
| 8 | RAS Console | Add a guest/host pool from the template. |
| 9 | RAS Console | Test clone, delete, recreate, and maintenance mode. |

---

## 3. RAS Console prerequisites

| Requirement | Notes |
|---|---|
| RAS Connection Broker available | The provider runs under the RAS Provider Service on the selected server. |
| Script path exists | `C:\CFP Script\Parallels-RAS-CFP-Proxmox-Advanced-Versioning.ps1`. |
| Config file exists | `C:\CFP Script\Proxmox-RAS-CFP-Config.json`. |
| Service account file access | The RAS Provider Service identity must read the script/config and write logs/state files. |
| Proxmox API token ready | Token user, token name, and token secret are needed. |

---

## 4. Add the custom provider

In RAS Console:

1. Open **Parallels RAS Console**.
2. Go to the VDI/provider section.
3. Choose **Add**.
4. Select **Custom Provider**.
5. Select the RAS server/agent that will run the script.
6. Enter the script path:

```text
C:\CFP Script\Parallels-RAS-CFP-Proxmox-Advanced-Versioning.ps1
```

7. Enter the Proxmox connection details.
8. Apply/save.
9. Refresh the provider.

---

## 5. Provider connection fields

| RAS provider field | Example | Notes |
|---|---|---|
| Host / Server / Endpoint | `172.16.0.25:8006` | Proxmox API endpoint. |
| Username | `ras@pam` | API token user. |
| Token name | `ras` | Token ID/name created in Proxmox. |
| Token secret/password | `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx` | Proxmox API token secret. |
| Node | `pve1` | Use the Proxmox node name if the UI has a node field. |

---

## 6. Source VM requirements

The source VM must be a normal Proxmox VM.

| Item | Recommended |
|---|---|
| VM state | Powered off when creating/cloning from versions. |
| Proxmox type | Normal VM. |
| Snapshot support | Required. |
| Disk names | Normal `vm-<VMID>-disk-*` volumes. |
| Guest OS | Windows/RDS/VDI image prepared for RAS. |
| Guest agent | Recommended. |

Do not convert the source VM into a Proxmox template object.

---

## 7. Create first RAS template version

In RAS Console:

1. Select the Proxmox VM that will become the source template.
2. Start the template creation/conversion process.
3. RAS asks the provider to create a template version.
4. The provider creates a native Proxmox snapshot.

Expected provider markers:

```text
NATIVE-SNAPSHOT: creating Proxmox snapshot [RAS_TEMPLATE_VERSION_1] on VM [...]
NATIVE-SNAPSHOT-CONVERT: vm=[...] logical_is_template=[True]
```

The VM remains a normal Proxmox VM and is tracked logically by the provider.

---

## 8. Maintenance mode

When entering maintenance mode:

1. RAS selects the template version.
2. Provider rolls the VM back to the selected snapshot.
3. Provider waits for rollback completion/lock clearance.
4. RAS starts the template VM for maintenance.

Expected markers:

```text
NATIVE-SNAPSHOT-REVERT
rollback
lock
NATIVE-SNAPSHOT-CONTROL: id=[...] control=[start]
```

---

## 9. Clone hosts from template

In RAS Console:

1. Create or edit the relevant VDI/RDS host pool.
2. Select the Proxmox custom provider.
3. Select the RAS template.
4. Select the template version if prompted.
5. Configure host naming, for example:

```text
PMOXVD-#
```

Expected provider markers:

```text
NATIVE-SNAPSHOT-CLONE: cloning VM [...] from snapshot [RAS_TEMPLATE_VERSION_X] to VM [...]
PROVISIONING-REBOOT: clone VM [...] is back online with IP after post-clone reboot
```

---

## 10. Delete and recreate

When RAS removes/recreates a host, the provider should delete the Proxmox VM and clean local state.

Expected markers:

```text
DELETE: requested for VM [...]
STATE-CLEANUP: deleted guest [...]
DELETE: VM [...] removed from Proxmox and provider state cleaned
```

For recreate, MAC/network preservation should show:

```text
RECREATE-MAC: captured preserved network config for old VM [...]
RECREATE-MAC: applied preserved network config to new VM [...]
```

---

## 11. Recommended test plan

| Test | Expected result |
|---:|---|
| 1 | Provider refresh lists Proxmox VMs. |
| 2 | Template conversion creates a native Proxmox snapshot. |
| 3 | Maintenance mode rollback and start complete. |
| 4 | First clone is created and RAS Agent verifies. |
| 5 | Second clone is created and maps to the correct VMID. |
| 6 | Delete removes the Proxmox VM. |
| 7 | Recreate replaces the VM and preserves MAC/network config. |
| 8 | Provider restart keeps valid state and cleans stale records only. |

---

## 12. Useful provider log checks

### Confirm provider version

```powershell
Select-String -Path "C:\CFP Script\Proxmox-RAS-Provider.log" `
  -Pattern "PROVIDER-START|provider_mode|version" `
  -CaseSensitive:$false
```

### Check RAS calls

```powershell
Select-String -Path "C:\CFP Script\Proxmox-RAS-Provider.log" `
  -Pattern "IN \(PID|OUT:|guests/list|guests/get|guests/clone|tasks/get|guests/control" `
  -CaseSensitive:$false
```

### Check template/maintenance

```powershell
Select-String -Path "C:\CFP Script\Proxmox-RAS-Provider.log" `
  -Pattern "NATIVE-SNAPSHOT|NATIVE-SNAPSHOT-REVERT|NATIVE-SNAPSHOT-CONVERT|rollback|lock" `
  -CaseSensitive:$false
```

### Check clone

```powershell
Select-String -Path "C:\CFP Script\Proxmox-RAS-Provider.log" `
  -Pattern "NATIVE-SNAPSHOT-CLONE|PROVISIONING-REBOOT|CLONE-AWARE|TRACKED CLONE|tasks/get" `
  -CaseSensitive:$false
```

### Check delete/recreate

```powershell
Select-String -Path "C:\CFP Script\Proxmox-RAS-Provider.log" `
  -Pattern "DELETE:|STATE-CLEANUP|RECREATE-MAC|STATE-RECONCILE" `
  -CaseSensitive:$false
```
