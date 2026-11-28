using System.Text.Json;
using System.Text.RegularExpressions;

namespace KvmDisplaySwitch.Core;

public sealed record UsbFilter(ushort VendorId, ushort ProductId, string? Label, string? LocationId);
public sealed record MonitorMatch(string? NameContains = null, string? ManufacturerId = null, long? ProductId = null);
public sealed record CommandConfig(string Executable, string[] Args, long TimeoutMs);
public sealed record MonitorAction(ushort? Input, CommandConfig? Command);
public sealed record MonitorRule(string Id, MonitorMatch? Match, byte VcpCode, MonitorAction? OnAttach,
    MonitorAction? OnDetach, bool SkipIfAlreadyOnTarget, bool AllowBlindWriteWhenReadFails, int WriteCount);
public sealed record LoggingConfig(string? File, int MaxBytes, int MaxBackups);
public sealed record Timing(bool SwitchOnStartupIfConnected = true, long AttachDebounceMs = 150,
    long DetachDebounceMs = 350, long CooldownMs = 1000, long WakeGraceMs = 6000);

public sealed record AppConfig(UsbFilter[] WatchDevices, MonitorRule[] Monitors, Timing Timing, LoggingConfig? Logging)
{
    private const string AbsolutePathPattern = """^(?:/|[A-Za-z]:[\\/]|\\\\[^\\/]+[\\/][^\\/]+(?:[\\/]|$))""";

    public static string DefaultPath => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "kvm-display-switch", "config.json");

    public static AppConfig Load(string path) => Parse(File.ReadAllBytes(path));

    public static AppConfig Parse(ReadOnlyMemory<byte> json)
    {
        if (json.Span.StartsWith(new byte[] { 0xEF, 0xBB, 0xBF }))
            json = json[3..];
        using var document = JsonDocument.Parse(json);
        var root = new ConfigObject(document.RootElement, "$");
        root.Keys("version", "watchDevices", "monitors", "switchOnStartupIfConnected",
            "attachDebounceMs", "detachDebounceMs", "cooldownMs", "wakeGraceMs", "logging");
        _ = root.Integer("version", 1, 1);
        var devices = root.Objects("watchDevices").Select(ReadDevice).ToArray();
        var monitors = root.Objects("monitors").Select(ReadRule).ToArray();
        if (monitors.Select(rule => rule.Id).Distinct(StringComparer.Ordinal).Count() != monitors.Length)
            throw root.Error("monitor ids must be unique");
        var timing = new Timing(
            root.Boolean("switchOnStartupIfConnected", true),
            root.Integer("attachDebounceMs", 0, 10000, 150),
            root.Integer("detachDebounceMs", 0, 10000, 350),
            root.Integer("cooldownMs", 0, 60000, 1000),
            root.Integer("wakeGraceMs", 0, 60000, 6000));
        return new AppConfig(devices, monitors, timing, root.Has("logging") ? ReadLogging(root.Object("logging")) : null);
    }

    private static UsbFilter ReadDevice(ConfigObject json)
    {
        json.Keys("vendorId", "productId", "label", "locationId");
        return new UsbFilter((ushort)json.Integer("vendorId", 1, 65535), (ushort)json.Integer("productId", 1, 65535),
            json.OptionalString("label"), json.OptionalString("locationId"));
    }

    private static MonitorRule ReadRule(ConfigObject json)
    {
        json.Keys("id", "match", "vcpCode", "onAttach", "onDetach",
            "skipIfAlreadyOnTarget", "allowBlindWriteWhenReadFails", "writeCount");
        var id = json.String("id");
        if (id.Length == 0)
            throw json.Error("id must be non-empty");
        var attach = json.Has("onAttach") ? ReadAction(json.Object("onAttach")) : null;
        var detach = json.Has("onDetach") ? ReadAction(json.Object("onDetach")) : null;
        if (attach is null && detach is null)
            throw json.Error("expected onAttach or onDetach");
        return new MonitorRule(id, json.Has("match") ? ReadMatch(json.Object("match")) : null,
            (byte)json.Integer("vcpCode", 0, 255, 96), attach, detach,
            json.Boolean("skipIfAlreadyOnTarget", true), json.Boolean("allowBlindWriteWhenReadFails", true),
            (int)json.Integer("writeCount", 1, 3, 1));
    }

    private static MonitorMatch ReadMatch(ConfigObject json)
    {
        json.Keys("nameContains", "manufacturerId", "productId");
        return new MonitorMatch(json.OptionalString("nameContains"), json.OptionalString("manufacturerId"),
            json.Has("productId") ? json.Integer("productId") : null);
    }

    private static MonitorAction ReadAction(ConfigObject json)
    {
        json.Keys("input", "command");
        ushort? input = json.Has("input") ? (ushort)json.Integer("input", 0, 65535) : null;
        var command = json.Has("command") ? ReadCommand(json.Object("command")) : null;
        if (input is null && command is null)
            throw json.Error("expected input or command");
        return new MonitorAction(input, command);
    }

    private static CommandConfig ReadCommand(ConfigObject json)
    {
        json.Keys("executable", "args", "timeoutMs");
        var executable = json.String("executable");
        if (!Regex.IsMatch(executable, AbsolutePathPattern, RegexOptions.CultureInvariant))
            throw json.Error("executable must be an absolute path");
        var args = json.Has("args")
            ? json.Array("args").Select((item, index) => item.ValueKind == JsonValueKind.String
                ? item.GetString()! : throw json.Error($"args[{index}] must be a string")).ToArray()
            : System.Array.Empty<string>();
        return new CommandConfig(executable, args, json.Integer("timeoutMs", fallback: 5000));
    }

    private static LoggingConfig ReadLogging(ConfigObject json)
    {
        json.Keys("file", "maxBytes", "maxBackups");
        return new LoggingConfig(json.OptionalString("file"), (int)json.Integer("maxBytes", 65536, 104857600, 2097152),
            (int)json.Integer("maxBackups", 0, 10, 3));
    }

    private sealed class ConfigObject
    {
        private readonly JsonElement value;
        private readonly string path;

        internal ConfigObject(JsonElement value, string path)
        {
            this.path = path;
            if (value.ValueKind != JsonValueKind.Object)
                throw Error("expected an object");
            this.value = value;
        }

        internal FormatException Error(string message) => new($"{path}: {message}");
        internal bool Has(string key) => value.TryGetProperty(key, out _);
        private JsonElement Read(string key) => value.TryGetProperty(key, out var element) ? element : default;

        internal void Keys(params string[] allowed)
        {
            var seen = new HashSet<string>(StringComparer.Ordinal);
            foreach (var property in value.EnumerateObject())
            {
                if (!allowed.Contains(property.Name, StringComparer.Ordinal))
                    throw Error($"unknown key '{property.Name}'");
                if (!seen.Add(property.Name))
                    throw Error($"duplicate key '{property.Name}'");
            }
        }

        internal ConfigObject Object(string key) => new(Read(key), $"{path}.{key}");

        internal JsonElement.ArrayEnumerator Array(string key)
        {
            var item = Read(key);
            if (item.ValueKind != JsonValueKind.Array)
                throw Error($"{key} must be an array");
            return item.EnumerateArray();
        }

        internal ConfigObject[] Objects(string key)
        {
            var items = Array(key).Select((item, index) => new ConfigObject(item, $"{path}.{key}[{index}]")).ToArray();
            return items.Length != 0 ? items : throw Error($"{key} must be non-empty");
        }

        internal string String(string key)
        {
            var item = Read(key);
            return item.ValueKind == JsonValueKind.String ? item.GetString()! : throw Error($"{key} must be a string");
        }

        internal string? OptionalString(string key) => Has(key) ? String(key) : null;

        internal bool Boolean(string key, bool fallback) => Read(key).ValueKind switch
        {
            JsonValueKind.True => true,
            JsonValueKind.False => false,
            JsonValueKind.Undefined => fallback,
            _ => throw Error($"{key} must be a boolean")
        };

        internal long Integer(string key, long min = long.MinValue, long max = long.MaxValue, long? fallback = null)
        {
            var item = Read(key);
            if (item.ValueKind == JsonValueKind.Undefined && fallback is long defaultValue)
                return defaultValue;
            // JsonDocument 已验证数字语法，剩余的非整数字面量包含小数点或指数。
            if (item.ValueKind == JsonValueKind.Number && item.GetRawText().AsSpan().IndexOfAny('.', 'e', 'E') < 0 &&
                item.TryGetInt64(out var integer) && integer >= min && integer <= max)
                return integer;
            throw Error($"{key} must be an integer in {min}..{max}");
        }
    }
}
