namespace KvmDisplaySwitch.Core;

public sealed record SwitchIntent(bool Present, long Generation, long DueAt, bool Dispatched = false);
public sealed record ExecutionResult(long Generation, bool Success);
public sealed record GuardState(bool Sleeping = false, bool SessionActive = true, long ReadyAt = 0)
{
    public bool Blocked => Sleeping || !SessionActive;
}

public sealed class ExecutionGate
{
    private readonly object sync = new();
    private long? generation;
    private bool started;

    internal void Dispatch(long value)
    {
        lock (sync)
        {
            generation = value;
            started = false;
        }
    }

    public bool IsCurrent(long value)
    {
        lock (sync)
            return generation == value;
    }

    public bool Begin(long value)
    {
        lock (sync)
        {
            if (generation != value)
                return false;
            started = true;
            return true;
        }
    }

    internal bool Invalidate()
    {
        lock (sync)
        {
            generation = null;
            bool wasStarted = started;
            started = false;
            return wasStarted;
        }
    }
}

public sealed class SwitchStateMachine(Timing timing)
{
    private long cooldownUntil;
    private bool reconcile;
    private bool? appliedPresence;
    private SwitchIntent? usbCancelledIntent;

    public int? UsbSnapshot { get; private set; }
    public bool? StablePresence { get; private set; }
    public SwitchIntent? PendingIntent { get; private set; }
    public GuardState Guard { get; private set; } = new();
    public ExecutionResult? LastExecution { get; private set; }
    public long Generation { get; private set; }
    public ExecutionGate Execution { get; } = new();

    public void UsbChanged()
    {
        if (PendingIntent is { Dispatched: true } intent)
        {
            bool started = Cancel();
            usbCancelledIntent = started ? intent : null;
        }
        UsbSnapshot = null;
    }

    public void SetGuard(long now, bool? sleeping = null, bool? sessionActive = null)
    {
        bool wasBlocked = Guard.Blocked;
        Guard = Guard with { Sleeping = sleeping ?? Guard.Sleeping, SessionActive = sessionActive ?? Guard.SessionActive };
        if (wasBlocked == Guard.Blocked)
            return;
        UsbSnapshot = null;
        usbCancelledIntent = null;
        Cancel();
        if (!Guard.Blocked)
            Guard = Guard with { ReadyAt = now + timing.WakeGraceMs };
    }

    public void Snapshot(int? count, long now)
    {
        if (Guard.Blocked || now < Guard.ReadyAt)
            return;
        UsbSnapshot = count;
        if (count is null)
        {
            usbCancelledIntent = null;
            Cancel();
            return;
        }

        bool present = count > 0;
        if (PendingIntent is { } pending)
        {
            if (pending.Present == present)
                return;
            usbCancelledIntent = null;
            Cancel();
        }
        if (!reconcile)
        {
            if (StablePresence == present)
                return;
            if (StablePresence is null && (!present || !timing.SwitchOnStartupIfConnected))
            {
                StablePresence = present;
                appliedPresence = present;
                return;
            }
            if (appliedPresence == present)
            {
                StablePresence = present;
                return;
            }
        }

        var debounce = present ? timing.AttachDebounceMs : timing.DetachDebounceMs;
        PendingIntent = new SwitchIntent(present, ++Generation, Math.Max(now + debounce, cooldownUntil));
    }

    public SwitchIntent? Advance(long now)
    {
        if (Guard.Blocked || now < Guard.ReadyAt || PendingIntent is not { Dispatched: false } intent || now < intent.DueAt)
            return null;
        usbCancelledIntent = null;
        PendingIntent = intent with { Dispatched = true };
        Execution.Dispatch(intent.Generation);
        return PendingIntent;
    }

    public void Complete(ExecutionResult result, long now)
    {
        if (PendingIntent is { Dispatched: true } intent && intent.Generation == result.Generation)
        {
            bool started = Execution.Invalidate();
            StablePresence = intent.Present;
            if (result.Success)
                appliedPresence = intent.Present;
            else if (started)
                appliedPresence = null;
            LastExecution = result;
            PendingIntent = null;
            reconcile = false;
            cooldownUntil = now + timing.CooldownMs;
            return;
        }
        if (usbCancelledIntent is { } cancelled && cancelled.Generation == result.Generation)
        {
            usbCancelledIntent = null;
            if (result.Success)
            {
                StablePresence = cancelled.Present;
                appliedPresence = cancelled.Present;
                LastExecution = result;
                reconcile = false;
                cooldownUntil = now + timing.CooldownMs;
                if (PendingIntent is { Dispatched: false } pending)
                {
                    PendingIntent = pending.Present == cancelled.Present
                        ? null
                        : pending with { DueAt = Math.Max(pending.DueAt, cooldownUntil) };
                }
            }
        }
    }

    private bool Cancel()
    {
        if (PendingIntent is null)
            return false;
        bool started = Execution.Invalidate();
        if (started)
            appliedPresence = null;
        reconcile |= started;
        PendingIntent = null;
        Generation++;
        return started;
    }
}
