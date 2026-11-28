# kvm-display-switch

[English](README.md)

用普通 USB 切换器实现软件 KVM。把两台电脑接到显示器的不同输入口，再把键盘、鼠标或其他 USB 设备插到切换器上。设备切到另一台电脑时，后台程序可以通过 DDC/CI 切换显示器信号源。

支持 Apple 芯片的 macOS 13 及以上系统，以及 .NET 10 支持的 x64 Windows 系统。详见 [Microsoft 的 Windows 兼容性列表](https://learn.microsoft.com/dotnet/core/install/windows#supported-versions)。请在本机交互式会话中运行，并在显示器菜单里打开 DDC/CI。部分扩展坞、转接器和显示器会阻断 DDC/CI，也有显示器只对当前输入口响应。安装后台程序前，先在两台电脑上测试手动切换。

## 快速开始

从 [Releases](https://github.com/LatoAndroid/kvm-display-switch/releases) 下载对应平台的压缩包并解压。在解压目录中执行下列命令，把示例里的 USB 标识和信号源改成自己的设备参数。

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

配置位于 `~/.config/kvm-display-switch/config.json`。安装 LaunchAgent 和查看日志需要 Python 3。从源码运行 `./mac/build.sh` 后，CLI 位于 `mac/build/kvm-display-switch`。使用 `./mac/manage.sh install` 可构建并安装。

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

配置位于 `%LOCALAPPDATA%\kvm-display-switch\config.json`。发行包已包含 .NET 运行时。管理脚本使用 PowerShell 7。如果从源码构建，安装 .NET 10 SDK 后运行 `.\windows\manage.ps1 publish`，再用 `.\windows\manage.ps1 init …` 创建配置，然后运行 `.\windows\manage.ps1 install`。

管理脚本的 `status`、`logs`、`restart`、`stop`、`uninstall` 分别用于查看状态、查看日志、重启、停止和卸载。卸载会保留配置和日志。可用 `kvm-display-switch daemon --config <路径>` 在前台运行，按 Ctrl+C 退出。macOS 每个用户限一个后台实例，Windows 每个会话限一个实例。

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
