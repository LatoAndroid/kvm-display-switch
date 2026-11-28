using KvmDisplaySwitch.Core;

namespace KvmDisplaySwitch.Windows;

public static partial class Cli
{
    private const string Usage = """
        kvm-display-switch

          probe [--json] [--show-serial] [usb]
          detect-usb [--timeout <seconds>] [--json]
          setup [--config <path>]
          init <vid> <pid> <attach-input> [detach-input] [--config <path>]
          init --watch <vid>:<pid>[@<locationId>] ... --attach <auto|input>
               [--detach <none|input>] [--display <name>] [--display-auto]
               [--write-count <1-3>] [--force] [--config <path>] [--json]
          logs [--config <path>] [--lines <N>]
          get-input [display-name]
          set-input <input> [display-name]
          validate-config [--config <path>]
          daemon [--config <path>]

        Inputs: dp1, dp2, hdmi1, hdmi2, usbc, decimal or 0x hex.
        """;

    public static int Run(string[] arguments)
    {
        var command = arguments.FirstOrDefault();
        var args = arguments.Skip(1).ToList();
        try
        {
            switch (command)
            {
                case null or "-h" or "--help" or "help":
                    Console.WriteLine(Usage);
                    return 0;
                case "probe":
                    Probe(args);
                    break;
                case "detect-usb":
                    DetectUsb(new CliOptions(args));
                    break;
                case "setup":
                    Setup(DaemonConfigPath(args));
                    break;
                case "init":
                    var options = new CliOptions(args);
                    Initialize(options, TakeConfigPath(options));
                    break;
                case "logs":
                    ShowLogs(new CliOptions(args));
                    break;
                case "daemon" or "validate-config":
                    var path = DaemonConfigPath(args);
                    if (command == "daemon")
                        return DaemonEntry.Run(path);
                    _ = AppConfig.Load(path);
                    Console.WriteLine("Config is valid.");
                    break;
                case "get-input" or "set-input":
                    Input(args, command == "set-input");
                    break;
                default:
                    throw new ArgumentException($"unknown command '{command}'. Run --help for usage.");
            }
            return 0;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine($"Error: {error.Message}");
            return 1;
        }
    }

    public static string DaemonConfigPath(List<string> args)
    {
        var options = new CliOptions(args);
        var path = TakeConfigPath(options);
        options.RequireEmpty();
        return path;
    }

    private static string TakeConfigPath(CliOptions options) =>
        options.TakeOption("--config") is { } path ? Path.GetFullPath(path) : AppConfig.DefaultPath;

    private static void ShowLogs(CliOptions options)
    {
        string configPath = TakeConfigPath(options);
        var rawLines = options.TakeOption("--lines") ?? "40";
        options.RequireEmpty();
        if (!int.TryParse(rawLines, out int lines) || lines <= 0)
            throw new ArgumentException("--lines must be a positive integer");
        WriteLogTail(configPath, lines, Console.OpenStandardOutput());
    }

    internal static void WriteLogTail(string configPath, int lines, Stream output)
    {
        var config = AppConfig.Load(configPath);
        var logPath = RotatingLogger.ResolveLogPath(config.Logging, configPath) ??
            throw new InvalidOperationException("Set logging.file in the configuration and restart the daemon.");
        using var stream = File.Open(logPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        long end = stream.Length;
        long offset = end;
        var buffer = new byte[8192];
        while (offset > 0 && lines > 0)
        {
            int length = (int)Math.Min(offset, buffer.Length);
            offset -= length;
            stream.Position = offset;
            stream.ReadExactly(buffer.AsSpan(0, length));
            for (int index = length - 1; index >= 0; index--)
            {
                // 文件末尾的换行属于最后一行。
                if (buffer[index] == '\n' && offset + index + 1 != end && --lines == 0)
                {
                    offset += index + 1;
                    break;
                }
            }
        }
        stream.Position = offset;
        while (stream.Position < end)
        {
            int count = stream.Read(buffer.AsSpan(0, (int)Math.Min(end - stream.Position, buffer.Length)));
            if (count == 0)
                break;
            output.Write(buffer.AsSpan(0, count));
        }
        output.Flush();
    }

    private sealed class CliOptions(IEnumerable<string> arguments)
    {
        private readonly string?[] args = arguments.ToArray();

        internal string[] Remaining => args.OfType<string>().ToArray();

        internal bool TakeFlag(string name)
        {
            int index = Array.IndexOf(args, name);
            if (index < 0)
                return false;
            args[index] = null;
            if (args.Contains(name))
                throw new ArgumentException($"use {name} only once");
            return true;
        }

        internal string? TakeOption(string name, bool repeatable = false)
        {
            int index = Array.IndexOf(args, name);
            if (index < 0)
                return null;
            if (index + 1 >= args.Length || args[index + 1] is not { Length: > 0 } value || value.StartsWith('-'))
                throw new ArgumentException($"{name} requires a value");
            // 保留原始位置，避免已处理的参数把两个不相邻的参数拼成一组。
            args[index] = null;
            args[index + 1] = null;
            if (!repeatable && args.Contains(name))
                throw new ArgumentException($"use {name} only once");
            return value;
        }

        internal void RequireEmpty()
        {
            if (args.OfType<string>().FirstOrDefault() is { } extra)
                throw new ArgumentException($"unexpected argument '{extra}'");
        }
    }

    private static void Input(List<string> args, bool setting)
    {
        int required = setting ? 1 : 0;
        if (args.Count < required || args.Count > required + 1)
            throw new ArgumentException($"invalid arguments for {(setting ? "set-input" : "get-input")}");
        ushort? input = setting ? InputCodes.Parse(args[0]) : null;
        var selector = args.Count > required ? new MonitorMatch(NameContains: args[required]) : null;
        ManualDdc(displays =>
        {
            var display = Ddc.Select(displays, selector);
            if (input is ushort target)
            {
                Ddc.Set(display, Ddc.InputCode, target, 1, static () => true);
                Console.WriteLine($"Sent {InputCodes.Format(target)}");
            }
            else
                Console.WriteLine(InputCodes.Format(Ddc.Get(display, Ddc.InputCode, static () => true)));
            return 0;
        });
    }

    private static T ManualDdc<T>(Func<IReadOnlyList<PhysicalDisplay>, T> work) =>
        Task.Factory.StartNew(() => Ddc.Locked(static () => true, () => Ddc.WithDisplays(work)),
            CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default).GetAwaiter().GetResult();
}
