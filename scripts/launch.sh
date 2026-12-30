#!/bin/bash
# Builds the Swift EventKit server on first run (and after plugin updates), then runs it.
# stdout is reserved for MCP; all build output goes to stderr.
set -euo pipefail
ROOT="${CLAUDE_PLUGIN_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
DEST="$HOME/Library/Application Support/apple-calendar-reminders"
# A git checkout builds into its own folder. Otherwise it and the installed plugin replace each other's build, and every session signs again.
[[ -e "$ROOT/.git" ]] && DEST="$DEST/dev"
BIN="$DEST/eventkit-mcp"
STAMP="$DEST/source.sha256"

[[ "$(uname)" == "Darwin" ]] || { echo "apple-calendar-reminders: macOS only." >&2; exit 1; }
SRC_HASH=$(cat "$ROOT/server/Sources/main.swift" "$ROOT/server/Info.plist" | shasum -a 256 | cut -d' ' -f1)

if [[ ! -x "$BIN" || "$(cat "$STAMP" 2>/dev/null || true)" != "$SRC_HASH" ]]; then
  echo "apple-calendar-reminders: building the EventKit server (first run or update)…" >&2
  command -v swiftc >/dev/null 2>&1 || {
    echo "apple-calendar-reminders: Swift compiler not found. Install Apple's free command-line tools: xcode-select --install" >&2
    exit 1
  }
  mkdir -p "$DEST"
  TMP="$DEST/eventkit-mcp.new"
  swiftc -O -swift-version 5 "$ROOT/server/Sources/main.swift" -o "$TMP" \
    -framework EventKit \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$ROOT/server/Info.plist" >&2
  # Sign with a stable identity if one exists, so macOS keeps Calendar/Reminders access across updates.
  # Override with ACR_SIGN_IDENTITY; falls back to ad-hoc (macOS asks for access again after each update).
  ID="${ACR_SIGN_IDENTITY:-}"
  if [[ -z "$ID" ]]; then
    ID=$(security find-identity -p codesigning 2>/dev/null | awk '/"eventkit-mcp local signing"/ {print $2; exit}')
  fi
  codesign --force --sign "${ID:--}" --identifier local.eventkit-mcp "$TMP" >&2
  mv -f "$TMP" "$BIN"
  echo "$SRC_HASH" > "$STAMP"
  echo "apple-calendar-reminders: built $BIN (signed with ${ID:-ad-hoc})" >&2
fi
exec "$BIN" "$@"
