# Contributing

Report the platform, OS version, video connection type, command, and observed behavior. Use redacted output from `probe` and a config with synthetic hardware identifiers and paths. Add a reproducible event sequence to `tests/fixtures/state-machine-cases.json` when changing switch behavior. Both platforms run the same fixtures.

## Verify a change

On Apple silicon with the Xcode command-line tools installed, run:

```sh
./mac/build.sh
./mac/test.sh
for script in mac/*.sh mac/setup.command scripts/*.sh tests/*.sh; do bash -n "$script"; done
otool -l mac/build/kvm-display-switch
```

The load command should report `minos 13.0`. Set `SWIFT_MODULE_CACHE` or `TMPDIR` when the default module cache directory is unwritable.

On Windows with .NET 10 and Windows PowerShell 5.1 or PowerShell 7, run the following.

```powershell
dotnet build windows/KvmDisplaySwitch.sln -c Release
dotnet test windows/KvmDisplaySwitch.sln -c Release --no-build
powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\manage.ps1 publish
```

Run `./scripts/check-privacy.sh` after staging the files. For changes to USB, power, session, or DDC integration, also exercise a real switched USB device and monitor. Check a bounced disconnect, sleep and wake with the device still connected, and input selection when multiple displays are attached. Include the observed results and any hardware paths you could not exercise in the pull request.

Pushing a version tag such as `v1.0.0` triggers the release workflow, which attaches the macOS arm64 archive, Windows x64 archive, and SHA-256 checksums.
