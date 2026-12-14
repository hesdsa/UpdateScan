# Contributing to UpdateScan

Thank you for helping make cross-platform software updates safer and cleaner!

## Running the Test Suites

### 1. Windows Native Engine (`Windows PowerShell 5.1`)
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Test-UpdateScan.ps1
.\Packaging\Build-Installer.ps1
```

### 2. Cross-Platform Engine (`macOS / Linux / Windows`, Python 3.8+ stdlib)
```bash
python3 -m unittest discover -s tests -p "test_*.py" -v
python3 cross-platform/updatescan.py --no-publisher
```

## Coding Guidelines
- **Zero Machine-Specific Paths**: Never hardcode personal usernames, drive letters, or local installation paths (enforced automatically by CI).
- **Windows PowerShell 5.1 Encoding**: Save `.ps1` and `.psm1` files as **UTF-8 with BOM**.
- **Zero Third-Party Python Dependencies**: `cross-platform/updatescan.py` must use only the Python 3.8+ standard library so it runs out-of-the-box on fresh macOS and Linux systems.
