using System.ComponentModel;
using System.Text;
using System.Text.Json;
using KvmDisplaySwitch.Core;
using KvmDisplaySwitch.Windows;
using Xunit;

namespace KvmDisplaySwitch.Tests;

public sealed class WindowsTests
{
    private sealed record DeviceFixture(ushort VendorId, ushort ProductId, string? LocationId, bool? IsHub)
    {
        internal UsbDevice Device() => new(VendorId, ProductId, LocationId is { } location ? [location] : [], IsHub: IsHub);
        internal UsbFilter Filter() => new(VendorId, ProductId, null, LocationId);
    }

    private sealed record UsbCase(string Name, DeviceFixture[] Baseline, DeviceFixture[] Away, DeviceFixture[] Returned,
        DeviceFixture[] WatchDevices, bool Warns);

    private static UsbCase[] UsbCases() =>
        JsonSerializer.Deserialize<UsbCase[]>(File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "fixtures", "usb-diff-cases.json")),
            new JsonSerializerOptions(JsonSerializerDefaults.Web)) ?? throw new InvalidOperationException("no USB diff fixtures");

    public static IEnumerable<object[]> UsbCaseNames() => UsbCases().Select(item => new object[] { item.Name });

    [Theory]
    [MemberData(nameof(UsbCaseNames))]
    public void UsbDiffFixture(string name)
    {
        var item = UsbCases().Single(candidate => candidate.Name == name);
        var baseline = item.Baseline.Select(device => device.Device()).ToArray();
        var away = item.Away.Select(device => device.Device()).ToArray();
        var returned = item.Returned.Select(device => device.Device()).ToArray();
        var result = UsbDetection.Recommend(baseline, away, returned);
        Assert.Equal(item.WatchDevices.Select(device => device.Filter()).ToArray(), result.WatchDevices);
        Assert.Equal(item.Warns, result.Warnings.Length != 0);
        Assert.Equal(result.WatchDevices.Length != 0, UsbDetection.Replays(result.WatchDevices, baseline, away, returned));
    }

    [Fact]
    public void PnpInstancePathsCannotBecomeLocationFilters()
    {
        const string pnp = @"USB\VID_1234&PID_0001\SYNTHETIC";
        const string safe = "PCIROOT(0)#PCI(1400)#USBROOT(0)#USB(3)";
        var device = new UsbDevice(0x1234, 1, [pnp, safe], InstanceId: pnp);
        Assert.Equal(safe, Assert.Single(device.SafeLocations));

        var moved = device with { Locations = [pnp] };
        var stationary = device with { InstanceId = "STATIONARY", Locations = [safe] };
        var result = UsbDetection.Recommend([moved, stationary], [stationary], [moved, stationary]);
        Assert.Empty(result.WatchDevices);
        Assert.Single(result.Warnings);
    }

    [Fact]
    public void UsbCaptureRequiresStableSamplesAndIgnoresScanErrors()
    {
        var moved = new UsbDevice(1, 1, []);
        var stationary = new UsbDevice(1, 2, []);
        UsbDevice[] baseline = [moved, stationary], away = [stationary];
        var samples = new Queue<UsbDevice[]?>([away, baseline, away, null, away, baseline, away, baseline, baseline]);
        var time = TimeSpan.Zero;
        var cycle = UsbDetection.Capture(baseline, 5,
            snapshot: () => samples.Dequeue() ?? throw new Win32Exception(13), elapsed: () => time,
            pause: () => time += TimeSpan.FromMilliseconds(250));
        Assert.Empty(samples);
        Assert.True(cycle.HasValue);
        Assert.Equal(away, cycle.GetValueOrDefault().Away);
        Assert.Equal(baseline, cycle.GetValueOrDefault().Returned);

        time = TimeSpan.Zero;
        int scans = 0;
        var failedScans = UsbDetection.Capture(baseline, 5,
            snapshot: () => ++scans < 4 ? throw new Win32Exception(13) : baseline, elapsed: () => time,
            pause: () => time += TimeSpan.FromMilliseconds(250));
        Assert.Null(failedScans);
    }

    [Fact]
    public void CliRejectsMissingEmptyAndFlagLikeOptionValuesBeforeFileAccess()
    {
        var directory = Directory.CreateTempSubdirectory("kvm-option-tests-");
        var config = Path.Combine(directory.FullName, "uncreated", "config.json");
        string[] init = ["init", "--watch", "1234:1", "--attach", "18", "--config", config];
        (string[] Args, string Option)[] cases =
        [
            // 无效输入确保回归时也不会在工作目录写入误当作路径的参数。
            (["init", "--watch", "1234:1", "--attach", "65536"], "--config"),
            (["validate-config"], "--config"),
            (["init", "--attach", "18", "--config", config], "--watch"),
            (["init", "--watch", "1234:1", "--config", config], "--attach"),
            (init, "--detach"), (init, "--display"), (init, "--write-count"),
            (["detect-usb"], "--timeout"), (["logs", "--config", config], "--lines")
        ];
        string[][] values = [[], [""], ["--json"], ["--force"], ["-h"]];
        var originalError = Console.Error;
        using var error = new StringWriter();
        try
        {
            Console.SetError(error);
            foreach (var (args, option) in cases)
            {
                foreach (var value in values)
                {
                    error.GetStringBuilder().Clear();
                    Assert.Equal(1, Cli.Run([.. args, option, .. value]));
                    Assert.Contains($"{option} requires a value", error.ToString());
                }
            }

            error.GetStringBuilder().Clear();
            Assert.Equal(1, Cli.Run(["init", "--watch", "1234:1", "--attach", "18",
                "--display", "--config", config, "Fixture display"]));
            Assert.Contains("--display requires a value", error.ToString());
            Assert.Empty(directory.EnumerateFileSystemInfos());
        }
        finally
        {
            Console.SetError(originalError);
            directory.Delete(recursive: true);
        }
    }

    [Fact]
    public void FlagInitValidatesBeforeReplacingAndPreservesBackupBytes()
    {
        var directory = Directory.CreateTempSubdirectory("kvm-setup-test-");
        try
        {
            var path = Path.Combine(directory.FullName, "config file.json");
            string[] args = ["init", "--watch", "0x1234:1@PCIROOT(0)#USB(3)", "--watch", "4660:2",
                "--display", "Fixture display", "--write-count", "3", "--config", path];
            Assert.Equal(0, Cli.Run([.. args, "--attach", "18", "--detach", "none"]));
            var saved = AppConfig.Load(path);
            Assert.Collection(saved.WatchDevices,
                device => Assert.Equal("PCIROOT(0)#USB(3)", device.LocationId),
                device => Assert.Equal((ushort)2, device.ProductId));
            var rule = Assert.Single(saved.Monitors);
            Assert.Equal("Fixture display", rule.Match?.NameContains);
            Assert.Equal((ushort)18, rule.OnAttach?.Input);
            Assert.Null(rule.OnDetach);
            Assert.Equal(3, rule.WriteCount);

            byte[] original = File.ReadAllBytes(path);
            Assert.Equal(1, Cli.Run([.. args, "--attach", "15"]));
            Assert.Equal(1, Cli.Run([.. args, "--attach", "65536", "--force"]));
            Assert.False(File.Exists(path + ".bak"));
            Assert.Equal(original, File.ReadAllBytes(path));

            Assert.Equal(0, Cli.Run([.. args, "--attach", "15", "--detach", "18", "--force"]));
            Assert.Equal(original, File.ReadAllBytes(path + ".bak"));
            var updated = Assert.Single(AppConfig.Load(path).Monitors);
            Assert.Equal((ushort)15, updated.OnAttach?.Input);
            Assert.Equal((ushort)18, updated.OnDetach?.Input);
        }
        finally { directory.Delete(recursive: true); }
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void FailedBackupOrReplacementLeavesTheOriginalConfigInPlace(bool blockBackup)
    {
        var directory = Directory.CreateTempSubdirectory("kvm-setup-test-");
        try
        {
            var path = Path.Combine(directory.FullName, "config.json");
            var backup = path + ".bak";
            string[] args = ["init", "--watch", "1234:1", "--config", path, "--attach"];
            Assert.Equal(0, Cli.Run([.. args, "18"]));
            var original = File.ReadAllBytes(path);
            byte[] previousBackup = "previous backup\r\n"u8.ToArray();
            if (blockBackup)
                File.WriteAllBytes(backup, previousBackup);

            // 允许读取原件和备份，拒绝移动它们需要的删除权限。
            using (File.Open(blockBackup ? backup : path, FileMode.Open, FileAccess.Read, FileShare.Read))
                Assert.Equal(1, Cli.Run([.. args, "15", "--force"]));
            Assert.Equal(original, File.ReadAllBytes(path));
            Assert.Equal(blockBackup ? previousBackup : original, File.ReadAllBytes(backup));
            Assert.Empty(directory.EnumerateFiles("*.tmp"));
        }
        finally { directory.Delete(recursive: true); }
    }

    [Fact]
    public void ConfigNamedDotConfigWriteLockCreatesAndReplacesWithBackup()
    {
        var directory = Directory.CreateTempSubdirectory("kvm-lock-name-test-");
        try
        {
            var path = Path.Combine(directory.FullName, ".config-write.lock");
            var backup = path + ".bak";
            string[] args = ["init", "--watch", "1234:1", "--config", path, "--attach"];
            Assert.Equal(0, Cli.Run([.. args, "18"]));
            Assert.Equal(new[] { ".config-write.lock" },
                directory.EnumerateFileSystemInfos().Select(item => item.Name).Order().ToArray());
            byte[] original = File.ReadAllBytes(path);
            Assert.Equal(1, Cli.Run([.. args, "15"]));
            Assert.Equal(original, File.ReadAllBytes(path));
            Assert.False(File.Exists(backup));

            Assert.Equal(0, Cli.Run([.. args, "15", "--force"]));
            Assert.Equal(original, File.ReadAllBytes(backup));
            Assert.Equal((ushort)15, Assert.Single(AppConfig.Load(path).Monitors).OnAttach?.Input);
            Assert.Equal(new[] { ".config-write.lock", ".config-write.lock.bak" },
                directory.EnumerateFileSystemInfos().Select(item => item.Name).Order().ToArray());
        }
        finally { directory.Delete(recursive: true); }
    }

    [Fact]
    public void LogsReadTheDaemonFileForADriveRelativePath()
    {
        var directory = Directory.CreateTempSubdirectory("kvm-logs-test-");
        try
        {
            var path = Path.Combine(directory.FullName, "config.json");
            string driveRelative = Path.GetPathRoot(path)!.TrimEnd('\\') + "daemon.log";
            var expected = Path.Combine(directory.FullName, "daemon.log");
            File.WriteAllBytes(path, CliJson.Encode(new
            {
                version = 1,
                watchDevices = new[] { new { vendorId = 1234, productId = 1 } },
                monitors = new[] { new { id = "main", onAttach = new { input = 18 } } },
                logging = new { file = driveRelative }
            }));
            var settings = AppConfig.Load(path).Logging;
            Assert.Equal(expected, RotatingLogger.ResolveLogPath(settings, path));
            var logger = new RotatingLogger(settings, path, TextWriter.Null);
            string longLine = new('x', 8200);
            File.WriteAllText(expected, $"discard\r\n{longLine}\r\n");
            logger.Write("fixture log entry");
            using var output = new MemoryStream();
            Cli.WriteLogTail(path, 2, output);
            string lines = Encoding.UTF8.GetString(output.ToArray());
            Assert.StartsWith(longLine + "\r\n", lines);
            Assert.EndsWith("fixture log entry\n", lines);
            Assert.Equal(2, lines.Count(character => character == '\n'));
        }
        finally { directory.Delete(recursive: true); }
    }

    [Fact]
    public void SetupPrechecksDisplaySelectorsAcrossAllExternalTargets()
    {
        var first = new PhysicalDisplay(0, new DisplayMetadata("Fixture", "ABC", 101, "1"));
        var twin = new PhysicalDisplay(null, first.Metadata with { Serial = "2" });
        var other = new PhysicalDisplay(1, first.Metadata with { ProductId = 102 });
        Assert.All(Cli.UniqueSetupMatches([first, twin]), match => Assert.Null(match));
        Assert.Collection(Cli.UniqueSetupMatches([first, twin, other]),
            match => Assert.Null(match), match => Assert.Null(match),
            match => Assert.Equal<long?>(102, match?.ProductId));

        var longer = new PhysicalDisplay(1, first.Metadata with { Name = "fixture Plus", ManufacturerId = "abc" });
        Assert.Collection(Cli.UniqueSetupMatches([first, longer]),
            match => Assert.Null(match), match => Assert.Equal("fixture Plus", match?.NameContains));
        var unreadable = new PhysicalDisplay(null, new DisplayMetadata(null, null, null, null, Unavailable: true));
        Assert.All(Cli.UniqueSetupMatches([first, unreadable]), match => Assert.Null(match));
    }

    private static DisplayTarget External(string name, ushort product = 101) => new(10, name, product, null, 0x4304);

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public void MatchingCloneMakesMappedTargetAmbiguous(int handle)
    {
        var mapped = Ddc.CandidatesForSource([External("Main")], () => handle).Single();
        DisplayTarget[] clones = [External("Mirror"), External("Other", 102)];
        var unmapped = Ddc.CandidatesForSource(clones, () => throw new InvalidOperationException("cannot open a clone source"))
            .ToArray();
        Assert.Collection(unmapped, candidate => Assert.False(candidate.IsMapped), candidate => Assert.False(candidate.IsMapped));
        PhysicalDisplay[] candidates = [mapped, .. unmapped];

        var error = Assert.Throws<InvalidOperationException>(() =>
            Ddc.Select(candidates, new MonitorMatch(ManufacturerId: "ABC", ProductId: 101)));
        Assert.Contains("ambiguous", error.Message);
        Assert.Same(mapped, Ddc.Select(candidates, new MonitorMatch(NameContains: "main")));
        Assert.Contains("no unique DDC/CI handle", Assert.Throws<InvalidOperationException>(() =>
            Ddc.Select(candidates, new MonitorMatch(NameContains: "mirror"))).Message);
    }

    [Fact]
    public void TargetWithNoUniquePhysicalHandleStillParticipatesInSelection()
    {
        var mapped = Ddc.CandidatesForSource([External("Main")], () => 1).Single();
        // 没有句柄或有多个物理句柄时，来源都不会返回唯一句柄。
        var unmapped = Ddc.CandidatesForSource([External("Dock")], () => null).Single();
        PhysicalDisplay[] candidates = [mapped, unmapped];

        Assert.Contains("ambiguous", Assert.Throws<InvalidOperationException>(() =>
            Ddc.Select(candidates, new MonitorMatch(ProductId: 101))).Message);
        Assert.Contains("ambiguous", Assert.Throws<InvalidOperationException>(() => Ddc.Select(candidates, null)).Message);
        Assert.Contains("no unique DDC/CI handle", Assert.Throws<InvalidOperationException>(() =>
            Ddc.Select(candidates, new MonitorMatch(NameContains: "Dock"))).Message);
        Assert.Same(unmapped, Ddc.Select(candidates, new MonitorMatch(NameContains: "Dock"), requireMapped: false));
    }

    [Fact]
    public void UnreadableExternalTargetMetadataMakesFilteredSelectorAmbiguous()
    {
        var mapped = Ddc.CandidatesForSource([External("Main")], () => 1).Single();
        var unreadableClone = Ddc.CandidatesForSource(
            [External("Other", 202), new DisplayTarget(10, null, null, null, MetadataUnavailable: true)],
            () => throw new InvalidOperationException("cannot open a clone source")).ToArray();
        PhysicalDisplay[] candidates = [mapped, .. unreadableClone];

        var error = Assert.Throws<InvalidOperationException>(() =>
            Ddc.Select(candidates, new MonitorMatch(NameContains: "Main")));
        Assert.Contains("ambiguous", error.Message);
    }

    [Fact]
    public async Task ReconnectBetweenMutexChecksPreventsStaleDetach()
    {
        var state = new SwitchStateMachine(new Timing(SwitchOnStartupIfConnected: false, DetachDebounceMs: 0));
        state.Snapshot(1, 0);
        state.Snapshot(0, 1);
        var detach = Assert.IsType<SwitchIntent>(state.Advance(1));
        using var mutex = new Mutex(true);
        using var checkedBeforeLock = new ManualResetEventSlim();
        using var proceed = new ManualResetEventSlim();
        var worker = Task.Factory.StartNew(() => Record.Exception(() =>
        {
            Ddc.WithMutex(mutex, () =>
            {
                if (!state.Execution.IsCurrent(detach.Generation))
                    throw new OperationCanceledException();
                checkedBeforeLock.Set();
                if (!proceed.Wait(TimeSpan.FromSeconds(3), TestContext.Current.CancellationToken))
                    throw new TimeoutException("test did not release mutex");
            }, () => true);
        }), TestContext.Current.CancellationToken, TaskCreationOptions.LongRunning, TaskScheduler.Default);

        bool checkedInTime = checkedBeforeLock.Wait(TimeSpan.FromSeconds(3), TestContext.Current.CancellationToken);
        state.UsbChanged();
        mutex.ReleaseMutex();
        proceed.Set();
        var error = await worker.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.True(checkedInTime);
        Assert.IsType<OperationCanceledException>(error);
        Assert.False(state.Execution.Begin(detach.Generation));
    }

    [Theory]
    [InlineData(1702)]
    [InlineData(21)]
    [InlineData(1722)]
    public void TransientLogonErrorRetriesAndRecovers(int error)
    {
        var registration = new SessionNotificationRegistration();
        Assert.Equal(SessionRegistrationStatus.Retry, registration.Attempt(() => error));
        Assert.Equal(SessionRegistrationStatus.Registered, registration.Attempt(() => null));
        Assert.Equal(2, registration.Attempts);
        Assert.Equal(SessionRegistrationStatus.Registered, registration.Attempt(() => throw new InvalidOperationException()));
    }

    [Fact]
    public void PersistentTransientLogonErrorStopsAfterBoundedAttempts()
    {
        var registration = new SessionNotificationRegistration();
        for (int attempt = 1; attempt < SessionNotificationRegistration.MaxAttempts; attempt++)
            Assert.Equal(SessionRegistrationStatus.Retry, registration.Attempt(() => 1702));
        Assert.Equal(SessionRegistrationStatus.Exhausted, registration.Attempt(() => 1702));
        Assert.Equal(SessionRegistrationStatus.Exhausted, registration.Attempt(() => throw new InvalidOperationException()));
        Assert.Equal(SessionNotificationRegistration.MaxAttempts, registration.Attempts);
    }

    [Fact]
    public void PermanentRegistrationErrorRemainsFatal()
    {
        var registration = new SessionNotificationRegistration();
        Assert.Equal(5, Assert.Throws<Win32Exception>(() => registration.Attempt(() => 5)).NativeErrorCode);
    }
}
