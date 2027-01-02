using System.Diagnostics;
using System.Windows;
using System.Windows.Threading;
using WinAssistant.Audio.Diagnostics;
using WinAssistant.Infrastructure;

namespace WinAssistant.Screenshot;

internal sealed class ScreenshotManager
{
    internal static ScreenshotManager Shared { get; } = new();

    private Stopwatch? activeCapture;

    private volatile string warmUpState = "pending";
    private volatile bool captureRequested;

    internal async Task WarmUpAfterStartup()
    {
        var dispatcher = Application.Current.Dispatcher;
        var timer = Stopwatch.StartNew();
        try
        {
            warmUpState = "preparing";
            var monitor = await Task.Run(CapturedMonitor.CreateWarmUpMonitor);
            using var preview = new ScreenshotSession([monitor], () => { }, () => { });
            await Dispatcher.Yield(DispatcherPriority.ApplicationIdle);
            if (dispatcher.HasShutdownStarted || captureRequested)
            {
                warmUpState = "skipped";
                AppLogger.Info("Screenshot warm-up skipped after capture request or shutdown.");
                return;
            }

            warmUpState = "rendering";
            await preview.RenderWarmUpAsync();
            warmUpState = "ready";
            AppLogger.Info($"Screenshot warm-up rendered in {timer.ElapsedMilliseconds} ms.");
        }
        catch (Exception error)
        {
            warmUpState = "failed";
            AppLogger.Error(error, "Could not warm up screenshot graphics.");
        }
    }

    internal async void StartCapture(bool waitForMenuDismissal = false)
    {
        var timer = Stopwatch.StartNew();
        var dispatcher = Application.Current?.Dispatcher;
        if (dispatcher is null || dispatcher.HasShutdownStarted ||
            Interlocked.CompareExchange(ref activeCapture, timer, null) is not null) return;

        var firstCapture = !captureRequested;
        captureRequested = true;
        var initialWarmUpState = warmUpState;
        IReadOnlyList<CapturedMonitor>? frames = null;
        try
        {
            if (waitForMenuDismissal) await Task.Delay(120);
            var previousWindow = NativeMethods.GetForegroundWindow();
            var captureStart = timer.ElapsedMilliseconds;
            frames = CapturedMonitor.CaptureAll();
            var capturedAt = timer.ElapsedMilliseconds;
            if (frames.Count == 0)
                throw new InvalidOperationException("没有检测到可截图的显示器。");

            var candidates = Task.Run(() =>
            {
                var windows = WindowCandidate.Current();
                var duration = timer.ElapsedMilliseconds - capturedAt;
                if (firstCapture || duration >= 1000)
                    AppLogger.Info($"Screenshot window discovery took {duration} ms.");
                return windows;
            });
            // A hotkey arrives on its own STA. Only frozen pixels cross to the UI.
            await dispatcher.InvokeAsync(() =>
            {
                var queuedUntil = timer.ElapsedMilliseconds;
                var recordingStarted = false;
                var session = new ScreenshotSession(frames, () =>
                {
                    if (!recordingStarted && previousWindow != nint.Zero)
                        NativeMethods.SetForegroundWindow(previousWindow);
                    Interlocked.CompareExchange(ref activeCapture, null, timer);
                }, () =>
                {
                    recordingStarted = true;
                    if (previousWindow != nint.Zero)
                        NativeMethods.SetForegroundWindow(previousWindow);
                });
                frames = null; // The session now owns the bitmaps.
                try
                {
                    session.Present(() =>
                    {
                        var elapsed = timer.ElapsedMilliseconds;
                        if (firstCapture || elapsed >= 1000)
                            AppLogger.Info($"Screenshot first frame {elapsed} ms: first={firstCapture}, warm-up={initialWarmUpState}, " +
                                $"menu {captureStart} ms, capture {capturedAt - captureStart} ms, UI queue {queuedUntil - capturedAt} ms, " +
                                $"overlay and render {elapsed - queuedUntil} ms.");
                    });
                    _ = LoadWindowCandidatesAsync(session, candidates);
                }
                catch
                {
                    session.Dispose();
                    throw;
                }
            }, DispatcherPriority.Input).Task.ConfigureAwait(false);
        }
        catch (Exception error)
        {
            if (frames is not null)
                foreach (var monitor in frames) monitor.Dispose();
            AppLogger.Error(error, "Screenshot startup failed.");
            if (!dispatcher.HasShutdownStarted)
                _ = dispatcher.BeginInvoke(new Action(() => MessageBox.Show(
                    $"无法开始截图：{error.Message}", "DeskMosaic",
                    MessageBoxButton.OK, MessageBoxImage.Error)));
            Interlocked.CompareExchange(ref activeCapture, null, timer);
        }
    }

    private static async Task LoadWindowCandidatesAsync(ScreenshotSession target,
        Task<IReadOnlyList<WindowCandidate>> discovery)
    {
        try
        {
            var candidates = await discovery;
            target.SetWindowCandidates(candidates);
        }
        catch (Exception error)
        {
            AppLogger.Error(error, "Window selection unavailable. Drag selection is still available.");
        }
    }
}
