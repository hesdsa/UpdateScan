# UpdateScan (v3.22)

**Cross-Platform Software Asset, Official-Source Update Verifier & Engineering Environment Guard for Windows, macOS, and Linux — with Native MCP AI Integration.**

[简体中文](./README.md) | **English** | [Commercial & Open-Core Editions](./COMMERCIAL.md) | [Security Policy](./SECURITY.md)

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
Download `UpdateScan-Setup-v3.22.exe` or `UpdateScan-v3.22-Portable.zip` from **GitHub Releases**, or run from source:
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
