#!/usr/bin/env bash
# UpdateScan Cross-Platform Installer for macOS and Linux
set -euo pipefail

PREFIX="${UPDATESCAN_PREFIX:-$HOME/.local}"
LIB_DIR="$PREFIX/share/updatescan"
BIN_DIR="$PREFIX/bin"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

if ! command -v python3 >/dev/null 2>&1; then
  echo "[ERROR] python3 (3.8+) is required. Install python3 via Homebrew (macOS) or your Linux package manager." >&2
  exit 1
fi

mkdir -p "$LIB_DIR" "$BIN_DIR"
cp "$SCRIPT_DIR/updatescan.py" "$LIB_DIR/updatescan.py"
chmod 0755 "$LIB_DIR/updatescan.py"

if [ -f "$ROOT_DIR/appdb.json" ]; then
  cp "$ROOT_DIR/appdb.json" "$LIB_DIR/appdb.json"
elif [ -f "$SCRIPT_DIR/appdb.json" ]; then
  cp "$SCRIPT_DIR/appdb.json" "$LIB_DIR/appdb.json"
fi

cat > "$BIN_DIR/updatescan" <<EOF
#!/usr/bin/env bash
exec python3 "$LIB_DIR/updatescan.py" "\$@"
EOF
chmod 0755 "$BIN_DIR/updatescan"

echo "[OK] Installed UpdateScan to $BIN_DIR/updatescan"
echo "  - Run CLI scan : updatescan"
echo "  - Launch Web UI: updatescan --web"
echo "  - MCP Server   : updatescan --mcp"
