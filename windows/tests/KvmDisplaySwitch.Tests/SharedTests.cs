using System.Text.Json;
using KvmDisplaySwitch.Core;
using Xunit;

namespace KvmDisplaySwitch.Tests;

public sealed class SharedTests
{
    private static readonly string Fixtures = Path.Combine(AppContext.BaseDirectory, "fixtures");
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);

    private sealed record CapabilitiesCase(string Name, string Text, string Status, ushort[] Inputs);

    public static IEnumerable<object[]> CapabilitiesCases() =>
        (JsonSerializer.Deserialize<CapabilitiesCase[]>(File.ReadAllText(Path.Combine(Fixtures, "capabilities-cases.json")), Json)
         ?? throw new InvalidOperationException("no capabilities fixtures"))
            .Select(item => new object[] { item.Name, item.Text, item.Status, item.Inputs });

    [Theory]
    [MemberData(nameof(CapabilitiesCases))]
    public void CapabilitiesFixture(string name, string text, string status, ushort[] inputs)
    {
        var result = CapabilitiesResult.Parse(text);
        Assert.Equal((name, status), (name, result.Status));
        Assert.Equal(inputs, result.Inputs);
        Assert.Equal(status == "malformed", result.Error is not null);
    }

    public static IEnumerable<object[]> ConfigFiles() =>
        Directory.EnumerateFiles(Path.Combine(Fixtures, "configs"), "*.json")
            .Order(StringComparer.Ordinal).Select(path => new object[] { Path.GetFileName(path) });

    [Theory]
    [MemberData(nameof(ConfigFiles))]
    public void ConfigFixture(string filename)
    {
        string path = Path.Combine(Fixtures, "configs", filename);
        if (!filename.StartsWith("valid-", StringComparison.Ordinal))
        {
            Assert.Throws<FormatException>(() => AppConfig.Load(path));
            return;
        }

        var config = AppConfig.Load(path);
        Assert.NotEmpty(config.WatchDevices);
        var rule = config.Monitors[0];
        if (filename == "valid-minimal.json")
        {
            Assert.Equal((byte)96, rule.VcpCode);
            Assert.True(rule.SkipIfAlreadyOnTarget);
            Assert.True(rule.AllowBlindWriteWhenReadFails);
            Assert.Equal(1, rule.WriteCount);
            Assert.Equal(6000L, config.Timing.WakeGraceMs);
        }
    }

    public static IEnumerable<object[]> ConfigSyntaxCases() =>
        (JsonSerializer.Deserialize<ConfigSyntaxCase[]>(
            File.ReadAllText(Path.Combine(Fixtures, "config-syntax-cases.json")), Json)
         ?? throw new InvalidOperationException("no config syntax fixtures"))
            .Select(item => new object[] { item.Name, item.Json, item.Valid });

    [Theory]
    [MemberData(nameof(ConfigSyntaxCases))]
    public void ConfigSyntax(string name, string text, bool valid)
    {
        string path = Path.GetTempFileName();
        try
        {
            File.WriteAllText(path, text);
            var error = Record.Exception(() => { _ = AppConfig.Load(path); });
            Assert.True(valid ? error is null : error is JsonException or FormatException,
                $"Unexpected config result for {name}: {error}");
        }
        finally { File.Delete(path); }
    }

    public sealed record ConfigSyntaxCase(string Name, string Json, bool Valid);

    private static MachineCase[] ReadCases() =>
        JsonSerializer.Deserialize<MachineCase[]>(File.ReadAllText(Path.Combine(Fixtures, "state-machine-cases.json")), Json)
        ?? throw new InvalidOperationException("no state machine fixtures");

    public static IEnumerable<object[]> StateCases() => ReadCases().Select(item => new object[] { item.Name });

    [Theory]
    [MemberData(nameof(StateCases))]
    public void StateFixture(string name)
    {
        var item = ReadCases().Single(candidate => candidate.Name == name);
        var state = new SwitchStateMachine(item.Timing);
        SwitchIntent? lastDispatch = null;
        foreach (var step in item.Events)
        {
            SwitchIntent? dispatch = null;
            switch (step.Event)
            {
                case "snapshot": state.Snapshot(step.Count, step.At); break;
                case "usbChanged": state.UsbChanged(); break;
                case "start":
                    Assert.Equal(step.Value ?? true, state.Execution.Begin(lastDispatch!.Generation));
                    break;
                case "power": state.SetGuard(step.At, sleeping: step.Value!.Value); break;
                case "session": state.SetGuard(step.At, sessionActive: step.Value!.Value); break;
                case "tick":
                    dispatch = state.Advance(step.At);
                    lastDispatch = dispatch ?? lastDispatch;
                    break;
                case "complete":
                    state.Complete(new ExecutionResult(lastDispatch!.Generation, step.Success!.Value), step.At);
                    break;
                default: throw new InvalidOperationException($"unknown fixture event {step.Event}");
            }
            var actual = new Expectation(state.StablePresence, state.PendingIntent?.Present, dispatch?.Present, state.LastExecution?.Success);
            Assert.True(step.Expect == actual, $"{name} at {step.At} ms after {step.Event}: expected {step.Expect}, got {actual}");
        }
    }

    public sealed record MachineCase(string Name, Timing Timing, EventStep[] Events);
    public sealed record EventStep(long At, string Event, int? Count, bool? Value, bool? Success, Expectation Expect);
    public sealed record Expectation(bool? Stable, bool? Pending, bool? Dispatch, bool? Result);
}
