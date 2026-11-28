using KvmDisplaySwitch.Core;
using Xunit;

namespace KvmDisplaySwitch.Tests;

public sealed class CoreTests
{
    [Theory]
    [InlineData(@"\\?\usb#vid_1234&pid_abcd#device#{11111111-1111-1111-1111-111111111111}", 0x1234, 0xABCD)]
    [InlineData(@"USB\VID_0001&PID_FFFF&REV_1000", 1, 65535)]
    [InlineData(@"\\?\USB#VID_1234&PID_ABCD#VID_8765&PID_CDEF#{11111111-1111-1111-1111-111111111111}", 0x1234, 0xABCD)]
    [InlineData(@"HID\VID_ACBD&PID_0001&MI_01", 0xACBD, 1)]
    public void ParseHardwareId(string id, int vid, int pid)
    {
        Assert.True(HardwareIds.TryParse(id, out var vendor, out var product));
        Assert.Equal((ushort)vid, vendor);
        Assert.Equal((ushort)pid, product);
    }

    [Theory]
    [InlineData(@"USB\ROOT_HUB30")]
    [InlineData(@"USB\VID_0000&PID_0001")]
    [InlineData(@"USB\VID_ABCD0&PID_0001")]
    [InlineData(@"USB\XVID_ABCD&PID_0001")]
    [InlineData(@"USB\VID_ABCD&VID_1234&PID_ABCD")]
    [InlineData(@"USB\VID_ABCD")]
    public void RejectInvalidHardwareId(string id) => Assert.False(HardwareIds.TryParse(id, out _, out _));

    [Theory]
    [InlineData("dp1", 15)]
    [InlineData(" DP2 ", 16)]
    [InlineData("hdmi1", 17)]
    [InlineData("HDMI2", 18)]
    [InlineData("usbc", 27)]
    [InlineData("65535", 65535)]
    [InlineData("0xBEEF", 48879)]
    public void ParseInput(string input, int value) => Assert.Equal((ushort)value, InputCodes.Parse(input));

    [Theory]
    [InlineData("-1")]
    [InlineData("65536")]
    [InlineData("0x")]
    [InlineData("1.0")]
    [InlineData("+1")]
    public void RejectInvalidInput(string input) => Assert.Throws<FormatException>(() => InputCodes.Parse(input));

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public void LoggerRotates(int backups)
    {
        var directory = Directory.CreateTempSubdirectory("kvm-display-switch-");
        try
        {
            var path = Path.Combine(directory.FullName, "test.log");
            var logger = new RotatingLogger(new LoggingConfig("test.log", 65536, backups),
                Path.Combine(directory.FullName, "config.json"), TextWriter.Null);
            foreach (var marker in new[] { "first", "second", "third" })
                logger.Write(marker + new string('界', 24_000));

            Assert.InRange(new FileInfo(path).Length, 1, 65536);
            Assert.Contains("third", File.ReadAllText(path));
            if (backups == 1)
            {
                Assert.InRange(new FileInfo(path + ".1").Length, 1, 65536);
                Assert.Contains("second", File.ReadAllText(path + ".1"));
                Assert.False(File.Exists(path + ".2"));
            }
            else
                Assert.False(File.Exists(path + ".1"));
        }
        finally { directory.Delete(recursive: true); }
    }
}
