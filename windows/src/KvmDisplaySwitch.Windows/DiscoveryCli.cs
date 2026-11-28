using System.Text.Json;
using KvmDisplaySwitch.Core;

namespace KvmDisplaySwitch.Windows;

internal static class CliJson
{
    private static readonly JsonSerializerOptions Options = new(JsonSerializerDefaults.Web) { WriteIndented = true };

    internal static byte[] Encode<T>(T value) => JsonSerializer.SerializeToUtf8Bytes(value, Options);

    internal static void Print<T>(T value)
    {
        var output = Console.OpenStandardOutput();
        output.Write(Encode(value));
        output.WriteByte((byte)'\n');
        output.Flush();
    }

    internal static Dictionary<string, object>[] WatchFilters(IEnumerable<UsbFilter> filters) =>
        filters.Select(filter =>
        {
            var item = new Dictionary<string, object> { ["vendorId"] = filter.VendorId, ["productId"] = filter.ProductId };
            if (filter.LocationId is { } location)
                item.Add("locationId", location);
            return item;
        }).ToArray();
}

internal sealed record InputInfo(ushort Code)
{
    public string Hex => $"0x{Code:X2}";
    public string? Label => InputCodes.Label(Code);
}

internal sealed record DisplayReading(ushort? Input, string? InputError, CapabilitiesResult Capabilities)
{
    internal static ushort ReadInput(PhysicalDisplay display)
    {
        uint value = Ddc.Get(display, Ddc.InputCode, static () => true);
        return value <= ushort.MaxValue ? (ushort)value : throw new InvalidOperationException("input code exceeds 65535");
    }

    internal static DisplayReading Read(PhysicalDisplay display)
    {
        if (!display.IsMapped)
        {
            const string error = "No unique DDC/CI handle. Check display mirroring.";
            return new(null, error, new("error", [], error));
        }

        ushort? input = null;
        string? inputError = null;
        CapabilitiesResult capabilities;
        try { input = ReadInput(display); }
        catch (Exception error) { inputError = error.Message; }
        try { capabilities = CapabilitiesResult.Parse(Ddc.Capabilities(display, static () => true)); }
        catch (Exception error) { capabilities = new("error", [], error.Message); }
        return new(input, inputError, capabilities);
    }

    internal void PrintCapabilities()
    {
        var value = Capabilities.Inputs.Length == 0 ? Capabilities.Error ?? "Not reported by the monitor" :
            string.Join(", ", Capabilities.Inputs.Select(code => InputCodes.Format(code)));
        Console.WriteLine($"  Supported inputs: {value}");
    }
}

public static partial class Cli
{
    private static void Probe(List<string> args)
    {
        if (args.Any(arg => arg is not ("--json" or "--show-serial" or "usb")) || args.Distinct().Count() != args.Count)
            throw new ArgumentException("usage: probe [--json] [--show-serial] [usb]");
        bool showSerial = args.Contains("--show-serial");
        bool usbOnly = args.Contains("usb");
        (DisplayMetadata Meta, bool Mapped, DisplayReading Reading)[] displays = usbOnly ? [] :
            ManualDdc(items => items.Select(display => (display.Metadata, display.IsMapped, DisplayReading.Read(display))).ToArray());
        var devices = DeviceInventory.Snapshot(includeMetadata: true);
        if (args.Contains("--json"))
        {
            CliJson.Print(new
            {
                platform = "windows",
                configPath = AppConfig.DefaultPath,
                displays = displays.Select((item, index) => new
                {
                    index,
                    item.Meta.Name,
                    item.Meta.ManufacturerId,
                    item.Meta.ProductId,
                    serial = SerialText(item.Meta, showSerial),
                    uniqueHandle = item.Mapped,
                    currentInput = item.Reading.Input is ushort input ? new InputInfo(input) : null,
                    currentInputError = item.Reading.InputError,
                    capabilitiesStatus = item.Reading.Capabilities.Status,
                    supportedInputs = item.Reading.Capabilities.Inputs.Select(code => new InputInfo(code)),
                    capabilitiesError = item.Reading.Capabilities.Error
                }),
                usbDevices = devices.Select(device => new
                {
                    device.VendorId,
                    vendorIdHex = $"0x{device.VendorId:X4}",
                    device.ProductId,
                    productIdHex = $"0x{device.ProductId:X4}",
                    device.Name,
                    device.IsHub,
                    locationId = device.SafeLocations.FirstOrDefault()
                })
            });
            return;
        }
        if (displays.Length == 0 && !usbOnly)
            Console.WriteLine("No external DDC displays found.");
        for (int index = 0; index < displays.Length; index++)
        {
            var (meta, _, reading) = displays[index];
            Console.WriteLine($"[{index}] {meta.Name ?? "Unknown display"} manufacturerId={meta.ManufacturerId ?? "unknown"} productId={meta.ProductId?.ToString() ?? "unknown"} serial={SerialText(meta, showSerial) ?? "unknown"}");
            Console.WriteLine($"  Input: {(reading.Input is ushort input ? InputCodes.Format(input) : reading.InputError)}");
            reading.PrintCapabilities();
        }
        if (devices.Length == 0)
            Console.WriteLine("No USB devices found.");
        foreach (var device in devices)
        {
            var locations = device.Locations.Length == 0 ? "unknown" : string.Join(" | ", device.Locations);
            Console.WriteLine($"{device.UsbIds} locationId={locations} {device.DisplayName}");
        }
    }

    private static string? SerialText(DisplayMetadata meta, bool show) =>
        meta.Serial is null ? null : show ? meta.Serial : "****";

    private static (UsbDevice[] Away, UsbDevice[] Returned)? CaptureUsb(UsbDevice[] baseline, int seconds, UsbFilter? filter = null)
    {
        Console.Error.WriteLine("Press the USB switcher to switch away. Wait 2 seconds, then switch back.");
        return UsbDetection.Capture(baseline, seconds, filter);
    }

    private static void DetectUsb(CliOptions options)
    {
        bool json = options.TakeFlag("--json");
        var raw = options.TakeOption("--timeout") ?? "30";
        options.RequireEmpty();
        if (!int.TryParse(raw, out int seconds) || seconds is < 5 or > 120)
            throw new ArgumentException("--timeout must be between 5 and 120 seconds");

        var baseline = DeviceInventory.Snapshot(includeMetadata: true);
        UsbDetectionResult result;
        if (baseline.Length == 0)
            result = new([], ["No USB devices found. Connect the switcher to this computer and try again."]);
        else if (CaptureUsb(baseline, seconds) is { } cycle)
            result = UsbDetection.Recommend(baseline, cycle.Away, cycle.Returned);
        else
            result = new([], ["No complete USB switch cycle detected. Switch to this computer and try again."]);

        if (json)
        {
            CliJson.Print(new { watchDevices = CliJson.WatchFilters(result.WatchDevices), result.Warnings });
            return;
        }
        foreach (var warning in result.Warnings)
            Console.WriteLine(warning);
        if (result.WatchDevices.Length == 0)
            Console.WriteLine("No USB devices could be verified.");
        foreach (var filter in result.WatchDevices)
            Console.WriteLine($"0x{filter.VendorId:X4}:0x{filter.ProductId:X4}{(filter.LocationId is { } location ? "@" + location : "")}");
    }
}
