using System.ComponentModel;
using KvmDisplaySwitch.Core;
using KvmDisplaySwitch.Windows;
using Xunit;

namespace KvmDisplaySwitch.Tests;

public sealed class WindowsTests
{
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
        Assert.Equal(2, unmapped.Length);
        Assert.All(unmapped, candidate => Assert.False(candidate.IsMapped));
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
                if (!proceed.Wait(TimeSpan.FromSeconds(3)))
                    throw new TimeoutException("test did not release mutex");
            }, () => true);
        }), CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);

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
