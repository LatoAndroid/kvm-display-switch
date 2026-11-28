param(
    [Parameter(Position = 0)]
    [ValidateSet('build', 'test', 'publish', 'install', 'restart', 'stop', 'status', 'logs', 'probe', 'init', 'uninstall')]
    [string] $Command = 'status',

    [Parameter(Position = 1, ValueFromRemainingArguments)]
    [string[]] $CliArguments = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Product = 'kvm-display-switch'
$InstallDirectory = Join-Path $env:LOCALAPPDATA $Product
$ConfigPath = Join-Path $InstallDirectory 'config.json'
$CliExe = Join-Path $InstallDirectory "$Product.exe"
$BackgroundExe = Join-Path $InstallDirectory "$Product-bg.exe"
$Solution = Join-Path $PSScriptRoot 'KvmDisplaySwitch.sln'
$Dist = Join-Path $PSScriptRoot 'dist'
$RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'

function Invoke-Checked([string] $Program, [string[]] $Arguments) {
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Program exited with code $LASTEXITCODE."
    }
}

function Publish-Binaries {
    $options = @('-c', 'Release', '-r', 'win-x64', '--self-contained', 'true',
        '-p:PublishSingleFile=true', '-p:IncludeNativeLibrariesForSelfExtract=true', '-p:DebugType=None')
    foreach ($name in @('Cli', 'Background')) {
        $project = Join-Path $PSScriptRoot "src/KvmDisplaySwitch.$name/KvmDisplaySwitch.$name.csproj"
        Invoke-Checked 'dotnet' (@('publish', $project, '-o', $Dist) + $options)
    }
}

function Get-PrebuiltDirectory {
    foreach ($directory in @($PSScriptRoot, $Dist)) {
        if ((Test-Path -LiteralPath (Join-Path $directory "$Product.exe") -PathType Leaf) -and
            (Test-Path -LiteralPath (Join-Path $directory "$Product-bg.exe") -PathType Leaf)) {
            return $directory
        }
    }
    throw 'Extract both release executables next to manage.ps1 or run publish first.'
}

function Find-Cli {
    if (Test-Path -LiteralPath $CliExe -PathType Leaf) {
        return $CliExe
    }
    return Join-Path (Get-PrebuiltDirectory) "$Product.exe"
}

function Get-Daemon {
    $session = (Get-Process -Id $PID).SessionId
    Get-Process -Name "$Product-bg" -ErrorAction SilentlyContinue |
        Where-Object { $_.SessionId -eq $session -and $_.Path -eq $BackgroundExe }
}

function Stop-Daemon {
    foreach ($process in (Get-Daemon)) {
        if (-not ('KvmDisplaySwitch.Management' -as [type])) {
            Add-Type @'
using System;
using System.Runtime.InteropServices;
namespace KvmDisplaySwitch
{
    public static class Management
    {
        [DllImport("user32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
        private static extern IntPtr FindWindowW(string className, string windowName);

        [DllImport("user32.dll", ExactSpelling = true)]
        private static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);

        [DllImport("user32.dll", ExactSpelling = true)]
        private static extern bool PostMessageW(IntPtr window, uint message, UIntPtr wParam, IntPtr lParam);

        public static bool RequestClose(uint pid)
        {
            var window = FindWindowW("KvmDisplaySwitch.DaemonWindow", null);
            return window != IntPtr.Zero && GetWindowThreadProcessId(window, out uint owner) != 0 &&
                owner == pid && PostMessageW(window, 0x0010, UIntPtr.Zero, IntPtr.Zero);
        }
    }
}
'@
        }
        if ([KvmDisplaySwitch.Management]::RequestClose($process.Id) -and $process.WaitForExit(3000)) {
            continue
        }
        Stop-Process -InputObject $process -ErrorAction SilentlyContinue
        if (-not $process.WaitForExit(5000)) {
            throw 'The background daemon did not exit.'
        }
    }
}

function Start-Daemon {
    Invoke-Checked $CliExe @('validate-config', '--config', $ConfigPath)
    Start-Process -FilePath $BackgroundExe -ArgumentList "--config `"$ConfigPath`""
}

switch ($Command) {
    'build' { Invoke-Checked 'dotnet' @('build', $Solution, '-c', 'Release') }
    'test' { Invoke-Checked 'dotnet' @('test', $Solution, '-c', 'Release') }
    'publish' { Publish-Binaries }
    'install' {
        $prebuilt = Get-PrebuiltDirectory
        Invoke-Checked (Join-Path $prebuilt "$Product.exe") @('validate-config', '--config', $ConfigPath)
        Stop-Daemon
        New-Item -ItemType Directory -Path $InstallDirectory -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $prebuilt "$Product.exe") -Destination $CliExe -Force
        Copy-Item -LiteralPath (Join-Path $prebuilt "$Product-bg.exe") -Destination $BackgroundExe -Force
        if (-not (Test-Path -LiteralPath $RunKey)) {
            New-Item -Path $RunKey | Out-Null
        }
        Set-ItemProperty -Path $RunKey -Name $Product -Value "`"$BackgroundExe`" --config `"$ConfigPath`""
        Start-Daemon
    }
    'restart' {
        Stop-Daemon
        Start-Daemon
    }
    'stop' { Stop-Daemon }
    'status' {
        $daemon = @(Get-Daemon)
        if ($daemon.Count -eq 0) { Write-Output 'Daemon stopped in this session.' }
        else { $daemon | Select-Object Id, SessionId, Path }
    }
    'logs' {
        $settings = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
        $logging = $settings.PSObject.Properties['logging']
        $file = if ($null -ne $logging) { $logging.Value.PSObject.Properties['file'] }
        if ($null -eq $file -or [string]::IsNullOrEmpty($file.Value)) {
            throw 'Set logging.file in the configuration and restart the daemon.'
        }
        $logPath = [IO.Path]::GetFullPath($file.Value, $InstallDirectory)
        Get-Content -LiteralPath $logPath -Tail 40
    }
    'probe' { Invoke-Checked (Find-Cli) (@('probe') + $CliArguments) }
    'init' { Invoke-Checked (Find-Cli) (@('init') + $CliArguments) }
    'uninstall' {
        Stop-Daemon
        Remove-ItemProperty -Path $RunKey -Name $Product -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $CliExe, $BackgroundExe -ErrorAction SilentlyContinue
        Write-Output 'Uninstalled the logon launcher. Config and logs were retained.'
    }
}
