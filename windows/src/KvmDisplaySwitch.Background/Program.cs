using KvmDisplaySwitch.Windows;

try
{
    return DaemonEntry.Run(Cli.DaemonConfigPath(args.ToList()), silent: true);
}
catch
{
    return 1;
}
