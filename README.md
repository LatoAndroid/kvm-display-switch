# kvm-display-switch

[简体中文](README.zh-CN.md)

Use an inexpensive USB switch as a KVM. Connect each computer to a separate monitor input and plug a keyboard, mouse, or another USB device into the switch. When that device moves between computers, the daemon on each computer can select a monitor input through DDC/CI.

**Supported systems** are macOS 13 or later on Apple silicon and Windows x64 versions supported by .NET 10, in an interactive console session. Enable DDC/CI in the monitor menu. Some docks, adapters, and monitors block DDC/CI or only respond on the active input. [Microsoft's Windows compatibility table](https://learn.microsoft.com/dotnet/core/install/windows#supported-versions)

## Path 1 · Let your AI agent set it up

Copy this prompt into an AI agent with terminal access on the computer you're setting up.

> Help me set up automatic monitor switching with https://github.com/LatoAndroid/kvm-display-switch. Read and follow `skills/kvm-display-switch-setup/SKILL.md` from that repository. Guide me through the USB switch, record each computer's real monitor input number, and help me verify switching both ways.

## Path 2 · 3-step zero-code setup

1. **Download and extract your release.** Pick the macOS arm64 or Windows x64 archive. Keep the extracted files together. [Releases](https://github.com/LatoAndroid/kvm-display-switch/releases)
2. **Open setup.** Double-click `setup.command` on macOS or `setup.cmd` on Windows. Start with the monitor and USB switcher on this computer. When prompted, press the switcher once to leave, wait two seconds, then press again to come back. Save and choose **Y** to start now and at login. Keep the input number shown at the end.
3. **Repeat on the other computer.** Switch the monitor and USB switcher to it, then repeat setup. With both copies running, press the switcher each way and check that both the picture and the shared USB device follow.

## Troubleshooting

**Why does a port marked HDMI1 show up as input 18?** The monitor sends its own numeric input code. Setup reads the code for the input in use and saves it. Keep that number if you need to pair the other computer.

**The monitor goes black or switching only works one way.** Some monitors accept commands only on their active input. Use the monitor menu to recover the picture. On the computer you're switching **away** from, rerun setup and enter the destination computer's verified input number in the optional field. This tells the active computer to switch the monitor when USB disconnects (`onDetach`). Check both directions again.

**macOS says the developer can't be verified.** The release is unsigned for Gatekeeper. If you downloaded and trust the official release, try opening setup and then go to **System Settings → Privacy & Security → Open Anyway** when offered. [Apple's instructions](https://support.apple.com/guide/mac-help/mh40617/mac)

**Windows SmartScreen warns about the download.** Check that the files came from the official release. If you trust the download and Windows offers **More info → Run anyway**, you can allow it for that file. A managed computer may restrict this option. [Microsoft's SmartScreen guidance](https://support.microsoft.com/en-us/office/protect-my-pc-from-viruses)

**Windows moves my app windows after I switch inputs.** Some DisplayPort monitors briefly report a disconnect, so Windows may move windows to the remaining display. In Windows display settings, enable **Remember window locations based on monitor connection** if available. [Microsoft's explanation of DisplayPort hot-plug behavior](https://devblogs.microsoft.com/directx/avoid-unexpected-app-rearrangement/)

## Command-line use

Run the CLI from the extracted directory. On macOS the executable is `./kvm-display-switch`. On Windows it is `.\kvm-display-switch.exe`, and the release includes the .NET runtime. `setup --config <path>` runs the wizard with a custom config path. See `--help` for `probe`, `detect-usb`, `init`, `get-input`, `set-input`, and `validate-config`.

The default config is `~/.config/kvm-display-switch/config.json` on macOS and `%LOCALAPPDATA%\kvm-display-switch\config.json` on Windows. After creating the default config, install with `./manage.sh install-prebuilt` on macOS or `powershell -NoProfile -ExecutionPolicy Bypass -File .\manage.ps1 install` on Windows. On Windows, you can run these commands from Windows PowerShell 5.1 or PowerShell 7. For `status`, `logs`, `restart`, `stop`, or `uninstall`, use `./manage.sh <cmd>` on macOS or `powershell -NoProfile -ExecutionPolicy Bypass -File .\manage.ps1 <cmd>` on Windows. Uninstall keeps config and logs. To run in the foreground, use `daemon --config <path>` and stop with Ctrl+C. Only one daemon can run per user on macOS or per session on Windows.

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
