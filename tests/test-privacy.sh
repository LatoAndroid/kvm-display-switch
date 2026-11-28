#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
gate="$root/scripts/check-privacy.sh"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"

git init -q
git config user.name "Privacy Gate Test"
git config user.email "privacy-test@example.invalid"
git config commit.gpgsign false
git config core.hooksPath /dev/null
commit() { git commit -qm "$1"; }

expect_leak() {
  if "$gate" >"$scratch/result" 2>&1; then
    echo "Privacy check missed $1 ($2)" >&2
    exit 1
  fi
  if ! grep -F "$1" "$scratch/result" | grep -Fq "$2"; then
    cat "$scratch/result" >&2
    exit 1
  fi
}

printf '%s\n' '/Users/alice/docs' '/Users/<user>/docs' '/home/yourname/docs' 'C:\Users\runneradmin\docs' \
  'com.local.kvm-display-switch' 'config.local.json' > safe.txt
git add safe.txt
commit "Clean baseline"
"$gate"

printf '/%s/%s\n' Users fixture-account > safe.txt
expect_leak 'working tree' 'OS home path'
printf '/%s/%s\n' home fixture-account > safe.txt
expect_leak 'working tree' 'OS home path'
printf 'C:/%s/%s\n' Users fixture-account > safe.txt
expect_leak 'working tree' 'OS home path'
printf 'C:\\%s\\%s\n' Users fixture-account > safe.txt
expect_leak 'working tree' 'OS home path'
printf '%s.%s\n' fixture-machine local > safe.txt
expect_leak 'working tree' '.local hostname'
printf '%s%s\n' gh p_synthetic > safe.txt
expect_leak 'working tree' 'secret or private key'
printf '%s%s\n' gh o_synthetic > safe.txt
expect_leak 'working tree' 'secret or private key'
printf '%s%s\n' github _pat_synthetic > safe.txt
expect_leak 'working tree' 'secret or private key'
printf 'BEGIN %sPRIVATE%s\n' 'RSA ' ' KEY' > safe.txt
expect_leak 'working tree' 'secret or private key'

git add safe.txt
git restore safe.txt
expect_leak 'index' 'secret or private key'
git restore --source=HEAD --staged --worktree safe.txt

mkdir .duoship
touch .duoship/metadata
git add .duoship/metadata
expect_leak 'index' 'tracked .duoship path'
git rm -qf .duoship/metadata

git switch -q -c old-test-branch
printf '%s.%s\n' fixture-machine local > history-only.txt
git add history-only.txt
commit "Historical finding"
git rm -q history-only.txt
commit "Remove historical finding from tree"
git switch -q -
expect_leak 'history' '.local hostname'
git branch -qD old-test-branch
"$gate"

printf '%s\n' 'Privacy regression tests passed.'
