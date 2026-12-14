# UpdateScan Commercial & Open-Core Editions

UpdateScan follows a transparent **Open-Core** model. The single-machine core engine across **Windows, macOS, and Linux** — including dual-source official publisher verification, Engineering Software Protection Locks, HTML visual reports, software bundles, and the read-only `--mcp` AI server — is open-source under the **Apache License 2.0**.

---

## Edition Comparison Matrix

| Capability | Community (OSS) | Technician Pro | Lab & Enterprise Fleet |
| :--- | :---: | :---: | :---: |
| **License** | Apache-2.0 (Free) | Commercial Annual | Commercial Per-Site / Per-Seat |
| **Supported Platforms** | Windows · macOS · Linux | Windows · macOS · Linux | Windows · macOS · Linux |
| **Dual-Source Verification** (WinGet/Brew/APT + Official Web) | Included | Included + Cloud Hot-Feed | Included + Air-Gapped Mirror Support |
| **16-Suite Engineering Software Lock** (Zemax / AutoCAD / LabVIEW / MATLAB) | Local `config.ini` | Portable USB Profiles | **Central Policy Enforcement (Immutable Lock)** |
| **Native AI Agent Access (`--mcp`)** | 7 Read-Only Tools | 7 Read-Only Tools | Fleet-Wide MCP Audit Endpoint |
| **Single-Machine Visual HTML / PDF Report** | Included | **White-Label / Custom Logo** | Included |
| **Software Bundle Export (`WingetImport` / `Brewfile` / Shell)** | Included | Multi-Preset Studio Kits | Standardized Lab Gold-Image Bundles |
| **Multi-OS Fleet Compliance Dashboard (`FleetReport.html`)** | Local Folder Preview | Up to 25 Client Nodes | **Unlimited Nodes + Scheduled Alerts + CVE SLA** |

---

## Compliance & Distribution Boundary

1. **Zero Binary Redistribution**: UpdateScan never hosts, mirrors, or modifies third-party proprietary installers. All updates are resolved and downloaded directly on the endpoint from official vendor HTTPS domains or OS-native package managers, verified via digital signatures / cryptographic hashes.
2. **Engineering Environment Safety**: Designed specifically for R&D labs, optical/CAD design studios, and engineering workstations where unintended minor upgrades can invalidate hardware dongles or FlexNet/floating licenses.
