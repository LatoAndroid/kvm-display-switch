# Changelog

## v1.1.0

- Added guided setup and double-click launchers for macOS and Windows.
- Added USB switcher detection with three snapshots, persistent-twin checks, and verified watch filters.
- Added JSON probe output with actual input codes, parsed monitor capabilities, and USB names.
- Added multi-device initialization, live input and display selection, and backed-up config replacement.
- Removed the macOS management script's Python dependency and added Windows PowerShell 5.1 coverage alongside PowerShell 7.
- Added a setup skill for AI agents and updated the two-computer instructions.

## 1.0.0

- Added a Windows x64 daemon and CLI alongside the native Apple silicon implementation.
- Added strict shared JSON configuration, monitor rules, and optional command hooks.
- Made switching event-driven on both platforms with USB snapshots, debounce, cooldown, and sleep and session guards.
- Added strict display selection, validated macOS DDC/CI replies, and serialized access across CLI and daemon.
- Added serial masking in `probe`, rotating logs, and per-user installation scripts.
- Added shared test fixtures and GitHub Actions build and release workflows.
