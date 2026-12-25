using System;
using System.Linq;
using System.Windows;
using QuickTransfer.Services;
using QuickTransfer.ViewModels;

namespace QuickTransfer;

public partial class App : Application
{
    private SingleInstanceManager? singleInstance;
    private TransferCore? core;
    private DesktopIntegration? desktop;
    private MainViewModel? model;
    public bool Exiting { get; private set; }

    protected override void OnStartup(StartupEventArgs args)
    {
        base.OnStartup(args);
        try
        {
            singleInstance = new SingleInstanceManager();
            singleInstance.AcquireAndReplaceExisting(
                onActivate: () =>
                {
                    if (!Dispatcher.HasShutdownStarted) Dispatcher.BeginInvoke(() => desktop?.Show());
                },
                onTerminateRequested: () =>
                {
                    if (!Dispatcher.HasShutdownStarted) Dispatcher.BeginInvoke(Quit);
                });

            ThemeManager.Initialize();
            AutoStartService.SyncIfEnabled();
            var settings = new SettingsStore();
            core = new TransferCore();
            model = new MainViewModel(core, settings);
#if DEBUG
            var index = Array.IndexOf(args.Args, "--verify-config");
            if (index >= 0 && index + 1 < args.Args.Length) model.ConfigureVerification(args.Args[index + 1]);
#endif
            var window = new MainWindow(model);
            MainWindow = window;
            desktop = new DesktopIntegration(window, Quit);
            if (!args.Args.Contains("--background")) window.Show();
            core.Start(settings, Dispatcher);
            _ = model.LoadReceivedAsync();
        }
        catch (Exception error)
        {
            MessageBox.Show("启动失败：" + error.Message, "快传", MessageBoxButton.OK, MessageBoxImage.Error);
            Quit();
        }
    }

    public async void Quit()
    {
        if (Exiting) return;
        Exiting = true;
        try
        {
            desktop?.Dispose();
            desktop = null;
            if (core != null) await core.DisposeAsync();
            if (model != null)
            {
                model.Dispose();
#if DEBUG
                await model.CloseVerificationAsync();
#endif
            }
        }
        catch (Exception error) { System.Diagnostics.Trace.WriteLine("退出快传失败：" + error.Message); }
        finally { Shutdown(); }
    }

    protected override void OnExit(ExitEventArgs args)
    {
        ThemeManager.Dispose();
        singleInstance?.Dispose();
        singleInstance = null;
        base.OnExit(args);
    }
}
