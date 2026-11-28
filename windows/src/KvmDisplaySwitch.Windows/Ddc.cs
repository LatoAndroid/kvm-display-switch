using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using KvmDisplaySwitch.Core;

namespace KvmDisplaySwitch.Windows;

internal sealed record PhysicalDisplay(nint? PhysicalHandle, DisplayMetadata Metadata)
{
    internal bool IsMapped => PhysicalHandle.HasValue;
    internal nint Handle => PhysicalHandle ?? throw new InvalidOperationException("display has no DDC/CI handle");

    internal bool Matches(MonitorMatch? selector)
    {
        var meta = Metadata;
        return (selector?.NameContains is not { } name || meta.Name?.Contains(name, StringComparison.OrdinalIgnoreCase) == true) &&
            (selector?.ManufacturerId is not { } manufacturer || string.Equals(meta.ManufacturerId, manufacturer, StringComparison.OrdinalIgnoreCase)) &&
            (selector?.ProductId is not { } product || meta.ProductId == product);
    }
}

internal static class Ddc
{
    internal const byte InputCode = 0x60;
    private const string MutexName = @"Local\kvm-display-switch-ddc";

    internal static T Locked<T>(Func<bool> current, Func<T> work)
    {
        using var mutex = new Mutex(false, MutexName);
        return WithMutex(mutex, () => RequireCurrent(current), work);
    }

    internal static T WithMutex<T>(Mutex mutex, Action requireCurrent, Func<T> work)
    {
        while (true)
        {
            requireCurrent();
            try
            {
                if (mutex.WaitOne(50))
                    break;
            }
            catch (AbandonedMutexException) { break; }
        }
        try
        {
            requireCurrent();
            return work();
        }
        finally { mutex.ReleaseMutex(); }
    }

    internal static void RequireCurrent(Func<bool> current)
    {
        if (!current())
            throw new OperationCanceledException("switch intent expired");
        if (!ConsoleSession.IsActive())
            throw new InvalidOperationException("DDC/CI requires the active console session");
    }

    internal static T WithDisplays<T>(Func<IReadOnlyList<PhysicalDisplay>, T> work)
    {
        var targets = DisplayTopology.ActiveTargets();
        var logicalMonitors = new List<nint>();
        if (!EnumDisplayMonitors(0, 0, (monitor, _, _, _) => { logicalMonitors.Add(monitor); return true; }, 0))
            throw DeviceInventory.NativeError("EnumDisplayMonitors");
        var sources = new Dictionary<string, nint>(StringComparer.OrdinalIgnoreCase);
        foreach (var monitor in logicalMonitors)
        {
            var info = new MonitorInfo { Size = (uint)Marshal.SizeOf<MonitorInfo>() };
            if (!GetMonitorInfoW(monitor, ref info))
                throw DeviceInventory.NativeError("GetMonitorInfoW");
            if (info.DeviceName is { } name && !sources.TryAdd(name, monitor))
                sources[name] = 0;
        }

        var acquired = new List<nint>();
        try
        {
            var displays = new List<PhysicalDisplay>();
            foreach (var (source, attached) in targets)
                displays.AddRange(CandidatesForSource(attached, () => OpenUniqueHandle(sources.GetValueOrDefault(source), acquired)));
            return work(displays);
        }
        finally
        {
            foreach (var handle in acquired)
                _ = DestroyPhysicalMonitor(handle);
        }
    }

    private static nint? OpenUniqueHandle(nint monitor, List<nint> acquired)
    {
        if (monitor == 0 || !GetNumberOfPhysicalMonitorsFromHMONITOR(monitor, out uint count) || count != 1)
            return null;
        var physical = new PhysicalMonitor[1];
        if (!GetPhysicalMonitorsFromHMONITOR(monitor, count, physical))
            return null;

        // DXVA2 成功返回的物理句柄可以为零，读取、写入后也要正常释放。
        var handle = physical[0].Handle;
        acquired.Add(handle);
        return handle;
    }

    internal static IEnumerable<PhysicalDisplay> CandidatesForSource(IReadOnlyList<DisplayTarget> targets, Func<nint?> openUniqueHandle)
    {
        // 镜像仍保留全部外接目标的元数据。只有唯一目标才能尝试打开物理句柄。
        nint? handle = targets.Count == 1 && targets[0].IsExternal ? openUniqueHandle() : null;
        return targets.Where(target => target.IsExternal).Select(target => new PhysicalDisplay(handle, target.ReadMetadata()));
    }

    internal static bool HasUnreadableMetadata(IReadOnlyList<PhysicalDisplay> displays, MonitorMatch? selector) =>
        (selector?.NameContains is not null || selector?.ManufacturerId is not null || selector?.ProductId is not null) &&
        displays.Any(display => display.Metadata.Unavailable);

    internal static PhysicalDisplay Select(IReadOnlyList<PhysicalDisplay> displays, MonitorMatch? selector, bool requireMapped = true)
    {
        var matches = displays.Where(display => display.Matches(selector)).ToArray();
        if (matches.Length > 1)
            throw new InvalidOperationException("display selector is ambiguous");
        if (HasUnreadableMetadata(displays, selector))
            throw new InvalidOperationException(matches.Length == 1
                ? "display selector is ambiguous because another external display has unreadable metadata"
                : "no external display matches the selector (one or more external displays have unreadable metadata)");
        if (matches.Length == 0)
            throw new InvalidOperationException("no external display matches the selector");
        return !requireMapped || matches[0].IsMapped ? matches[0]
            : throw new InvalidOperationException("matching display has no unique DDC/CI handle (check display mirroring)");
    }

    internal static uint Get(PhysicalDisplay display, byte code, Func<bool> current)
    {
        RequireCurrent(current);
        if (!GetVCPFeatureAndVCPFeatureReply(display.Handle, code, 0, out uint value, out _))
            throw DeviceInventory.NativeError($"GetVCPFeatureAndVCPFeatureReply (0x{code:X2})");
        return value;
    }

    internal static void Set(PhysicalDisplay display, byte code, ushort value, int count, Func<bool> current,
        Func<bool>? begin = null)
    {
        for (int write = 0; write < count; write++)
        {
            Win32Exception? failure = null;
            for (int attempt = 0; attempt < 3; attempt++)
            {
                RequireCurrent(current);
                if (begin?.Invoke() == false)
                    throw new OperationCanceledException("switch intent expired");
                if (SetVCPFeature(display.Handle, code, value))
                {
                    failure = null;
                    break;
                }
                failure = DeviceInventory.NativeError($"SetVCPFeature (0x{code:X2})");
                if (attempt < 2)
                    Thread.Sleep(25);
            }
            if (failure is not null)
                throw failure;
            if (write + 1 < count)
                Thread.Sleep(50);
        }
    }

    internal static string Capabilities(PhysicalDisplay display, Func<bool> current)
    {
        RequireCurrent(current);
        if (!GetCapabilitiesStringLength(display.Handle, out uint length))
            throw DeviceInventory.NativeError("GetCapabilitiesStringLength");
        if (length is 0 or > 65536)
            throw new InvalidOperationException("DDC/CI capabilities exceed byte limit");
        var buffer = new byte[length];
        RequireCurrent(current);
        if (!CapabilitiesRequestAndCapabilitiesReply(display.Handle, buffer, length))
            throw DeviceInventory.NativeError("CapabilitiesRequestAndCapabilitiesReply");
        int end = Array.IndexOf(buffer, (byte)0);
        return end >= 0 ? Encoding.ASCII.GetString(buffer, 0, end) : throw new InvalidOperationException("unterminated DDC/CI capabilities");
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Rect { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct MonitorInfo
    {
        public uint Size;
        public Rect Monitor, Work;
        public uint Flags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string? DeviceName;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct PhysicalMonitor
    {
        public nint Handle;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string? Description;
    }

    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    private delegate bool MonitorCallback(nint monitor, nint dc, nint rect, nint data);

    [DllImport("user32.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool EnumDisplayMonitors(nint dc, nint clip, MonitorCallback callback, nint data);

    [DllImport("user32.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool GetMonitorInfoW(nint monitor, ref MonitorInfo info);

    [DllImport("dxva2.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool GetNumberOfPhysicalMonitorsFromHMONITOR(nint monitor, out uint count);

    [DllImport("dxva2.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool GetPhysicalMonitorsFromHMONITOR(nint monitor, uint count, [Out] PhysicalMonitor[] physical);

    [DllImport("dxva2.dll", ExactSpelling = true)]
    private static extern bool DestroyPhysicalMonitor(nint monitor);

    [DllImport("dxva2.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool GetVCPFeatureAndVCPFeatureReply(nint monitor, byte code, nint codeType,
        out uint current, out uint maximum);

    [DllImport("dxva2.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool SetVCPFeature(nint monitor, byte code, uint value);

    [DllImport("dxva2.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool GetCapabilitiesStringLength(nint monitor, out uint length);

    [DllImport("dxva2.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool CapabilitiesRequestAndCapabilitiesReply(nint monitor, [Out] byte[] capabilities, uint length);
}

internal static class ConsoleSession
{
    private static readonly uint SessionId = ReadId();

    internal static bool IsActive() => WTSGetActiveConsoleSessionId() == SessionId;

    internal static bool? ReadUnlocked()
    {
        const int sessionInfoEx = 25;
        if (!WTSQuerySessionInformationW(0, SessionId, sessionInfoEx, out var buffer, out uint bytes))
            return null;
        try
        {
            int offset = (int)Marshal.OffsetOf<SessionInfoEx>(nameof(SessionInfoEx.Data));
            if (bytes < offset + 12 || Marshal.ReadInt32(buffer) != 1 || (uint)Marshal.ReadInt32(buffer, offset) != SessionId)
                return null;
            return Marshal.ReadInt32(buffer, offset + 8) switch { 0 => false, 1 => true, _ => null };
        }
        finally { WTSFreeMemory(buffer); }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SessionInfoEx { public uint Level; public SessionData Data; }

    // 联合体的成员包含 LARGE_INTEGER。这里只读取 LEVEL1 的三个前置字段。
    [StructLayout(LayoutKind.Sequential)]
    private struct SessionData { public uint Id; public int State, Flags; public long Alignment; }

    [DllImport("wtsapi32.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool WTSQuerySessionInformationW(nint server, uint sessionId, int infoClass,
        out nint buffer, out uint bytesReturned);

    [DllImport("wtsapi32.dll", ExactSpelling = true)]
    private static extern void WTSFreeMemory(nint memory);

    private static uint ReadId()
    {
        if (ProcessIdToSessionId((uint)Environment.ProcessId, out uint session))
            return session;
        throw DeviceInventory.NativeError("ProcessIdToSessionId");
    }

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern uint WTSGetActiveConsoleSessionId();

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool ProcessIdToSessionId(uint processId, out uint sessionId);
}
