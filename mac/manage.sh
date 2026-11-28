#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN_DST="$HOME/.local/bin/kvm-display-switch"
CONFIG_PATH="$HOME/.config/kvm-display-switch/config.json"
PLIST_LABEL="com.local.kvm-display-switch"
PLIST_PATH="$HOME/Library/LaunchAgents/$PLIST_LABEL.plist"
DOMAIN="gui/$(id -u)"
SERVICE="$DOMAIN/$PLIST_LABEL"

restart_agent() {
  if [[ ! -f "$PLIST_PATH" ]]; then
    echo "Launch agent is not installed. Run install or install-prebuilt." >&2
    return 1
  fi
  if launchctl print "$SERVICE" >/dev/null 2>&1; then
    launchctl kickstart -k "$SERVICE"
  else
    launchctl bootstrap "$DOMAIN" "$PLIST_PATH"
  fi
}

install_agent() {
  local source="$1"
  "$source" validate-config --config "$CONFIG_PATH"
  mkdir -p "$(dirname "$BIN_DST")" "$(dirname "$PLIST_PATH")"
  launchctl bootout "$SERVICE" >/dev/null 2>&1 || true
  install -m 0755 "$source" "$BIN_DST"
  python3 - "$PLIST_PATH" "$PLIST_LABEL" "$BIN_DST" "$CONFIG_PATH" <<'PY'
from pathlib import Path
import os
import plistlib
import sys
import tempfile

path, label, binary, config = sys.argv[1:]
payload = {
    "Label": label,
    "ProgramArguments": [binary, "daemon", "--config", config],
    "RunAtLoad": True,
    "LimitLoadToSessionType": "Aqua",
}
target = Path(path)
with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as stream:
    temporary = Path(stream.name)
    try:
        plistlib.dump(payload, stream)
        stream.close()
        os.replace(temporary, target)
    finally:
        temporary.unlink(missing_ok=True)
PY
  restart_agent
}

choose_binary() {
  if [[ -x "$BIN_DST" ]]; then printf '%s\n' "$BIN_DST"
  elif [[ -x "$SCRIPT_DIR/kvm-display-switch" ]]; then printf '%s\n' "$SCRIPT_DIR/kvm-display-switch"
  elif [[ -x "$SCRIPT_DIR/build/kvm-display-switch" ]]; then printf '%s\n' "$SCRIPT_DIR/build/kvm-display-switch"
  else
    echo "Build the CLI or extract the release before running this command." >&2
    return 1
  fi
}

cmd="${1:-status}"
if [[ $# -gt 0 ]]; then shift; fi
case "$cmd" in
  build) "$SCRIPT_DIR/build.sh" ;;
  test) "$SCRIPT_DIR/test.sh" ;;
  install)
    "$SCRIPT_DIR/build.sh"
    install_agent "$SCRIPT_DIR/build/kvm-display-switch"
    ;;
  install-prebuilt)
    prebuilt="${1:-$SCRIPT_DIR/kvm-display-switch}"
    if [[ $# -eq 0 && ! -x "$prebuilt" ]]; then prebuilt="$SCRIPT_DIR/build/kvm-display-switch"; fi
    install_agent "$prebuilt"
    ;;
  restart) restart_agent ;;
  stop) launchctl bootout "$SERVICE" ;;
  status) launchctl print "$SERVICE" ;;
  logs)
    python3 - "$CONFIG_PATH" <<'PY'
from collections import deque
from pathlib import Path
import json
import sys

config = Path(sys.argv[1])
with config.open(encoding="utf-8") as stream:
    log = json.load(stream).get("logging", {}).get("file")
if not log:
    raise SystemExit("Set logging.file in the configuration and restart the daemon.")
with (config.parent / log).open(encoding="utf-8", errors="replace") as stream:
    sys.stdout.writelines(deque(stream, maxlen=40))
PY
    ;;
  probe|init)
    binary="$(choose_binary)"
    "$binary" "$cmd" "$@"
    ;;
  uninstall)
    launchctl bootout "$SERVICE" >/dev/null 2>&1 || true
    rm -f "$PLIST_PATH" "$BIN_DST"
    echo "Uninstalled the launch agent. Config and logs were retained."
    ;;
  *)
    echo "Usage: $0 {build|test|install|install-prebuilt|restart|stop|status|logs|probe|init|uninstall}" >&2
    exit 1
    ;;
esac
