using System.Diagnostics;
using System.Text;

namespace KvmDisplaySwitch.Core;

public static class CommandRunner
{
    public static async Task RunAsync(CommandConfig command, Func<bool> current, Func<bool>? begin = null)
    {
        if (!Path.IsPathFullyQualified(command.Executable) || command.Executable.Contains('\0') ||
            command.Args.Any(arg => arg.Contains('\0')))
            throw new InvalidOperationException("command requires a native absolute executable path and NUL-free arguments");

        var info = new ProcessStartInfo(command.Executable)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        foreach (var argument in command.Args)
            info.ArgumentList.Add(argument);
        if (!current() || begin?.Invoke() == false)
            throw new OperationCanceledException("switch intent expired");
        using var process = Process.Start(info) ?? throw new InvalidOperationException("cannot start command");
        using var drainCancellation = new CancellationTokenSource();
        // 两个流并发排空到空设备，内存占用与子进程输出大小无关。
        var drain = Task.WhenAll(
            process.StandardOutput.BaseStream.CopyToAsync(Stream.Null, 8192, drainCancellation.Token),
            process.StandardError.BaseStream.CopyToAsync(Stream.Null, 8192, drainCancellation.Token));
        using var exitCancellation = new CancellationTokenSource();
        var exit = process.WaitForExitAsync(exitCancellation.Token);
        try
        {
            process.StandardInput.Close();
            var watch = Stopwatch.StartNew();
            while (true)
            {
                if (!current())
                    throw new OperationCanceledException("switch intent expired");
                var elapsed = watch.ElapsedMilliseconds;
                if (elapsed >= command.TimeoutMs)
                    throw new TimeoutException($"command timed out after {command.TimeoutMs} ms");
                if (exit.IsCompleted)
                    break;
                await Task.WhenAny(exit, Task.Delay((int)Math.Min(50, command.TimeoutMs - elapsed))).ConfigureAwait(false);
            }
            await exit.ConfigureAwait(false);
            if (process.ExitCode != 0)
                throw new InvalidOperationException($"command failed (status {process.ExitCode})");
        }
        finally
        {
            try
            {
                if (!process.HasExited)
                {
                    try { process.Kill(entireProcessTree: true); }
                    catch (InvalidOperationException) when (process.HasExited) { }
                }
            }
            finally
            {
                exitCancellation.Cancel();
                drainCancellation.Cancel();
                // 后代进程可能继承句柄。结束父进程后不等待 EOF。
                _ = drain.ContinueWith(static task => _ = task.Exception,
                    CancellationToken.None, TaskContinuationOptions.OnlyOnFaulted, TaskScheduler.Default);
            }
        }
    }

}

public sealed class RotatingLogger
{
    private readonly string? file;
    private readonly int maxBytes;
    private readonly int maxBackups;
    private readonly TextWriter fallback;
    private readonly object sync = new();

    public RotatingLogger(LoggingConfig? settings, string configPath, TextWriter fallback)
    {
        file = ResolveLogPath(settings, configPath);
        maxBytes = settings?.MaxBytes ?? 2097152;
        maxBackups = settings?.MaxBackups ?? 3;
        this.fallback = fallback;
    }

    public static string? ResolveLogPath(LoggingConfig? settings, string configPath)
    {
        var name = settings?.File;
        return string.IsNullOrEmpty(name) ? null : Path.GetFullPath(name, Path.GetDirectoryName(Path.GetFullPath(configPath))!);
    }

    public void Write(string message)
    {
        var line = $"{DateTimeOffset.UtcNow:O} {message}\n";
        lock (sync)
        {
            if (file is null)
            {
                fallback.Write(line);
                return;
            }
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(file)!);
                var bytes = EncodeBounded(line);
                var info = new FileInfo(file);
                if (info.Exists && info.Length > maxBytes - bytes.Length)
                    Rotate(file);
                using var stream = new FileStream(file, FileMode.Append, FileAccess.Write, FileShare.Read);
                stream.Write(bytes);
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                fallback.WriteLine($"Log file error: {ex.Message}");
            }
        }
    }

    private byte[] EncodeBounded(string line)
    {
        if (Encoding.UTF8.GetByteCount(line) <= maxBytes)
            return Encoding.UTF8.GetBytes(line);
        var bytes = new byte[maxBytes];
        Encoding.UTF8.GetEncoder().Convert(line.AsSpan(), bytes.AsSpan(0, maxBytes - 1),
            true, out _, out var used, out _);
        bytes[used] = (byte)'\n';
        return bytes[..(used + 1)];
    }

    private void Rotate(string path)
    {
        for (var index = maxBackups; index >= 0; index--)
        {
            var from = index == 0 ? path : $"{path}.{index}";
            if (!File.Exists(from))
                continue;
            if (index == maxBackups)
                File.Delete(from);
            else
                File.Move(from, $"{path}.{index + 1}");
        }
    }
}
