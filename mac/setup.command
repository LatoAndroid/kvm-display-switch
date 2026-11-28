#!/usr/bin/env bash
set -euo pipefail
script_dir="$(cd "$(dirname "$0")" && pwd)"
status=0
"$script_dir/manage.sh" setup "$@" || status=$?
if [[ -t 0 ]]; then read -r -p "Press Enter to close setup. " || true; fi
exit "$status"
