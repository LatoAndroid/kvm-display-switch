# Changelog

## 1.0.0

- Added a Windows x64 daemon and CLI alongside the native Apple silicon implementation.
- Added strict shared JSON configuration, monitor rules, and optional command hooks.
- Made switching event-driven on both platforms with USB snapshots, debounce, cooldown, and sleep and session guards.
- Added strict display selection, validated macOS DDC/CI replies, and serialized access across CLI and daemon.
- Added serial masking in `probe`, rotating logs, and per-user installation scripts.
- Added shared test fixtures and GitHub Actions build and release workflows.
