using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using KvmDisplaySwitch.Core;
using Microsoft.Win32.SafeHandles;

namespace KvmDisplaySwitch.Windows;

internal sealed partial record UsbDevice(ushort VendorId, ushort ProductId, string[] Locations,
    string? Name = null, bool? IsHub = null, string? InstanceId = null)
{
    internal string UsbIds => $"VID=0x{VendorId:X4} PID=0x{ProductId:X4}";
    internal string DisplayName => (Name ?? "USB device") + (IsHub == true ? " [Hub]" : "");
    internal IEnumerable<string> SafeLocations => Locations.Where(location => TopologyPath().IsMatch(location));

    [GeneratedRegex(@"\APCIROOT\([0-9A-F]+\)(?:#(?:PCI|USBROOT|USB|USBMI)\([0-9A-F]+\))*#USB\([0-9A-F]+\)(?:#USBMI\([0-9A-F]+\))?\z",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex TopologyPath();

    internal bool Matches(UsbFilter filter) => VendorId == filter.VendorId && ProductId == filter.ProductId &&
        (filter.LocationId is null || Locations.Contains(filter.LocationId, StringComparer.OrdinalIgnoreCase));
}

internal static class DeviceInventory
{
    internal static readonly Guid UsbInterface = new("A5DCBF10-6530-11D2-901F-00C04FB951ED");
    private const int ErrorInsufficientBuffer = 122;
    private const int ErrorNoMoreItems = 259;
    private const int ErrorInvalidData = 13;
    private const int ErrorNotFound = 1168;
    private const uint DigcfPresent = 2;
    private const uint DigcfDeviceInterface = 16;
    private const uint SpdrpDeviceDesc = 0x00;
    private const uint SpdrpCompatibleIds = 0x02;
    private const uint SpdrpFriendlyName = 0x0C;
    private const uint SpdrpLocationPaths = 35;
    private const uint RegSz = 1;
    private const uint RegMultiSz = 7;
    private const uint RegBinary = 3;

    internal static UsbDevice[] Snapshot() => Snapshot(includeMetadata: false);

    internal static UsbDevice[] Snapshot(bool includeMetadata)
    {
        var usb = UsbInterface;
        using var set = SetupDiGetClassDevsW(ref usb, null, 0, DigcfPresent | DigcfDeviceInterface);
        if (set.IsInvalid)
            throw NativeError("SetupDiGetClassDevsW");
        var devices = new Dictionary<string, UsbDevice>(StringComparer.OrdinalIgnoreCase);
        for (uint index = 0; ; index++)
        {
            var data = new InterfaceData { Size = (uint)Marshal.SizeOf<InterfaceData>() };
            if (!SetupDiEnumDeviceInterfaces(set, 0, ref usb, index, ref data))
            {
                int error = Marshal.GetLastPInvokeError();
                if (error == ErrorNoMoreItems)
                    return devices.Values.ToArray();
                throw NativeError("SetupDiEnumDeviceInterfaces", error);
            }

            var (path, info) = ReadDetail(set, ref data);
            if (!HardwareIds.TryParse(path, out ushort vendorId, out ushort productId) || devices.ContainsKey(path))
                continue;
            var locations = ReadLocations(set, ref info);
            if (!includeMetadata)
            {
                devices.Add(path, new UsbDevice(vendorId, productId, locations));
                continue;
            }
            var name = ReadOptionalProperty(set, ref info, SpdrpFriendlyName, RegSz).FirstOrDefault()
                ?? ReadOptionalProperty(set, ref info, SpdrpDeviceDesc, RegSz).FirstOrDefault();
            var classes = ReadOptionalProperty(set, ref info, SpdrpCompatibleIds, RegMultiSz)
                .Where(id => id.StartsWith(@"USB\Class_", StringComparison.OrdinalIgnoreCase)).ToArray();
            bool? isHub = classes.Length == 0 ? null :
                classes.Any(id => id.Equals(@"USB\Class_09", StringComparison.OrdinalIgnoreCase) ||
                    id.StartsWith(@"USB\Class_09&", StringComparison.OrdinalIgnoreCase));
            devices.Add(path, new UsbDevice(vendorId, productId, locations, name, isHub, path));
        }
    }

    internal static byte[]? ReadEdid(string path)
    {
        if (string.IsNullOrEmpty(path))
            return null;
        using var set = SetupDiCreateDeviceInfoList(0, 0);
        if (set.IsInvalid)
            return null;
        var data = new InterfaceData { Size = (uint)Marshal.SizeOf<InterfaceData>() };
        if (!SetupDiOpenDeviceInterfaceW(set, path, 0, ref data))
            return null;
        DeviceInfo info;
        try { (_, info) = ReadDetail(set, ref data); }
        catch (Win32Exception) { return null; }
        const uint globalScope = 1, deviceKey = 1, keyQueryValue = 1;
        using var key = SetupDiOpenDevRegKey(set, ref info, globalScope, 0, deviceKey, keyQueryValue);
        if (key.IsInvalid)
            return null;
        uint size = 0;
        if (RegQueryValueExW(key, "EDID", 0, out uint type, null, ref size) != 0 ||
            type != RegBinary || size is < 128 or > 32768)
            return null;
        var edid = new byte[size];
        return RegQueryValueExW(key, "EDID", 0, out type, edid, ref size) == 0 && type == RegBinary && size >= 128
            ? edid : null;
    }

    private static (string Path, DeviceInfo Info) ReadDetail(DeviceSet set, ref InterfaceData data)
    {
        var info = new DeviceInfo { Size = (uint)Marshal.SizeOf<DeviceInfo>() };
        if (SetupDiGetDeviceInterfaceDetailW(set, ref data, 0, 0, out uint size, 0) ||
            Marshal.GetLastPInvokeError() != ErrorInsufficientBuffer || size < 6)
            throw NativeError("SetupDiGetDeviceInterfaceDetailW (size)");
        nint buffer = Marshal.AllocHGlobal(checked((int)size));
        try
        {
            // cbSize 包含体系结构相关的尾部对齐，DevicePath 的偏移仍是 4。
            Marshal.WriteInt32(buffer, nint.Size == 8 ? 8 : 6);
            if (!ReadInterfaceDetail(set, ref data, buffer, size, out var used, ref info))
                throw NativeError("SetupDiGetDeviceInterfaceDetailW");
            if (used < 6 || used > size)
                throw NativeError("SetupDiGetDeviceInterfaceDetailW (invalid size)", ErrorInvalidData);
            var path = Marshal.PtrToStringUni(buffer + sizeof(uint), checked((int)(used - sizeof(uint)) / 2));
            if (string.IsNullOrEmpty(path) || path[0] == '\0')
                throw NativeError("SetupDiGetDeviceInterfaceDetailW (empty path)", ErrorInvalidData);
            int terminator = path.IndexOf('\0');
            return (terminator < 0 ? path : path[..terminator], info);
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static string[] ReadLocations(DeviceSet set, ref DeviceInfo info)
    {
        if (!SetupDiGetDeviceRegistryPropertyW(set, ref info, SpdrpLocationPaths, out _, null, 0, out uint size))
        {
            int error = Marshal.GetLastPInvokeError();
            if (error is ErrorInvalidData or ErrorNotFound)
                return [];
            if (error != ErrorInsufficientBuffer)
                throw NativeError("SetupDiGetDeviceRegistryPropertyW (size)", error);
        }
        if (size == 0)
            return [];
        var buffer = new byte[size];
        if (!SetupDiGetDeviceRegistryPropertyW(set, ref info, SpdrpLocationPaths, out uint type, buffer, size, out uint used))
            throw NativeError("SetupDiGetDeviceRegistryPropertyW");
        if (type != RegMultiSz || used > size || used % 2 != 0)
            throw NativeError("SetupDiGetDeviceRegistryPropertyW (invalid location paths)", ErrorInvalidData);
        return Encoding.Unicode.GetString(buffer, 0, (int)used).Split('\0', StringSplitOptions.RemoveEmptyEntries);
    }

    private static string[] ReadOptionalProperty(DeviceSet set, ref DeviceInfo info, uint property, uint expectedType)
    {
        if (SetupDiGetDeviceRegistryPropertyW(set, ref info, property, out _, null, 0, out uint size) ||
            Marshal.GetLastPInvokeError() != ErrorInsufficientBuffer || size == 0 || size > 65536)
            return [];
        var buffer = new byte[size];
        if (!SetupDiGetDeviceRegistryPropertyW(set, ref info, property, out uint type, buffer, size, out uint used) ||
            type != expectedType || used > size || used % 2 != 0)
            return [];
        var value = Encoding.Unicode.GetString(buffer, 0, (int)used);
        return value.Split('\0', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
    }

    internal static Win32Exception NativeError(string api, int? error = null)
    {
        var exception = new Win32Exception(error ?? Marshal.GetLastPInvokeError());
        return new Win32Exception(exception.NativeErrorCode, $"{api}: {exception.Message}");
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct InterfaceData
    {
        public uint Size;
        public Guid ClassGuid;
        public uint Flags;
        public nuint Reserved;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DeviceInfo
    {
        public uint Size;
        public Guid ClassGuid;
        public uint DeviceInstance;
        public nuint Reserved;
    }

    private sealed class DeviceSet : SafeHandleZeroOrMinusOneIsInvalid
    {
        public DeviceSet() : base(true) { }
        protected override bool ReleaseHandle() => SetupDiDestroyDeviceInfoList(handle);
    }

    [DllImport("setupapi.dll", ExactSpelling = true, CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern DeviceSet SetupDiGetClassDevsW(ref Guid classGuid, string? enumerator, nint parent, uint flags);

    [DllImport("setupapi.dll", ExactSpelling = true, SetLastError = true)]
    private static extern DeviceSet SetupDiCreateDeviceInfoList(nint classGuid, nint parent);

    [DllImport("setupapi.dll", ExactSpelling = true, CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool SetupDiOpenDeviceInterfaceW(DeviceSet set, string path, uint flags, ref InterfaceData data);

    [DllImport("setupapi.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool SetupDiEnumDeviceInterfaces(DeviceSet set, nint deviceInfo, ref Guid classGuid,
        uint index, ref InterfaceData data);

    [DllImport("setupapi.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool SetupDiGetDeviceInterfaceDetailW(DeviceSet set, ref InterfaceData data, nint detail,
        uint detailSize, out uint requiredSize, nint deviceInfo);

    [DllImport("setupapi.dll", EntryPoint = "SetupDiGetDeviceInterfaceDetailW", ExactSpelling = true, SetLastError = true)]
    private static extern bool ReadInterfaceDetail(DeviceSet set, ref InterfaceData data, nint detail, uint detailSize,
        out uint requiredSize, ref DeviceInfo deviceInfo);

    [DllImport("setupapi.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool SetupDiGetDeviceRegistryPropertyW(DeviceSet set, ref DeviceInfo info, uint property,
        out uint type, [Out] byte[]? buffer, uint bufferSize, out uint requiredSize);

    [DllImport("setupapi.dll", ExactSpelling = true, SetLastError = true)]
    private static extern SafeRegistryHandle SetupDiOpenDevRegKey(DeviceSet set, ref DeviceInfo info, uint scope,
        uint hardwareProfile, uint keyType, uint access);

    [DllImport("setupapi.dll", ExactSpelling = true)]
    private static extern bool SetupDiDestroyDeviceInfoList(nint set);

    [DllImport("advapi32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern int RegQueryValueExW(SafeRegistryHandle key, string name, nint reserved, out uint type,
        [Out] byte[]? value, ref uint length);
}
