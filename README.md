# Parallels RAS Proxmox CFP Provider

PowerShell Custom Provider Framework script for integrating Parallels RAS with Proxmox VE using the Proxmox API.

Current version: **v2.4.2**

## Overview

- Uses native Proxmox snapshots for RAS template versions.
- Keeps the source template as a normal Proxmox VM.
- Clones RAS hosts from selected Proxmox snapshots.
- Handles delete/recreate through the Proxmox API.
- Preserves MAC/network config during recreate when enabled.
- Waits for Proxmox rollback locks during maintenance mode.

## Layout

```text
src/
  Parallels-RAS-CFP-Proxmox-Advanced-Versioning.ps1
config/
  Proxmox-RAS-CFP-Config.example.json
docs/
  Proxmox-Setup.md
  RAS-Console-Setup.md
```

## Quick install

Copy the script and example config to `C:\CFP Script`, rename/copy the config to `Proxmox-RAS-CFP-Config.json`, then point the RAS custom provider at the script path.

See `docs/Proxmox-Setup.md` and `docs/RAS-Console-Setup.md`.
