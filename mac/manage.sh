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
  if [[ "$source" != "$BIN_DST" ]]; then install -m 0755 "$source" "$BIN_DST"; fi
  "$BIN_DST" write-plist --label "$PLIST_LABEL" --binary "$BIN_DST" --config "$CONFIG_PATH" --output "$PLIST_PATH"
  restart_agent
}

choose_binary() {
  if [[ -x "$SCRIPT_DIR/kvm-display-switch" ]]; then printf '%s\n' "$SCRIPT_DIR/kvm-display-switch"
  elif [[ -x "$SCRIPT_DIR/build/kvm-display-switch" ]]; then printf '%s\n' "$SCRIPT_DIR/build/kvm-display-switch"
  elif [[ -x "$BIN_DST" ]]; then printf '%s\n' "$BIN_DST"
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
  setup)
    if [[ $# -ne 0 ]]; then echo 'For a custom config path, run the CLI setup command directly.' >&2; exit 1; fi
    binary="$(choose_binary)"
    "$binary" setup
    if read -r -p "Start now and every time you log in? [y/N] " reply; then
      case "$reply" in
        [Yy]|[Yy][Ee][Ss]) install_agent "$binary" ;;
      esac
    fi
    ;;
  logs|probe|init|detect-usb)
    binary="$(choose_binary)"
    "$binary" "$cmd" "$@"
    ;;
  uninstall)
    launchctl bootout "$SERVICE" >/dev/null 2>&1 || true
    rm -f "$PLIST_PATH" "$BIN_DST"
    echo "Uninstalled the launch agent. Config and logs were retained."
    ;;
  *)
    echo "Usage: $0 {setup|build|test|install|install-prebuilt|restart|stop|status|logs|probe|init|detect-usb|uninstall}" >&2
    exit 1
    ;;
esac
