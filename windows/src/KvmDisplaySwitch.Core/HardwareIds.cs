using System.Globalization;
using System.Text.RegularExpressions;

namespace KvmDisplaySwitch.Core;

public static class InputCodes
{
    public static ushort Parse(string raw) => raw.Trim().ToLowerInvariant() switch
    {
        "dp1" => 15,
        "dp2" => 16,
        "hdmi1" => 17,
        "hdmi2" => 18,
        "usbc" or "usb-c" => 27,
        var value when TryNumber(value, out var number) => number,
        _ => throw new FormatException("invalid input code")
    };

    public static bool TryNumber(string value, out ushort number)
    {
        var hex = value.StartsWith("0x", StringComparison.OrdinalIgnoreCase);
        return ushort.TryParse(value.AsSpan(hex ? 2 : 0), hex ? NumberStyles.AllowHexSpecifier : NumberStyles.None,
            CultureInfo.InvariantCulture, out number) && !value.Contains('\0');
    }

    public static string? Label(uint value) =>
        value switch { 15 => "dp1", 16 => "dp2", 17 => "hdmi1", 18 => "hdmi2", 27 => "usbc", _ => null };

    public static string Format(uint value)
    {
        var name = Label(value);
        return name is null ? $"{value} (0x{value:X2})" : $"{value} (0x{value:X2}, {name})";
    }
}

public static partial class HardwareIds
{
    [GeneratedRegex("""(?:^|[\\#&])VID_([0-9A-F]{4})(?=[\\#&]|$)""",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex VendorRegex();

    [GeneratedRegex("""(?:^|[\\#&])PID_([0-9A-F]{4})(?=[\\#&]|$)""",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex ProductRegex();

    public static bool TryParse(string hardwareId, out ushort vendorId, out ushort productId)
    {
        vendorId = productId = 0;
        // 接口路径的实例段可能含有序列号，只解析总线类型后的硬件 ID 段。
        var parts = hardwareId.Split(['\\', '#'], StringSplitOptions.RemoveEmptyEntries);
        int index = parts.FirstOrDefault() == "?" ? 2 : parts.Length == 1 ? 0 : 1;
        if (index >= parts.Length)
            return false;
        var vendor = VendorRegex().Matches(parts[index]);
        var product = ProductRegex().Matches(parts[index]);
        if (vendor.Count != 1 || product.Count != 1)
            return false;
        vendorId = ushort.Parse(vendor[0].Groups[1].Value, NumberStyles.HexNumber, CultureInfo.InvariantCulture);
        productId = ushort.Parse(product[0].Groups[1].Value, NumberStyles.HexNumber, CultureInfo.InvariantCulture);
        return vendorId != 0 && productId != 0;
    }
}
