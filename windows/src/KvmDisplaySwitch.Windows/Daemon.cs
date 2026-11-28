using System.Collections.Concurrent;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading.Channels;
using KvmDisplaySwitch.Core;

namespace KvmDisplaySwitch.Windows;

public static class DaemonEntry
{
    public static int Run(string configPath, bool silent = false)
    {
        var config = AppConfig.Load(configPath);
        var logger = new RotatingLogger(config.Logging, configPath, silent ? TextWriter.Null : Console.Error);
        using var instance = new Mutex(false, @"Local\kvm-display-switch-daemon");
        try
        {
            if (!instance.WaitOne(0))
                throw new InvalidOperationException("another daemon is already running in this session");
        }
        catch (AbandonedMutexException) { }
        try
        {
            new Daemon(config, logger).Run(silent);
            return 0;
        }
        catch (Exception error)
        {
            logger.Write($"Daemon error: {error.Message}");
            return 1;
        }
        finally { instance.ReleaseMutex(); }
    }
}

internal sealed class Daemon(AppConfig config, RotatingLogger logger)
{
    private readonly SwitchStateMachine state = new(config.Timing);
    private readonly Stopwatch clock = Stopwatch.StartNew();
    private readonly ConcurrentQueue<ExecutionResult> results = new();
    // 只保留最新排队意图，已开始的意图在下一次 DDC 请求前核对代次。
    private readonly Channel<SwitchIntent> work = Channel.CreateBounded<SwitchIntent>(
        new BoundedChannelOptions(1) { FullMode = BoundedChannelFullMode.DropOldest, SingleReader = true, SingleWriter = true });
    private long scanVersion;
    private long? nextScanAt;
    private Task<(long Version, int? Count)>? scan;
    private Task<(long Version, bool? Unlocked)>? sessionQuery;
    private long sessionVersion;
    private long nextSessionQueryAt;
    private bool? unlocked;
    private bool consoleConnected = true;
    private bool sessionEnding;

    internal void Run(bool silent)
    {
        using var window = new NotificationWindow(this, logger);
        var worker = new Thread(WorkLoop) { IsBackground = true, Name = "kvm-display-switch.ddc" };
        worker.Start();
        ConsoleCancelEventHandler cancel = (_, args) => { args.Cancel = true; window.RequestClose(); };
        if (!silent)
            Console.CancelKeyPress += cancel;
        try
        {
            window.Pump();
        }
        finally
        {
            if (!silent)
                Console.CancelKeyPress -= cancel;
            state.SetGuard(clock.ElapsedMilliseconds, sleeping: true);
            work.Writer.TryComplete();
            worker.Join(1500);
        }
    }

    internal void Tick()
    {
        long now = clock.ElapsedMilliseconds;
        UpdateSession(now);
        while (results.TryDequeue(out var result))
            state.Complete(result, now);

        if (scan is { IsCompleted: true })
        {
            var snapshot = scan.GetAwaiter().GetResult();
            scan = null;
            if (snapshot.Version == scanVersion)
            {
                state.Snapshot(snapshot.Count, now);
                if (snapshot.Count is null)
                    nextScanAt = now + 1000;
            }
        }
        if (scan is not null || state.Guard.Blocked || unlocked != true)
            return;
        if (nextScanAt is long deadline)
        {
            if (now >= deadline)
                BeginScan();
            return;
        }
        if (state.Advance(now) is { } intent)
            work.Writer.TryWrite(intent);
    }

    internal void UsbChanged()
    {
        state.UsbChanged();
        RequestScan();
    }

    private void RequestScan()
    {
        scanVersion++;
        nextScanAt = state.Guard.Blocked || unlocked != true ? null : Math.Max(clock.ElapsedMilliseconds, state.Guard.ReadyAt);
    }

    internal void Sleep(bool sleeping)
    {
        bool wasBlocked = state.Guard.Blocked;
        state.SetGuard(clock.ElapsedMilliseconds, sleeping: sleeping);
        GuardChanged(wasBlocked);
    }

    internal void SessionChanged(nuint eventCode)
    {
        switch (eventCode)
        {
            case 1: // WTS_CONSOLE_CONNECT
                consoleConnected = true;
                RefreshLockState();
                break;
            case 2: // WTS_CONSOLE_DISCONNECT
                consoleConnected = false;
                RefreshLockState();
                break;
            case 7: // WTS_SESSION_LOCK
                sessionVersion++;
                unlocked = false;
                break;
            case 8: // WTS_SESSION_UNLOCK
                sessionVersion++;
                unlocked = true;
                break;
            default:
                return;
        }
        SetSessionGuard();
    }

    internal void EndSession(bool ending)
    {
        sessionEnding = ending;
        SetSessionGuard();
    }

    private void UpdateSession(long now)
    {
        if (sessionQuery is { IsCompleted: true })
        {
            var query = sessionQuery.GetAwaiter().GetResult();
            sessionQuery = null;
            if (query.Version == sessionVersion)
            {
                unlocked = query.Unlocked;
                if (unlocked is null)
                    nextSessionQueryAt = now + 1000;
                SetSessionGuard();
            }
        }
        if (unlocked is null && sessionQuery is null && now >= nextSessionQueryAt)
        {
            var version = sessionVersion;
            sessionQuery = Task.Run(() => (version, ConsoleSession.ReadUnlocked()));
        }
        // 控制台切换期间 API 可能短暂没有活动会话。
        if (unlocked.HasValue || !ConsoleSession.IsActive() || !consoleConnected || sessionEnding)
            SetSessionGuard();
    }

    private void RefreshLockState()
    {
        sessionVersion++;
        unlocked = null;
        nextSessionQueryAt = 0;
    }

    private void SetSessionGuard()
    {
        bool wasBlocked = state.Guard.Blocked;
        state.SetGuard(clock.ElapsedMilliseconds,
            sessionActive: !sessionEnding && consoleConnected && unlocked == true && ConsoleSession.IsActive());
        GuardChanged(wasBlocked);
        if (unlocked == true && !state.Guard.Blocked && state.UsbSnapshot is null && nextScanAt is null && scan is null)
            RequestScan();
    }

    private void GuardChanged(bool wasBlocked)
    {
        if (wasBlocked == state.Guard.Blocked)
            return;
        RequestScan();
    }

    private void BeginScan()
    {
        nextScanAt = null;
        var version = scanVersion;
        scan = Task.Run<(long, int?)>(() =>
        {
            try
            {
                var count = DeviceInventory.Snapshot().Count(device => config.WatchDevices.Any(device.Matches));
                return (version, count);
            }
            catch (Exception error) when (error is Win32Exception or OverflowException)
            {
                logger.Write($"USB scan failed: {error.Message}");
                return (version, null);
            }
        });
    }

    private void WorkLoop()
    {
        logger.Write("Daemon started");
        while (work.Reader.WaitToReadAsync().AsTask().GetAwaiter().GetResult())
        {
            if (work.Reader.TryRead(out var intent))
                results.Enqueue(Execute(intent));
        }
        logger.Write("Daemon stopped");
    }

    private ExecutionResult Execute(SwitchIntent intent)
    {
        bool Current() => state.Execution.IsCurrent(intent.Generation) && ConsoleSession.IsActive();
        bool Begin() => state.Execution.Begin(intent.Generation);
        bool success = true;
        foreach (var rule in config.Monitors)
        {
            if (!Current())
                break;
            var action = intent.Present ? rule.OnAttach : rule.OnDetach;
            if (action is null)
                continue;
            try
            {
                if (action.Input is ushort input)
                    Apply(input, rule, Current, Begin);
                if (action.Command is { } command)
                {
                    CommandRunner.RunAsync(command, Current, Begin).GetAwaiter().GetResult();
                    logger.Write($"[{rule.Id}] Command finished");
                }
            }
            catch (Exception error)
            {
                success = false;
                if (Current())
                    logger.Write($"[{rule.Id}] {error.Message}");
            }
        }
        return new ExecutionResult(intent.Generation, success && Current());
    }

    private void Apply(ushort input, MonitorRule rule, Func<bool> current, Func<bool> begin)
    {
        var switched = Ddc.Locked(current, () => Ddc.WithDisplays(displays =>
        {
            var display = Ddc.Select(displays, rule.Match);
            if (rule.SkipIfAlreadyOnTarget || !rule.AllowBlindWriteWhenReadFails)
            {
                uint? value;
                try { value = Ddc.Get(display, rule.VcpCode, current); }
                catch (Win32Exception) when (rule.AllowBlindWriteWhenReadFails) { value = null; }
                if (rule.SkipIfAlreadyOnTarget && value == input)
                    return false;
            }
            Ddc.Set(display, rule.VcpCode, input, rule.WriteCount, current, begin);
            return true;
        }));
        logger.Write($"[{rule.Id}] {(switched ? "Switched to" : "Already on")} {InputCodes.Format(input)}");
    }
}

internal enum SessionRegistrationStatus { Retry, Registered, Exhausted }

internal sealed class SessionNotificationRegistration
{
    internal const uint RetryIntervalMs = 2000;
    internal const int MaxAttempts = 31;
    internal SessionRegistrationStatus Status { get; private set; }
    internal int Attempts { get; private set; }
    internal int LastError { get; private set; }

    internal SessionRegistrationStatus Attempt(Func<int?> register)
    {
        if (Status != SessionRegistrationStatus.Retry)
            return Status;
        Attempts++;
        if (register() is not int error)
            return Status = SessionRegistrationStatus.Registered;

        // 登录时终端服务可能尚未就绪。
        if (error is not (1702 or 21 or 1722))
            throw DeviceInventory.NativeError("WTSRegisterSessionNotification", error);
        LastError = error;
        if (Attempts == MaxAttempts)
            Status = SessionRegistrationStatus.Exhausted;
        return Status;
    }
}

internal sealed class NotificationWindow : IDisposable
{
    private const uint DeviceChange = 0x0219, PowerBroadcast = 0x0218, SessionChange = 0x02B1,
        QueryEndSession = 0x0011, EndSession = 0x0016, Close = 0x0010, Timer = 0x0113;
    private const string ClassName = "KvmDisplaySwitch.DaemonWindow";
    private readonly Daemon daemon;
    private readonly RotatingLogger logger;
    private readonly SessionNotificationRegistration sessionRegistration = new();
    private readonly WindowProcedure procedure;
    private readonly nint instance;
    private nint hwnd, usbRegistration;
    private bool classRegistered;
    private nuint timer, sessionRetryTimer;
    private Exception? failure;

    internal NotificationWindow(Daemon daemon, RotatingLogger logger)
    {
        this.daemon = daemon;
        this.logger = logger;
        procedure = WindowProc;
        instance = GetModuleHandleW(null);
        try
        {
            var windowClass = new WindowClass
            {
                Size = (uint)Marshal.SizeOf<WindowClass>(),
                WindowProc = Marshal.GetFunctionPointerForDelegate(procedure),
                Instance = instance,
                ClassName = ClassName
            };
            if (RegisterClassExW(ref windowClass) == 0)
                throw DeviceInventory.NativeError("RegisterClassExW");
            classRegistered = true;
            // 普通的隐藏顶层窗口能够接收系统电源和会话广播。
            hwnd = CreateWindowExW(0, ClassName, ClassName, 0, 0, 0, 0, 0, 0, 0, instance, 0);
            if (hwnd == 0)
                throw DeviceInventory.NativeError("CreateWindowExW");
            var filter = new DeviceBroadcastInterface
            {
                Size = (uint)Marshal.SizeOf<DeviceBroadcastInterface>(), Type = 5, ClassGuid = DeviceInventory.UsbInterface
            };
            usbRegistration = RegisterDeviceNotificationW(hwnd, ref filter, 0);
            if (usbRegistration == 0)
                throw DeviceInventory.NativeError("RegisterDeviceNotificationW");
            RegisterSessionNotifications();
            timer = SetTimer(hwnd, 1, 20, 0);
            if (timer == 0)
                throw DeviceInventory.NativeError("SetTimer");
        }
        catch
        {
            Dispose();
            throw;
        }
    }

    private void RegisterSessionNotifications()
    {
        var status = sessionRegistration.Attempt(() => WTSRegisterSessionNotification(hwnd, 0)
            ? null : Marshal.GetLastPInvokeError());
        if (status == SessionRegistrationStatus.Retry)
        {
            if (sessionRetryTimer == 0)
            {
                logger.Write($"Session notifications not ready (Win32 {sessionRegistration.LastError}); retrying");
                sessionRetryTimer = SetTimer(hwnd, 2, SessionNotificationRegistration.RetryIntervalMs, 0);
                if (sessionRetryTimer == 0)
                    throw DeviceInventory.NativeError("SetTimer (session notifications)");
            }
            return;
        }

        if (sessionRetryTimer != 0)
        {
            _ = KillTimer(hwnd, sessionRetryTimer);
            sessionRetryTimer = 0;
            logger.Write(status == SessionRegistrationStatus.Registered
                ? "Session notifications registered"
                : $"Session notifications unavailable after {sessionRegistration.Attempts} attempts (Win32 {sessionRegistration.LastError}); switching paused");
        }
    }

    internal void RequestClose() => _ = PostMessageW(hwnd, Close, 0, 0);

    internal void Pump()
    {
        int status;
        while ((status = GetMessageW(out var message, 0, 0, 0)) > 0)
        {
            _ = TranslateMessage(ref message);
            _ = DispatchMessageW(ref message);
        }
        if (status == -1)
            throw DeviceInventory.NativeError("GetMessageW");
        if (failure is not null)
            throw new InvalidOperationException("notification handling failed", failure);
    }

    private nint WindowProc(nint window, uint message, nuint wParam, nint lParam)
    {
        try { return HandleMessage(window, message, wParam, lParam); }
        catch (Exception error)
        {
            failure = error;
            PostQuitMessage(1);
            return DefWindowProcW(window, message, wParam, lParam);
        }
    }

    private nint HandleMessage(nint window, uint message, nuint wParam, nint lParam)
    {
        switch (message)
        {
            case DeviceChange:
                daemon.UsbChanged();
                return 1;
            case PowerBroadcast:
                switch (wParam)
                {
                    case 4: daemon.Sleep(true); break; // PBT_APMSUSPEND
                    case 7: // PBT_APMRESUMESUSPEND
                    case 18: daemon.Sleep(false); break; // PBT_APMRESUMEAUTOMATIC
                }
                return 1;
            case SessionChange:
                daemon.SessionChanged(wParam);
                return 0;
            case QueryEndSession:
                daemon.EndSession(true);
                return 1;
            case EndSession:
                daemon.EndSession(wParam != 0);
                if (wParam != 0)
                    PostQuitMessage(0);
                return 0;
            case Timer when wParam == timer:
                // 等会话通知注册成功后再开始处理切换，避免错过锁屏事件。
                if (sessionRegistration.Status == SessionRegistrationStatus.Registered)
                    daemon.Tick();
                return 0;
            case Timer when wParam == sessionRetryTimer:
                RegisterSessionNotifications();
                return 0;
            case Close:
                daemon.EndSession(true);
                PostQuitMessage(0);
                return 0;
            default:
                return DefWindowProcW(window, message, wParam, lParam);
        }
    }

    public void Dispose()
    {
        if (timer != 0)
            _ = KillTimer(hwnd, timer);
        if (sessionRetryTimer != 0)
            _ = KillTimer(hwnd, sessionRetryTimer);
        if (sessionRegistration.Status == SessionRegistrationStatus.Registered)
            _ = WTSUnRegisterSessionNotification(hwnd);
        if (usbRegistration != 0)
            _ = UnregisterDeviceNotification(usbRegistration);
        if (hwnd != 0)
            _ = DestroyWindow(hwnd);
        if (classRegistered)
            _ = UnregisterClassW(ClassName, instance);
        hwnd = 0;
        GC.KeepAlive(procedure);
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WindowClass
    {
        public uint Size, Style;
        public nint WindowProc;
        public int ClassExtra, WindowExtra;
        public nint Instance, Icon, Cursor, Background;
        public string? MenuName, ClassName;
        public nint SmallIcon;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DeviceBroadcastInterface
    {
        public uint Size, Type, Reserved;
        public Guid ClassGuid;
        public ushort Name;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Message
    {
        public nint Window;
        public uint Id;
        public nuint WParam;
        public nint LParam;
        public uint Time;
        public int X, Y;
        public uint Private;
    }

    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    private delegate nint WindowProcedure(nint window, uint message, nuint wParam, nint lParam);

    [DllImport("kernel32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern nint GetModuleHandleW(string? module);
    [DllImport("user32.dll", ExactSpelling = true, SetLastError = true)]
    private static extern ushort RegisterClassExW(ref WindowClass windowClass);
    [DllImport("user32.dll", ExactSpelling = true, CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern nint CreateWindowExW(uint exStyle, string className, string windowName, uint style,
        int x, int y, int width, int height, nint parent, nint menu, nint instance, nint param);
    [DllImport("user32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern bool UnregisterClassW(string className, nint instance);
    [DllImport("user32.dll", ExactSpelling = true, SetLastError = true)]
    private static extern nint RegisterDeviceNotificationW(nint recipient, ref DeviceBroadcastInterface filter, uint flags);
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern bool UnregisterDeviceNotification(nint registration);
    [DllImport("wtsapi32.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool WTSRegisterSessionNotification(nint window, uint flags);
    [DllImport("wtsapi32.dll", ExactSpelling = true)]
    private static extern bool WTSUnRegisterSessionNotification(nint window);
    [DllImport("user32.dll", ExactSpelling = true, SetLastError = true)]
    private static extern nuint SetTimer(nint window, nuint id, uint interval, nint callback);
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern bool KillTimer(nint window, nuint id);
    [DllImport("user32.dll", ExactSpelling = true, SetLastError = true)]
    private static extern int GetMessageW(out Message message, nint window, uint min, uint max);
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern bool TranslateMessage(ref Message message);
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern nint DispatchMessageW(ref Message message);
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern nint DefWindowProcW(nint window, uint message, nuint wParam, nint lParam);
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern bool DestroyWindow(nint window);
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern bool PostMessageW(nint window, uint message, nuint wParam, nint lParam);
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern void PostQuitMessage(int exitCode);
}
