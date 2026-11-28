#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN_SRC="$SCRIPT_DIR/build/kvm-display-switch"
BIN_DST="$HOME/.local/bin/kvm-display-switch"
CONFIG_PATH="$HOME/.config/kvm-display-switch/config.json"
PLIST_LABEL="com.local.kvm-display-switch"
PLIST_PATH="$HOME/Library/LaunchAgents/${PLIST_LABEL}.plist"
LOG_PATH="$HOME/Library/Logs/kvm-display-switch.log"
UID_NUM="$(id -u)"

cmd="${1:-status}"

install_files_and_agent() {
  mkdir -p "$HOME/.local/bin" "$HOME/.config/kvm-display-switch" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
  cp "$BIN_SRC" "$BIN_DST"
  chmod +x "$BIN_DST"
  if [ ! -f "$CONFIG_PATH" ]; then
    cp "$SCRIPT_DIR/config.example.json" "$CONFIG_PATH"
    echo "Created default config at ${CONFIG_PATH}"
  fi
  cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${PLIST_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${BIN_DST}</string>
    <string>daemon</string>
    <string>--config</string>
    <string>${CONFIG_PATH}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>StandardOutPath</key>
  <string>${LOG_PATH}</string>
  <key>StandardErrorPath</key>
  <string>${LOG_PATH}</string>
</dict>
</plist>
EOF
  launchctl bootout "gui/${UID_NUM}/${PLIST_LABEL}" 2>/dev/null || true
  launchctl bootstrap "gui/${UID_NUM}" "$PLIST_PATH"
  launchctl kickstart -k "gui/${UID_NUM}/${PLIST_LABEL}"
  echo "Installed and started ${PLIST_LABEL}"
  echo "Binary: ${BIN_DST}"
  echo "Config: ${CONFIG_PATH}"
  echo "Log:    ${LOG_PATH}"
}

case "$cmd" in
  build)
    "$SCRIPT_DIR/build.sh"
    ;;
  install)
    "$SCRIPT_DIR/build.sh"
    install_files_and_agent
    ;;
  install-prebuilt)
    install_files_and_agent
    ;;
  restart)
    launchctl kickstart -k "gui/${UID_NUM}/${PLIST_LABEL}"
    echo "Restarted ${PLIST_LABEL}"
    ;;
  stop)
    launchctl bootout "gui/${UID_NUM}/${PLIST_LABEL}" 2>/dev/null || true
    echo "Stopped ${PLIST_LABEL}"
    ;;
  uninstall)
    launchctl bootout "gui/${UID_NUM}/${PLIST_LABEL}" 2>/dev/null || true
    rm -f "$PLIST_PATH" "$BIN_DST"
    echo "Uninstalled ${PLIST_LABEL} (kept config at ${CONFIG_PATH})"
    ;;
  status)
    launchctl print "gui/${UID_NUM}/${PLIST_LABEL}" 2>&1 | head -n 30 || true
    ;;
  logs)
    tail -n 40 "$LOG_PATH" 2>/dev/null || echo "No log file yet at ${LOG_PATH}"
    ;;
  probe)
    "$BIN_DST" probe
    ;;
  *)
    echo "Usage: $0 {build|install|restart|stop|uninstall|status|logs|probe}"
    exit 1
    ;;
esac
