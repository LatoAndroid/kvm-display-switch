# kvm-display-switch

[English](README.md)

用普通 USB 切换器实现软件 KVM。把两台电脑接到显示器的不同输入口，再把键盘、鼠标或其他 USB 设备插到切换器上。设备切到另一台电脑时，后台程序可以通过 DDC/CI 切换显示器信号源。

支持 Apple 芯片的 macOS 13 及以上系统，以及 .NET 10 支持的 x64 Windows 系统。详见 [Microsoft 的 Windows 兼容性列表](https://learn.microsoft.com/dotnet/core/install/windows#supported-versions)。请在本机交互式会话中运行，并在显示器菜单里打开 DDC/CI。部分扩展坞、转接器和显示器会阻断 DDC/CI，也有显示器只对当前输入口响应。

## 路线一 · 让 AI 助手帮你安装

把下面这段话复制给能在当前电脑上运行终端命令的 AI 助手。

> 帮我用 https://github.com/LatoAndroid/kvm-display-switch 设置显示器自动切换。请读取并遵循仓库里的 `skills/kvm-display-switch-setup/SKILL.md`，指导我操作 USB 切换器，记录两台电脑对应的显示器真实输入编号，并帮我验证两个方向都能切换。

## 路线二 · 三步完成，无需写代码

1. **下载并解压。** 选择 macOS arm64 或 Windows x64 版，把解压后的文件留在同一个文件夹。[下载发行包](https://github.com/LatoAndroid/kvm-display-switch/releases)
2. **打开安装向导。** macOS 双击 `setup.command`，Windows 双击 `setup.cmd`。先把显示器和 USB 切换器都切到本机。看到提示后，按一下切换器切走，等两秒，再按一下切回来。保存后输入 **Y**，让程序现在和以后每次登录时都启动。记下最后显示的输入编号。
3. **在另一台电脑上重复。** 先把显示器和 USB 切换器切到那台电脑，再运行向导。两边都启动后，分别往两个方向切一次，确认画面和共享的 USB 设备都跟着切换。

## 常见问题

**为什么显示器标着 HDMI1，向导读出来却是 18？** 显示器会返回自己的输入编号。向导直接读取当前接口的编号并保存。记下这个数字，另一台电脑配对时可能会用到。

**黑屏了，或者只能从一台切到另一台。** 部分显示器只接受当前输入口发来的指令。先用显示器菜单恢复画面，再到要**切出**的那台电脑上重跑向导，在可选项里填入目标电脑的真实输入编号。这样当前电脑在 USB 断开时会主动切换显示器（`onDetach`）。写入后再验证两个方向。

**macOS 提示无法验证开发者。** 发行包未做 Gatekeeper 公证。确认来自官方发行页并信任此文件后，先尝试打开向导，再到 **系统设置 → 隐私与安全性 → 仍要打开**，按提示操作。[Apple 的操作说明](https://support.apple.com/zh-cn/guide/mac-help/mh40617/mac)

**Windows SmartScreen 提示风险。** 先确认文件来自官方发行页。如果你信任该文件，且 Windows 显示 **更多信息 → 仍要运行**，可为这个文件放行。单位管理的电脑可能限制此选项。[Microsoft 的 SmartScreen 说明](https://support.microsoft.com/en-us/office/protect-my-pc-from-viruses)

**切换后 Windows 打乱了应用窗口。** 一些 DisplayPort 显示器切换输入时会短暂报告断开，Windows 可能把窗口移到仍连接的屏幕。若系统提供此选项，可在显示设置里打开 **根据显示器连接记住窗口位置**。[Microsoft 的 DisplayPort 热插拔说明](https://devblogs.microsoft.com/directx/avoid-unexpected-app-rearrangement/)

## 命令行用法

在解压目录中运行 CLI。macOS 使用 `./kvm-display-switch`，Windows 使用 `.\kvm-display-switch.exe`，Windows 发行包已包含 .NET 运行时。使用 `setup --config <路径>` 可以指定向导的配置文件。用 `--help` 查看 `probe`、`detect-usb`、`init`、`get-input`、`set-input` 和 `validate-config` 的用法。

默认配置在 macOS 的 `~/.config/kvm-display-switch/config.json`，或 Windows 的 `%LOCALAPPDATA%\kvm-display-switch\config.json`。创建默认配置后，可用 macOS 的 `./manage.sh install-prebuilt` 或 Windows 的 `powershell -NoProfile -ExecutionPolicy Bypass -File .\manage.ps1 install` 安装后台程序。Windows 命令可在 Windows PowerShell 5.1 或 PowerShell 7 中运行。管理后台程序时，macOS 用 `./manage.sh <命令>`，Windows 用 `powershell -NoProfile -ExecutionPolicy Bypass -File .\manage.ps1 <命令>`，可选 `status`、`logs`、`restart`、`stop` 或 `uninstall`。卸载会保留配置和日志。可用 `daemon --config <路径>` 在前台运行，按 Ctrl+C 退出。macOS 每个用户限一个后台实例，Windows 每个会话限一个实例。

## 配置切换行为

参见[配置示例](config.example.json)和 [JSON Schema](config.schema.json)。程序会拒绝未知字段和重复的显示器规则 ID。命令行支持 `dp1`、`dp2`、`hdmi1`、`hdmi2`、`usbc`、十进制和 `0x` 十六进制，JSON 配置里统一写整数。不同显示器的 VCP 编号可能不同，可以用 `get-input` 读出每个接口的值。

- 选择一个会随 USB 切换器移动的设备。当前有一个或更多匹配实例就视为已连接。要区分型号相同的设备，可使用 `probe usb` 显示的 `locationId`。位置标识随操作系统和 USB 端口变化。
- `onAttach` 设置切入本机的信号源。希望本机在 USB 断开时主动切走，就设置 `onDetach`。另一台电脑负责切入时，可以省略它。修改配置后重启后台程序。
- 用 `match.nameContains`、`match.manufacturerId` 或 `match.productId` 指定显示器。填写的条件都要满足。手动使用 `get-input` 或 `set-input <输入>` 时也可附加显示器名称的子串。省略筛选条件时只允许唯一的外接显示器。macOS 在能验证同一显示控制器的对应关系时提供元数据。Windows 要求桌面显示源和物理句柄一一对应。镜像导致无法对应时，可切换到扩展显示模式。
- 程序默认读取当前输入，已处于目标输入时跳过写入。将 `allowBlindWriteWhenReadFails` 设为 `false`，可要求读取成功后才写入。部分显示器需要重复写入，可用 `writeCount` 调整。
- 动作可以指定 `command`。使用当前系统的绝对 `executable` 路径和字符串数组 `args`。同时填写输入和命令时，只有成功写入或确认已处于目标输入后才执行命令。仅配置命令时无需显示器。程序丢弃命令输出，默认超时为 5 秒。
- `logging.file` 开启滚动日志，相对路径以配置目录为准。`init` 默认在该目录下配置 `daemon.log`。默认每个日志文件上限 2 MiB，保留三份备份。Windows 登录后静默启动。

只有 USB 扫描成功且匹配实例为零，才会触发断开动作。休眠和离开当前会话会取消待执行的切换。唤醒或恢复会话后，程序等待保护期结束，再重新扫描。切换信号源后如果系统丢失显示器的 DDC 句柄，可检查显示器是否有保持非活动接口可用的选项。

`probe` 默认遮蔽显示器序列号。需要查看时，可在本机使用 `probe --show-serial`。分享诊断输出前请检查设备名称和连接信息。

## 开发

贡献流程见 [CONTRIBUTING.md](CONTRIBUTING.md)。项目采用 [MIT 许可证](LICENSE)。
