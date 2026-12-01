#!/usr/bin/env bash
set -euo pipefail

PLUGIN_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

find_node() {
  if command -v node >/dev/null 2>&1; then
    command -v node
    return 0
  fi
  for candidate in \
    /opt/homebrew/bin/node \
    /usr/local/bin/node \
    "$HOME/.volta/bin/node" \
    "$HOME/.asdf/shims/node" \
    "$HOME/.local/share/mise/shims/node" \
    /usr/bin/node; do
    if [ -x "$candidate" ]; then
      echo "$candidate"
      return 0
    fi
  done
  # Check nvm default/latest
  if [ -d "$HOME/.nvm/versions/node" ]; then
    local latest
    latest="$(ls -1d "$HOME/.nvm/versions/node"/*/bin/node 2>/dev/null | sort -V | tail -n 1 || true)"
    if [ -n "$latest" ] && [ -x "$latest" ]; then
      echo "$latest"
      return 0
    fi
  fi
  return 1
}

NODE_BIN="$(find_node || true)"
if [ -z "$NODE_BIN" ]; then
  echo "session-inspector: node not found in PATH or common locations" >&2
  exit 1
fi

if [ -f "$PLUGIN_ROOT/dist/server.cjs" ]; then
  exec "$NODE_BIN" "$PLUGIN_ROOT/dist/server.cjs"
else
  exec "$NODE_BIN" "$PLUGIN_ROOT/server.mjs"
fi
