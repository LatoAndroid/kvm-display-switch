using System.ComponentModel;
using System.Diagnostics;
using KvmDisplaySwitch.Core;

namespace KvmDisplaySwitch.Windows;

internal sealed record UsbDetectionResult(UsbFilter[] WatchDevices, string[] Warnings);

internal static class UsbDetection
{
    private static (ushort VendorId, ushort ProductId, string? Instance) Key(UsbDevice device) =>
        (device.VendorId, device.ProductId, (device.InstanceId ?? device.Locations.FirstOrDefault())?.ToUpperInvariant());

    private static HashSet<(ushort VendorId, ushort ProductId, string? Instance)> Missing(
        UsbDevice[] baseline, UsbDevice[] snapshot)
    {
        var counts = snapshot.GroupBy(Key).ToDictionary(group => group.Key, group => group.Count());
        return baseline.GroupBy(Key).Where(group => group.Count() > counts.GetValueOrDefault(group.Key))
            .Select(group => group.Key).ToHashSet();
    }

    internal static UsbDetectionResult Recommend(UsbDevice[] baseline, UsbDevice[] away, UsbDevice[] returned)
    {
        var missing = Missing(baseline, away);
        missing.ExceptWith(Missing(baseline, returned));
        var moved = baseline.Where(device => missing.Contains(Key(device))).ToArray();
        var candidates = new List<(UsbFilter Filter, int Rank)>();
        var warnings = new List<string>();
        foreach (var device in moved)
        {
            if (device is { VendorId: 0 } or { ProductId: 0 })
                continue;
            var filter = new UsbFilter(device.VendorId, device.ProductId, null, null);
            if (away.Any(other => other.Matches(filter)))
            {
                var scoped = UniquePort(device, baseline, away, returned);
                if (scoped is null)
                {
                    var warning = $"USB {device.UsbIds} has another matching device that stays connected. No unique port could be verified.";
                    if (!warnings.Contains(warning))
                        warnings.Add(warning);
                    continue;
                }
                filter = scoped;
            }
            candidates.Add((filter, device.IsHub switch { false => 0, true => 2, null => 1 }));
        }

        bool hubFallback = moved.All(device => device.IsHub == true);
        var filters = candidates.Where(entry => entry.Rank < 2 || hubFallback)
            .OrderBy(entry => entry.Rank).Select(entry => entry.Filter).Distinct().ToArray();
        if (!Replays(filters, baseline, away, returned))
        {
            if (filters.Length != 0)
                warnings.Add("The USB choices did not pass the switch test.");
            return new([], warnings.ToArray());
        }
        return new(filters, warnings.ToArray());
    }

    internal static UsbFilter? UniquePort(UsbDevice device, UsbDevice[] baseline,
        UsbDevice[]? away = null, UsbDevice[]? returned = null)
    {
        foreach (var location in device.SafeLocations)
        {
            var scoped = new UsbFilter(device.VendorId, device.ProductId, null, location);
            if (baseline.Count(other => other.Matches(scoped)) == 1 && away?.Any(other => other.Matches(scoped)) != true &&
                (returned is null || returned.Count(other => other.Matches(scoped)) == 1))
                return scoped;
        }
        return null;
    }

    internal static bool Replays(UsbFilter[] filters, UsbDevice[] baseline, UsbDevice[] away, UsbDevice[] returned)
    {
        bool Present(UsbDevice[] devices) => devices.Any(device => filters.Any(device.Matches));
        return Present(baseline) && !Present(away) && Present(returned);
    }

    internal static (UsbDevice[] Away, UsbDevice[] Returned)? Capture(UsbDevice[] baseline, int seconds,
        UsbFilter? filter = null, Func<UsbDevice[]>? snapshot = null, Func<TimeSpan>? elapsed = null, Action? pause = null)
    {
        snapshot ??= static () => DeviceInventory.Snapshot(includeMetadata: true);
        var timer = Stopwatch.StartNew();
        elapsed ??= () => timer.Elapsed;
        pause ??= static () => Thread.Sleep(250);
        var timeout = TimeSpan.FromSeconds(seconds);
        var watched = filter is null ? baseline : baseline.Where(device => device.Matches(filter)).ToArray();

        HashSet<(ushort VendorId, ushort ProductId, string? Instance)> previous = [];
        UsbDevice[]? away = null;
        int returnedCount = 0;
        while (elapsed() < timeout)
        {
            UsbDevice[]? current;
            try { current = snapshot(); }
            catch (Win32Exception) { current = null; }
            if (current is not null && elapsed() < timeout)
            {
                var missing = Missing(watched, current);
                bool absent = filter is null ? missing.Count != 0 : !current.Any(device => device.Matches(filter));
                if (away is not null)
                {
                    bool reconnected = filter is null ? !previous.Overlaps(missing) : !absent;
                    returnedCount = reconnected ? returnedCount + 1 : 0;
                    if (returnedCount == 2)
                        return (away, current);
                }
                else
                {
                    if (absent && missing.Count != 0 && missing.SetEquals(previous))
                        away = current;
                    previous = absent ? missing : [];
                }
            }
            pause();
        }
        return null;
    }
}
