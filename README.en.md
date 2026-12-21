# UpdateScan (v3.24)

[![Multi-OS CI](https://github.com/hesdsa/UpdateScan/actions/workflows/ci.yml/badge.svg)](https://github.com/hesdsa/UpdateScan/actions/workflows/ci.yml)
[![Latest Release](https://img.shields.io/github/v/release/hesdsa/UpdateScan?label=Release&color=2563eb)](https://github.com/hesdsa/UpdateScan/releases/latest)
[![License](https://img.shields.io/badge/License-Apache_2.0-green.svg)](./LICENSE)
[![Platforms](https://img.shields.io/badge/Platforms-Windows%20%7C%20macOS%20%7C%20Linux-0ea5e9)](https://github.com/hesdsa/UpdateScan/releases/latest)
[![MCP Ready](https://img.shields.io/badge/MCP-Read--Only%20AI%20Server-8b5cf6)](https://github.com/hesdsa/UpdateScan)

**Cross-Platform Hardware, Driver & Software Update Verifier, Engineering Environment Guard & Native MCP AI Server for Windows, macOS, and Linux.**

[简体中文](./README.md) | **English** | [Download Latest](https://github.com/hesdsa/UpdateScan/releases/latest) | [Commercial & Open-Core Editions](./COMMERCIAL.md) | [Security Policy](./SECURITY.md)

### Download ([GitHub Releases](https://github.com/hesdsa/UpdateScan/releases/latest))

| Platform | Package | Requirements | Highlights |
| :--- | :--- | :--- | :--- |
| **Windows 10 / 11 (Installer)** | `UpdateScan-Setup-v3.24.exe` | Built-in PowerShell 5.1 | Standard Inno Setup wizard, native zero-console GUI |
| **Windows 10 / 11 (Portable)** | `UpdateScan-v3.24-Portable.zip` | Unzip & run | Double-click `UpdateScan.exe`, full `PCTools` included |
| **macOS (Apple Silicon / Intel)** | `UpdateScan-v3.24-macOS-Universal.tar.gz` | Python 3.8+ (zero `pip` deps) | Homebrew, `mas`, `/Applications`, `-i` interactive, `--web`, `--mcp` |
| **Linux (Debian / Fedora / Arch)** | `UpdateScan-v3.24-Linux-Universal.tar.gz` | Python 3.8+ (zero `pip` deps) | APT, DNF, Pacman, Flatpak, Snap, AppImage, `-i`, `--web`, `--mcp` |
| **Checksums** | `SHA256SUMS.txt` | — | Automated GitHub Actions SHA-256 verification manifest |

---

## Why UpdateScan?

1. **Dual-Source Official Verification**: Package repositories (`winget`, `brew`, `apt`) often lag behind vendor releases or hit phased rollouts and HTTP 403 blocks. UpdateScan concurrently cross-verifies local packages against official vendor release feeds and only marks an upgrade succeeded after **post-install version verification**.
2. **Engineering & Scientific Software Protection Lock**: Built-in detection and hard locks for **16 license-sensitive CAD / Optical / CAE / EDA suites** (*Zemax OpticStudio, AutoCAD/Autodesk, Ansys/Lumerical, COMSOL, NI LabVIEW, MATLAB, SOLIDWORKS, CATIA, Siemens NX, Vivado, Quartus, Altium*, etc.) — preventing accidental upgrades from breaking dongles or floating licenses.
3. **True Cross-Platform Support (Zero Third-Party Dependencies)**:
   - **Windows**: Zero-console native `UpdateScan.exe` GUI + PowerShell 5.1 engine (`WinGet`, `Microsoft Store`, `Windows Update COM`, `PnP Drivers`, Authenticode signature verification, `PCTools` optimizer).
   - **macOS**: Zero-dependency Python 3 stdlib engine (`Homebrew` Formulae & Casks, `Mac App Store` via `mas`, `/Applications/*.app` `Info.plist` scanner, `Brewfile` bundle export, `--web` local dashboard).
   - **Linux**: Zero-dependency Python 3 stdlib engine (`APT/dpkg`, `DNF/RPM`, `Pacman`, `Flatpak`, `Snap`, `AppImage`, `--web` local dashboard).
4. **AI-Native via Model Context Protocol (`--mcp`)**: Connect Claude Desktop, Antigravity, Cursor, or Codex directly to `UpdateScan.exe --mcp` (Windows) or `updatescan --mcp` (macOS/Linux) for instant read-only software, driver, and compliance auditing.
5. **Multi-OS Fleet Compliance Dashboard**: Aggregate `ScanReport.json` files from mixed Windows, macOS, and Linux lab/studio machines into a single dark/light `FleetReport.html` compliance dashboard.

---

## Quick Start

### Windows
Download `UpdateScan-Setup-v3.23.exe` or `UpdateScan-v3.23-Portable.zip` from **GitHub Releases**, or run from source:
```powershell
# Launch native zero-console GUI (auto-detects PC hardware/software/drivers & pre-selects safe updates)
.\UpdateScan.exe

# Interactive CLI scan: auto-detect hardware/software/drivers, then pick updates by number
powershell -NoProfile -ExecutionPolicy Bypass -File .\Check-Updates.ps1 -Interactive

# Run CLI scan (emits Summary.txt, CSVs, ScanReport.json, and Report.html)
powershell -NoProfile -ExecutionPolicy Bypass -File .\Check-Updates.ps1
```

### macOS & Linux
Requires only pre-installed `python3` (3.8+, zero `pip` packages needed):
```bash
# Install to ~/.local/bin/updatescan
bash ./cross-platform/install.sh

# Run CLI audit & generate single-file HTML report
updatescan

# Interactive scan: auto-detect hardware/software/drivers & pick updates by number
updatescan -i

# Launch local Web GUI console (127.0.0.1 with CSRF protection & interactive checkboxes)
updatescan --web

# Export OS-native software bundle (Brewfile on macOS / restore-bundle.sh on Linux)
updatescan --export-bundle ./my-bundle

# Aggregate mixed Windows + macOS + Linux node reports into one Fleet Dashboard
updatescan --fleet-merge ./lab-reports -o ./FleetReport.html
```

---

## AI Client Integration (MCP Server)

Add UpdateScan to your MCP client configuration (`mcp_config.json` / `claude_desktop_config.json`):

**Windows:**
```json
{
  "mcpServers": {
    "updatescan": {
      "command": "C:\\Program Files\\UpdateScan\\UpdateScan.exe",
      "args": ["--mcp"]
    }
  }
}
```

**macOS / Linux:**
```json
{
  "mcpServers": {
    "updatescan": {
      "command": "python3",
      "args": ["/path/to/cross-platform/updatescan.py", "--mcp"]
    }
  }
}
```

### Exposed Read-Only MCP Tools (7)
- `get_update_overview` — OS info, software/update counts, active exclusion locks, and scan history
- `list_available_updates` — Dual-source verified update candidates
- `list_installed_software` — Installed apps/packages with `protectedByExclusion` flags
- `get_publisher_coverage` — Live vendor release verification breakdown
- `get_driver_health` — Hardware PnP driver / kernel module health
- `detect_engineering_software` — Audit 16 scientific/CAD/EDA suites for unlocked installations
- `run_update_scan` — Trigger an on-demand read-only scan

---

## License

Open-source under the [Apache License 2.0](./LICENSE). See [COMMERCIAL.md](./COMMERCIAL.md) for Technician Pro and Lab/Enterprise Fleet editions.
