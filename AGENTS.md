# kvm-display-switch

For hardware setup with a user, read [the kvm-display-switch setup skill](skills/kvm-display-switch-setup/SKILL.md). Preserve the v1 config format and daemon's switch, session, and DDC locking behavior. Use synthetic hardware data in tracked files.

## CLI JSON contract

The successful `--json` response is one UTF-8 JSON object on stdout. Progress prompts and command errors go to stderr. Treat failures (nonzero exit) and empty detection recommendations as separate outcomes.

- `probe --json [--show-serial] [usb]` returns `platform` (`macos` or `windows`), `configPath`, `displays`, and `usbDevices`. USB-only mode leaves `displays` empty.
- Display entries contain `index`, `name`, `manufacturerId`, `productId`, `serial`, `uniqueHandle` (boolean), `currentInput`, `currentInputError`, `capabilitiesStatus`, `supportedInputs`, and `capabilitiesError`. Input entries contain a numeric `code`, `hex` with a `0x` prefix, and `label` (nullable). Missing display metadata and unavailable reads are `null`. Known serials are masked as `****` unless explicitly requested. Capabilities status is `ok`, `unsupported`, `malformed`, or `error`.
- USB entries contain `vendorId`, `vendorIdHex`, `productId`, `productIdHex`, `name`, `isHub`, and `locationId`. The latter three can be `null`. Windows exposes only safe topology paths in `locationId`.
- `detect-usb --json [--timeout <seconds>]` returns `watchDevices` (filters with numeric `vendorId`, `productId`, and optional `locationId`) and `warnings` (strings). Recommendations have been verified together across the disconnect and reconnect.
- Flag-mode `init --json` returns `configPath`, the validated and saved `config` object, and `backupPath` when it replaces an existing config (`null` or omitted for a new config).

## Build and test

- macOS arm64, deployment target 13.0. Run `TMPDIR=/tmp SWIFT_MODULE_CACHE=/tmp/swift-module-cache ./mac/build.sh` and `TMPDIR=/tmp SWIFT_MODULE_CACHE=/tmp/swift-module-cache ./mac/test.sh`.
- Windows x64 with .NET 10. Run `dotnet build windows/KvmDisplaySwitch.sln -c Release -warnaserror` and `dotnet test windows/KvmDisplaySwitch.sln -c Release --no-build`. CI also publishes both executables and exercises Windows PowerShell 5.1 and PowerShell 7.
- Run `./scripts/check-privacy.sh` and `./tests/test-privacy.sh` with a full Git history. Keep both implementations aligned with the fixtures in `tests/fixtures`. See [CONTRIBUTING.md](CONTRIBUTING.md) for hardware checks.
