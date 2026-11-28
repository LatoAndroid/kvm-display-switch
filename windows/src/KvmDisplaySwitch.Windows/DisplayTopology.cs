using System.Buffers.Binary;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;

namespace KvmDisplaySwitch.Windows;

internal sealed record DisplayMetadata(string? Name, string? ManufacturerId, int? ProductId, string? Serial, bool Unavailable = false);
internal sealed record DisplayTarget(uint Technology, string? Name, ushort? ProductId, string? DevicePath, ushort? EdidManufacturer = null, bool MetadataUnavailable = false)
{
    internal bool IsExternal => Technology is not (6 or 11 or 13 or 15 or 17 or 0x80000000);

    internal DisplayMetadata ReadMetadata()
    {
        if (MetadataUnavailable)
            return new DisplayMetadata(null, null, null, null, Unavailable: true);
        var edid = DevicePath is { Length: > 0 } ? DeviceInventory.ReadEdid(DevicePath) : null;
        if (edid is { Length: >= 128 } && IsValidEdid(edid))
        {
            var manufacturer = BinaryPrimitives.ReadUInt16BigEndian(edid.AsSpan(8, 2));
            var product = BinaryPrimitives.ReadUInt16LittleEndian(edid.AsSpan(10, 2));
            var serial = BinaryPrimitives.ReadUInt32LittleEndian(edid.AsSpan(12, 4));
            var name = Name ?? EdidText(edid, 0xFC);
            return new DisplayMetadata(name, ManufacturerCode(manufacturer), product,
                EdidText(edid, 0xFF) ?? (serial == 0 || serial == uint.MaxValue ? null : serial.ToString(CultureInfo.InvariantCulture)));
        }

        // CCD 的设备路径提供对应显示器的硬件标识，即使其 EDID 注册表值缺失。
        var parts = DevicePath?.Split('#');
        var pnpId = parts is { Length: >= 3 } && parts[0].EndsWith("DISPLAY", StringComparison.OrdinalIgnoreCase)
            && parts[1].Length == 7 && parts[1][..3].All(char.IsAsciiLetter) ? parts[1][..3] : null;
        // CCD 按原始 EDID 字节顺序返回厂商编码。EDID 的厂商字段为大端序。
        pnpId ??= EdidManufacturer is ushort manufacturerId ? ManufacturerCode(BinaryPrimitives.ReverseEndianness(manufacturerId)) : null;
        return new DisplayMetadata(Name, pnpId, ProductId, null);
    }

    private static string? ManufacturerCode(ushort manufacturer)
    {
        var pnp = new string(new[] { (char)('A' - 1 + ((manufacturer >> 10) & 31)),
            (char)('A' - 1 + ((manufacturer >> 5) & 31)), (char)('A' - 1 + (manufacturer & 31)) });
        return pnp.All(c => c is >= 'A' and <= 'Z') ? pnp : null;
    }

    private static bool IsValidEdid(byte[] edid)
    {
        ReadOnlySpan<byte> header = [0, 255, 255, 255, 255, 255, 255, 0];
        return edid.AsSpan(0, 8).SequenceEqual(header) && edid.Take(128).Sum(b => b) % 256 == 0;
    }

    private static string? EdidText(byte[] edid, byte tag)
    {
        for (int offset = 54; offset < 126; offset += 18)
        {
            if (edid[offset] != 0 || edid[offset + 1] != 0 || edid[offset + 2] != 0 || edid[offset + 3] != tag)
                continue;
            var data = edid.AsSpan(offset + 5, 13);
            var end = data.IndexOfAny((byte)0, (byte)'\n');
            if (end >= 0)
                data = data[..end];
            var text = Encoding.ASCII.GetString(data).Trim();
            if (text.Length > 0 && text.All(c => c is >= ' ' and <= '~'))
                return text;
        }
        return null;
    }
}

internal static class DisplayTopology
{
    internal static Dictionary<string, List<DisplayTarget>> ActiveTargets()
    {
        const uint onlyActivePaths = 2;
        const int errorInsufficientBuffer = 122;
        for (var attempt = 0; attempt < 4; attempt++)
        {
            int error = GetDisplayConfigBufferSizes(onlyActivePaths, out uint pathCount, out uint modeCount);
            if (error != 0)
                throw DeviceInventory.NativeError("GetDisplayConfigBufferSizes", error);
            var paths = new DisplayPath[pathCount];
            var modes = new DisplayMode[modeCount];
            error = QueryDisplayConfig(onlyActivePaths, ref pathCount, paths, ref modeCount, modes, 0);
            if (error == errorInsufficientBuffer)
                continue;
            if (error != 0)
                throw DeviceInventory.NativeError("QueryDisplayConfig", error);

            var sources = new Dictionary<string, List<DisplayTarget>>(StringComparer.OrdinalIgnoreCase);
            foreach (var path in paths.AsSpan(0, checked((int)pathCount)))
            {
                var source = new SourceName
                {
                    Header = new InfoHeader(1, (uint)Marshal.SizeOf<SourceName>(), path.Source.Adapter, path.Source.Id)
                };
                error = ReadSource(ref source);
                if (error != 0 || string.IsNullOrEmpty(source.GdiName))
                    throw DeviceInventory.NativeError("DisplayConfigGetDeviceInfo (source)", error != 0 ? error : 13);
                if (!sources.TryGetValue(source.GdiName, out var targets))
                    sources.Add(source.GdiName, targets = []);

                var target = new TargetName
                {
                    Header = new InfoHeader(2, (uint)Marshal.SizeOf<TargetName>(), path.Target.Adapter, path.Target.Id)
                };
                error = ReadTarget(ref target);
                targets.Add(error == 0
                    ? new DisplayTarget(path.Target.Technology, string.IsNullOrWhiteSpace(target.FriendlyName) ? null : target.FriendlyName,
                        (target.Flags & 4) != 0 ? target.EdidProduct : null, target.DevicePath,
                        (target.Flags & 4) != 0 ? target.EdidManufacturer : null)
                    : new DisplayTarget(path.Target.Technology, null, null, null, MetadataUnavailable: true));
            }
            return sources;
        }
        throw new InvalidOperationException("display topology kept changing during enumeration");
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct AdapterId { public uint Low; public int High; }

    [StructLayout(LayoutKind.Sequential)]
    private struct PathSource { public AdapterId Adapter; public uint Id, ModeIndex, StatusFlags; }

    [StructLayout(LayoutKind.Sequential)]
    private struct PathTarget
    {
        public AdapterId Adapter;
        public uint Id, ModeIndex, Technology, Rotation, Scaling, RefreshNumerator, RefreshDenominator, ScanLineOrdering;
        public int Available;
        public uint StatusFlags;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DisplayPath { public PathSource Source; public PathTarget Target; public uint Flags; }

    // DISPLAYCONFIG_MODE_INFO 的 16 字节头和 48 字节联合。此处仅为 API 提供缓冲空间。
    [StructLayout(LayoutKind.Sequential, Size = 64)]
    private struct DisplayMode { public ulong Alignment; }

    [StructLayout(LayoutKind.Sequential)]
    private struct InfoHeader(uint type, uint size, AdapterId adapter, uint id)
    {
        public uint Type = type, Size = size;
        public AdapterId Adapter = adapter;
        public uint Id = id;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct SourceName
    {
        public InfoHeader Header;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string? GdiName;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct TargetName
    {
        public InfoHeader Header;
        public uint Flags, Technology;
        public ushort EdidManufacturer, EdidProduct;
        public uint ConnectorInstance;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string? FriendlyName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string? DevicePath;
    }

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern int GetDisplayConfigBufferSizes(uint flags, out uint pathCount, out uint modeCount);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern int QueryDisplayConfig(uint flags, ref uint pathCount, [Out] DisplayPath[] paths,
        ref uint modeCount, [Out] DisplayMode[] modes, nint topologyId);

    [DllImport("user32.dll", EntryPoint = "DisplayConfigGetDeviceInfo", ExactSpelling = true)]
    private static extern int ReadSource(ref SourceName source);

    [DllImport("user32.dll", EntryPoint = "DisplayConfigGetDeviceInfo", ExactSpelling = true)]
    private static extern int ReadTarget(ref TargetName target);
}
