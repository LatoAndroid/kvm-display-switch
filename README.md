# kvm-display-switch

[简体中文](README.zh-CN.md)

Use an inexpensive USB switch as a KVM. Connect each computer to a separate monitor input and plug a keyboard, mouse, or another USB device into the switch. When that device moves between computers, the daemon on each computer can select a monitor input through DDC/CI.

**Supported systems** are macOS 13 or later on Apple silicon and Windows x64 versions supported by .NET 10, in an interactive console session. Enable DDC/CI in the monitor menu. Some docks, adapters, and monitors block DDC/CI or only respond on the active input. Check manual input switching on each computer before installing the daemon. [Microsoft's Windows compatibility table](https://learn.microsoft.com/dotnet/core/install/windows#supported-versions)

## Get started

Download and extract the platform archive from [Releases](https://github.com/LatoAndroid/kvm-display-switch/releases). Run the following commands from the extracted directory, substituting the identifiers and inputs for your setup.

### macOS

```sh
./kvm-display-switch probe usb
./kvm-display-switch probe
./kvm-display-switch get-input
./kvm-display-switch set-input hdmi1
./kvm-display-switch init 0x1234 0x5678 hdmi1 dp1
./kvm-display-switch validate-config
./manage.sh install-prebuilt
```

User config lives at `~/.config/kvm-display-switch/config.json`. The management script requires Python 3 to install the LaunchAgent and read logs. From a checkout, run `./mac/build.sh` and find the CLI at `mac/build/kvm-display-switch`. Use `./mac/manage.sh install` to build and install it.

### Windows

```powershell
.\kvm-display-switch.exe probe usb
.\kvm-display-switch.exe probe
.\kvm-display-switch.exe get-input
.\kvm-display-switch.exe set-input hdmi1
.\kvm-display-switch.exe init 0x1234 0x5678 hdmi1 dp1
.\kvm-display-switch.exe validate-config
.\manage.ps1 install
```

User config lives at `%LOCALAPPDATA%\kvm-display-switch\config.json`. The release executables include the .NET runtime. Use PowerShell 7 for the management script. From a checkout with the .NET 10 SDK, run `.\windows\manage.ps1 publish` to build the executables in `windows/dist`, then run `.\windows\manage.ps1 init …` and `.\windows\manage.ps1 install`.

Use the management script's `status`, `logs`, `restart`, `stop`, and `uninstall` commands to manage the installed daemon. Uninstall keeps config and logs. To run the daemon in the foreground, use `kvm-display-switch daemon --config <path>` and stop it with Ctrl+C. Only one daemon can run per user on macOS or per session on Windows.

## Configure switching

See the [example config](config.example.json) and [JSON schema](config.schema.json). Unknown fields and repeated monitor IDs are rejected. CLI inputs accept `dp1`, `dp2`, `hdmi1`, `hdmi2`, `usbc`, decimal, and `0x` hex. Use JSON integers in the config. VCP input codes are monitor-specific. Check each input with `get-input` if the friendly name maps to the wrong connector.

- Watch a USB device whose presence follows the switch. At least one matching instance counts as present. For identical devices, optionally use a `locationId` printed by `probe usb`. Location identifiers depend on the platform and USB port.
- Use `onAttach` for the input connected to the current computer. Add `onDetach` when this computer should actively switch the display away. Leave it out when the other computer handles switching on attach. Restart after editing the config.
- Use `match.nameContains`, `match.manufacturerId`, or `match.productId` for a specific display. All supplied selectors must match. The CLI also accepts a display name substring after `get-input` or `set-input <input>`. A missing selector requires a unique external display. macOS exposes metadata when it can tie it to the same display controller. Windows needs a one-to-one map from the desktop source to the physical handle. Use extended display mode when mirroring prevents a unique mapping.
- The daemon normally skips a write if the input is already selected. Set `allowBlindWriteWhenReadFails` to `false` to require a successful read before writing. Set `writeCount` to 2 or 3 only if your monitor needs repeated writes.
- An action can run a `command` with a native absolute `executable` path and optional string `args`. With both `input` and `command`, the command runs after a successful DDC write or a confirmed match to the target input. A command-only action requires no display. Output is discarded and commands time out after 5 seconds by default.
- `logging.file` enables rotating logs. Relative paths resolve beside the config. `init` enables `daemon.log` there. Defaults are 2 MiB per file and three backups. Windows logon runs silently.

A successful USB scan showing zero matches is required to switch on detach. Sleep and inactive sessions cancel pending work. After wake or session activation, the daemon waits for the wake grace period and scans again. If a monitor loses its DDC handle when its input changes, check for a monitor setting that keeps the inactive connector available.

`probe` masks monitor serial numbers by default. Use `probe --show-serial` locally when you need the serial. Review hardware names and connection information before sharing diagnostics.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md). Licensed under the [MIT License](LICENSE).
