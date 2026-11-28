using System.Security.Cryptography;
using System.Text;
using KvmDisplaySwitch.Core;

namespace KvmDisplaySwitch.Windows;

public static partial class Cli
{
    private static UsbFilter ParseWatch(string value)
    {
        var parts = value.Split('@', 2);
        var ids = parts[0].Split(':');
        if (ids.Length != 2 || !InputCodes.TryNumber(ids[0], out var vendor) || vendor == 0 ||
            !InputCodes.TryNumber(ids[1], out var product) || product == 0 ||
            (parts.Length == 2 && parts[1].Length == 0))
            throw new ArgumentException("--watch expects VID:PID or VID:PID@locationId");
        return new UsbFilter(vendor, product, null, parts.Length == 2 ? parts[1] : null);
    }

    private static MonitorMatch MatchDisplay(DisplayMetadata metadata) =>
        new(metadata.Name, metadata.ManufacturerId, metadata.ProductId);

    internal static MonitorMatch?[] UniqueSetupMatches(IReadOnlyList<PhysicalDisplay> displays) =>
        displays.Select(display =>
        {
            var match = MatchDisplay(display.Metadata);
            return displays.Count(item => item.Matches(match)) == 1 && !Ddc.HasUnreadableMetadata(displays, match)
                ? match : null;
        }).ToArray();

    private static object BuildConfig(IEnumerable<UsbFilter> watches, ushort attach, ushort? detach = null,
        MonitorMatch? match = null, int? writeCount = null)
    {
        var rule = new Dictionary<string, object> { ["id"] = "main", ["onAttach"] = new { input = attach } };
        if (detach is ushort input)
            rule.Add("onDetach", new { input });
        if (match is not null)
        {
            var matchFields = new Dictionary<string, object>();
            if (match.NameContains is { } name)
                matchFields.Add("nameContains", name);
            if (match.ManufacturerId is { } manufacturer)
                matchFields.Add("manufacturerId", manufacturer);
            if (match.ProductId is { } product)
                matchFields.Add("productId", product);
            rule.Add("match", matchFields);
        }
        if (writeCount is int count)
            rule.Add("writeCount", count);
        return new
        {
            version = 1,
            watchDevices = CliJson.WatchFilters(watches),
            monitors = new[] { rule },
            logging = new { file = "daemon.log" }
        };
    }

    private static Mutex AcquireConfigLock(string folder)
    {
        string canonical = Path.GetFullPath(folder)
            .TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
            .ToUpperInvariant();
        string hash = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(canonical)));
        var mutex = new Mutex(false, $@"Local\kvm-display-switch-config-{hash}");
        try
        {
            try { mutex.WaitOne(); }
            catch (AbandonedMutexException) { }
            return mutex;
        }
        catch
        {
            mutex.Dispose();
            throw;
        }
    }

    private static string? WriteConfig(byte[] data, string path, bool force)
    {
        _ = AppConfig.Parse(data);
        string fullPath = Path.GetFullPath(path);
        string folder = Path.GetDirectoryName(fullPath)
            ?? throw new IOException($"Cannot determine the parent directory for {path}.");
        Directory.CreateDirectory(folder);
        // 备份与替换分两步，同一目录内的配置写入通过命名互斥锁串行化，避免与目标文件名冲突。
        using var lease = AcquireConfigLock(folder);
        try
        {
            string tmpConfig = Path.Combine(folder, $".config-{Guid.NewGuid()}.tmp");
            try
            {
                using (var file = File.Open(tmpConfig, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    file.Write(data);
                    file.WriteByte((byte)'\n');
                }
                if (File.Exists(fullPath))
                {
                    if (!force)
                        throw new IOException($"A config already exists at {fullPath}. Use --force to save a backup and replace it.");
                    string backup = fullPath + ".bak";
                    string tmpBak = Path.Combine(folder, $".config-{Guid.NewGuid()}.tmp");
                    try
                    {
                        using (var original = File.Open(fullPath, FileMode.Open, FileAccess.Read, FileShare.Read))
                        using (var saved = File.Open(tmpBak, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                            original.CopyTo(saved);
                        File.Move(tmpBak, backup, overwrite: true);
                    }
                    finally { File.Delete(tmpBak); }
                    File.Move(tmpConfig, fullPath, overwrite: true);
                    return backup;
                }
                File.Move(tmpConfig, fullPath);
                return null;
            }
            finally { File.Delete(tmpConfig); }
        }
        finally { lease.ReleaseMutex(); }
    }

    private static void Initialize(CliOptions options, string path)
    {
        bool json = false, force = false;
        object config;
        var args = options.Remaining;
        if (args.Length > 0 && !args[0].StartsWith('-'))
        {
            if (args.Length is < 3 or > 4 || !InputCodes.TryNumber(args[0], out var vendor) || vendor == 0 ||
                !InputCodes.TryNumber(args[1], out var product) || product == 0)
                throw new ArgumentException("usage: init <vid> <pid> <attach-input> [detach-input] [--config <path>]");
            config = BuildConfig([new UsbFilter(vendor, product, null, null)], InputCodes.Parse(args[2]),
                args.Length == 4 ? InputCodes.Parse(args[3]) : null);
        }
        else
        {
            var watches = new List<UsbFilter>();
            while (options.TakeOption("--watch", repeatable: true) is { } raw)
                watches.Add(ParseWatch(raw));
            string? attachArg = options.TakeOption("--attach");
            if (watches.Count == 0 || attachArg is null)
                throw new ArgumentException("init needs at least one --watch and an --attach value");
            var detachArg = options.TakeOption("--detach");
            var displayName = options.TakeOption("--display");
            bool displayAuto = options.TakeFlag("--display-auto");
            var countArg = options.TakeOption("--write-count");
            json = options.TakeFlag("--json");
            force = options.TakeFlag("--force");
            options.RequireEmpty();

            ushort? detach = detachArg is null || detachArg.Equals("none", StringComparison.OrdinalIgnoreCase)
                ? null : InputCodes.Parse(detachArg);
            int? writeCount = null;
            if (countArg is not null)
            {
                if (!int.TryParse(countArg, out int count) || count is < 1 or > 3)
                    throw new ArgumentException("--write-count must be between 1 and 3");
                writeCount = count;
            }
            bool attachAuto = attachArg.Equals("auto", StringComparison.OrdinalIgnoreCase);
            ushort attach = attachAuto ? (ushort)0 : InputCodes.Parse(attachArg);
            MonitorMatch? match = displayName is null ? null : new MonitorMatch(NameContains: displayName);
            if (attachAuto || displayAuto)
            {
                var live = ManualDdc(displays =>
                {
                    var display = Ddc.Select(displays, match, requireMapped: attachAuto);
                    ushort input = attach;
                    if (attachAuto)
                    {
                        try { input = DisplayReading.ReadInput(display); }
                        catch (Exception error) { throw InputReadError(error.Message); }
                    }
                    return (display.Metadata, Input: input);
                });
                attach = live.Input;
                if (displayAuto)
                    match = MatchDisplay(live.Metadata);
            }
            config = BuildConfig(watches, attach, detach, match, writeCount);
        }
        string? backup = WriteConfig(CliJson.Encode(config), path, force);
        if (json)
            CliJson.Print(new { configPath = path, backupPath = backup, config });
        else
        {
            Console.WriteLine($"Created {path}");
            if (backup is not null)
                Console.WriteLine($"Backup saved to {backup}");
        }
    }

    private static InvalidOperationException InputReadError(string details) =>
        new($"Could not read this computer's monitor input. Select this computer on the monitor, enable DDC/CI, and try again. ({details})");

    private static string Prompt(string message)
    {
        Console.Error.WriteLine(message);
        return Console.ReadLine()?.Trim() ?? throw new InvalidOperationException("Setup ended before saving. Open setup again to continue.");
    }

    private static int Choose(string[] names, string message)
    {
        for (int index = 0; index < names.Length; index++)
            Console.Error.WriteLine($"  {index + 1}. {names[index]}");
        while (true)
        {
            if (int.TryParse(Prompt(message), out int number) && number >= 1 && number <= names.Length)
                return number - 1;
            Console.Error.WriteLine($"Enter a number from 1 to {names.Length}.");
        }
    }

    private static UsbFilter[] SetupUsb()
    {
        var mode = Prompt("Press Enter to find the USB switcher, or type M to pick a USB device.");
        if (!mode.Equals("m", StringComparison.OrdinalIgnoreCase))
        {
            var initial = DeviceInventory.Snapshot(includeMetadata: true);
            if (initial.Length != 0 && CaptureUsb(initial, 30) is { } cycle)
            {
                var result = UsbDetection.Recommend(initial, cycle.Away, cycle.Returned);
                foreach (var warning in result.Warnings)
                    Console.Error.WriteLine(warning);
                if (result.WatchDevices.Length != 0)
                {
                    Console.Error.WriteLine("Verified that the USB devices disconnect and reconnect with the switcher.");
                    return result.WatchDevices;
                }
            }
            Console.Error.WriteLine("No USB device was verified. Switch back to this computer to pick a device.");
            _ = Prompt("Press Enter when you are back on this computer.");
        }
        var baseline = DeviceInventory.Snapshot(includeMetadata: true);
        var devices = baseline.Where(device => device.VendorId != 0 && device.ProductId != 0).ToArray();
        if (devices.Length == 0)
            throw new InvalidOperationException("No USB devices found. Connect the switcher to this computer and run setup again.");
        int index = Choose(devices.Select(device =>
            $"{device.DisplayName} ({device.UsbIds}, port {device.SafeLocations.FirstOrDefault() ?? "unknown"})").ToArray(),
            "Choose a USB device plugged into the switcher.");
        var selected = devices[index];
        var pair = new UsbFilter(selected.VendorId, selected.ProductId, null, null);
        var filter = baseline.Count(device => device.Matches(pair)) > 1 ? UsbDetection.UniquePort(selected, baseline) ?? pair : pair;
        if (CaptureUsb(baseline, 30, filter) is not { } manual ||
            !UsbDetection.Replays([filter], baseline, manual.Away, manual.Returned))
            throw new InvalidOperationException("That USB device did not pass the switch test. Run setup again and pick a device that moves with the switcher.");
        Console.Error.WriteLine("Verified that the USB device disconnects and reconnects with the switcher.");
        return [filter];
    }

    private static void Setup(string path)
    {
        Console.Error.WriteLine("1. Read this computer's monitor input");
        var (names, matches, unreadable) = ManualDdc(items => (
            items.Select(display => display.Metadata.Name ?? "External display").ToArray(),
            UniqueSetupMatches(items), items.Any(display => display.Metadata.Unavailable)));
        if (names.Length == 0)
            throw new InvalidOperationException("No external display found. Connect it, select this computer on the monitor, and run setup again.");
        var ambiguity = unreadable
            ? "Setup could not read model details for one or more monitors. Reconnect the monitors or disconnect the other monitors, then run setup again."
            : "Some monitors report identical or overlapping model details, so v1 rules cannot target just one. Disconnect the other monitor or check whether the monitors can report different names or product IDs, then run setup again.";
        if (matches.All(match => match is null))
            throw new InvalidOperationException(ambiguity);
        for (int i = 0; i < names.Length; i++)
            if (matches[i] is null)
                names[i] += " (cannot be selected)";
        int index = names.Length == 1 ? 0 : Choose(names, "Which monitor should follow the USB switcher?");
        var match = matches[index] ?? throw new InvalidOperationException(ambiguity);
        var reading = ManualDdc(items => DisplayReading.Read(Ddc.Select(items, match)));
        if (reading.Input is not ushort attach)
            throw InputReadError(reading.InputError ?? "Unavailable");
        Console.WriteLine($"This computer's input number is {attach}. The number can differ from the label next to the port.");
        reading.PrintCapabilities();

        Console.Error.WriteLine("\n2. Find the USB device that follows the switcher");
        var filters = SetupUsb();

        Console.Error.WriteLine("\n3. Save your setup");
        Console.Error.WriteLine("Press Enter to skip switching away. Start here if you're setting up both computers and the monitor accepts commands on inactive inputs.");
        Console.Error.WriteLine("If switching is one-way, enter the other computer's real input number from setup or probe on that computer.");
        ushort? detach = null;
        while (true)
        {
            var reply = Prompt("Other computer's input number (Enter to skip):");
            if (reply.Length == 0)
                break;
            if (InputCodes.TryNumber(reply, out ushort value))
            {
                detach = value;
                break;
            }
            Console.Error.WriteLine("Enter the input number shown on the other computer, or press Enter to skip.");
        }
        var data = CliJson.Encode(BuildConfig(filters, attach, detach, match));
        Console.WriteLine($"Config preview for {path}");
        Console.WriteLine(Encoding.UTF8.GetString(data));
        bool exists = File.Exists(path);
        if (exists)
            Console.Error.WriteLine($"Saving will replace your current config and keep a copy at {path}.bak.");
        if (!Prompt("Save this setup? [y/N]").Equals("y", StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("Setup canceled. Your config was not saved.");
        string? backup = WriteConfig(data, path, exists);
        Console.WriteLine($"Saved {path}");
        if (backup is not null)
            Console.WriteLine($"Backup saved to {backup}");
        Console.WriteLine("\n=== Second Computer Handoff ===");
        Console.WriteLine($"This computer's verified input number: {attach}");
        Console.WriteLine("Keep this number for setup on the other computer if switching works in only one direction.");
    }
}
