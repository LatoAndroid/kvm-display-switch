using System.Text.Json;
using KvmDisplaySwitch.Core;

namespace KvmDisplaySwitch.Windows;

public static class Cli
{
    private const string Usage = """
        kvm-display-switch

          probe [--show-serial] [usb]
          init <vid> <pid> <attach-input> [detach-input] [--config <path>]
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
                case "init":
                    Initialize(args, TakeConfigPath(args));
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
        var path = TakeConfigPath(args);
        if (args.Count != 0)
            throw new ArgumentException($"unexpected argument '{args[0]}'");
        return path;
    }

    private static string TakeConfigPath(List<string> args)
    {
        int index = args.IndexOf("--config");
        if (index < 0)
            return AppConfig.DefaultPath;
        if (index + 1 >= args.Count || string.IsNullOrEmpty(args[index + 1]))
            throw new ArgumentException("--config requires a path");
        var path = Path.GetFullPath(args[index + 1]);
        args.RemoveRange(index, 2);
        return path;
    }

    private static void Initialize(List<string> args, string path)
    {
        if (args.Count is < 3 or > 4 || !InputCodes.TryNumber(args[0], out var vid) || vid == 0 ||
            !InputCodes.TryNumber(args[1], out var pid) || pid == 0)
            throw new ArgumentException("usage: init <vid> <pid> <attach-input> [detach-input] [--config <path>]");

        var rule = new Dictionary<string, object> { ["id"] = "main", ["onAttach"] = new { input = InputCodes.Parse(args[2]) } };
        if (args.Count == 4)
            rule.Add("onDetach", new { input = InputCodes.Parse(args[3]) });
        var json = new
        {
            version = 1,
            watchDevices = new[] { new { vendorId = vid, productId = pid } },
            monitors = new[] { rule },
            logging = new { file = "daemon.log" }
        };
        string folder = Path.GetDirectoryName(path)!;
        Directory.CreateDirectory(folder);
        string temporary = Path.Combine(folder, $".config-{Guid.NewGuid()}.tmp");
        try
        {
            using (var file = File.Open(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                JsonSerializer.Serialize(file, json, new JsonSerializerOptions { WriteIndented = true });
                file.WriteByte((byte)'\n');
            }
            File.Move(temporary, path);
        }
        finally { File.Delete(temporary); }
        Console.WriteLine($"Created {path}");
    }

    private static void Probe(List<string> args)
    {
        if (args.Any(arg => arg is not ("--show-serial" or "usb")) || args.Distinct().Count() != args.Count)
            throw new ArgumentException("usage: probe [--show-serial] [usb]");
        if (!args.Contains("usb"))
        {
            bool showSerial = args.Contains("--show-serial");
            ManualDdc(displays =>
            {
                if (displays.Count == 0)
                    Console.WriteLine("No external DDC displays found.");
                for (int index = 0; index < displays.Count; index++)
                {
                    var display = displays[index];
                    var meta = display.Metadata;
                    var serial = meta.Serial is null ? "unknown" : showSerial ? meta.Serial : "****";
                    var name = meta.Name ?? "Unknown display";
                    Console.WriteLine($"[{index}] {name} manufacturerId={meta.ManufacturerId ?? "unknown"} productId={meta.ProductId?.ToString() ?? "unknown"} serial={serial}");
                    if (!display.IsMapped)
                    {
                        Console.WriteLine("  No unique DDC/CI handle");
                        continue;
                    }
                    Report("Input", () => InputCodes.Format(Ddc.Get(display, Ddc.InputCode, static () => true)));
                    Report("Capabilities", () => $"{Ddc.CapabilitiesLength(display, static () => true)} bytes");
                }
                return 0;
            });
        }
        var devices = DeviceInventory.Snapshot();
        if (devices.Length == 0)
            Console.WriteLine("No USB devices found.");
        foreach (var device in devices)
        {
            var locations = device.Locations.Length == 0 ? "unknown" : string.Join(" | ", device.Locations);
            Console.WriteLine($"VID=0x{device.VendorId:X4} PID=0x{device.ProductId:X4} locationId={locations}");
        }
    }

    private static void Report(string label, Func<string> read)
    {
        try { Console.WriteLine($"  {label}: {read()}"); }
        catch (Exception error) { Console.WriteLine($"  {label}: {error.Message}"); }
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
