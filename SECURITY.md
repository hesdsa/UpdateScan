# Security Policy & Architecture Invariants

UpdateScan enforces strict security invariants verified on every commit by 240+ automated regression checks:

1. **Direct Official Source Verification**: Package catalog listings (WinGet, Homebrew, APT, etc.) are cross-checked against official vendor release channels before unattended upgrades are authorized.
2. **Cryptographic & Signature Verification**: Windows direct installers must carry a valid Authenticode digital signature (or match an exact HTTPS manifest SHA-256 hash). Unsigned or tampered binaries are blocked prior to execution.
3. **Post-Install Target Version Verification**: Exit code `0` alone is never trusted. An upgrade is recorded as succeeded only when the local binary/registry metadata reaches the verified target version.
4. **Read-Only MCP Boundary**: Both `UpdateScan.exe --mcp` (Windows) and `updatescan.py --mcp` (macOS/Linux) expose strictly read-only inspection and read-only scan tools. External metadata is marked as untrusted data to mitigate prompt injection.
5. **Loopback + CSRF Protection**: The cross-platform local Web UI (`--web`) binds exclusively to `127.0.0.1` and requires a per-session cryptographic token.

## Reporting a Vulnerability

Please report security issues privately via GitHub Security Advisories (`Security > Report a vulnerability`) rather than opening a public issue.
