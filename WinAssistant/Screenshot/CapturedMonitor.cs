using System.Drawing;
using System.Drawing.Imaging;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media.Imaging;
using Forms = System.Windows.Forms;

namespace WinAssistant.Screenshot;

internal sealed class CapturedMonitor : IDisposable
{
    internal Forms.Screen Screen { get; }
    internal Rect Bounds { get; }
    internal Bitmap Bitmap { get; }
    private BitmapSource? imageSource;
    internal BitmapSource ImageSource => imageSource ??= CreateImageSource();
    internal double Scale { get; set; } = 1;

    private CapturedMonitor(Forms.Screen screen, Bitmap bitmap)
    {
        Screen = screen;
        Bounds = new Rect(
            screen.Bounds.Left,
            screen.Bounds.Top,
            screen.Bounds.Width,
            screen.Bounds.Height);
        Bitmap = bitmap;
    }

    internal static IReadOnlyList<CapturedMonitor> CaptureAll()
    {
        // Freeze all displays before doing any WPF conversions or window discovery.
        var monitors = new List<CapturedMonitor>();
        try
        {
            foreach (var screen in Forms.Screen.AllScreens)
            {
                var bounds = screen.Bounds;
                var bitmap = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppArgb);
                monitors.Add(new CapturedMonitor(screen, bitmap));
                using var graphics = Graphics.FromImage(bitmap);
                graphics.CopyFromScreen(bounds.Left, bounds.Top, 0, 0,
                    bitmap.Size, CopyPixelOperation.SourceCopy);
            }
            return monitors;
        }
        catch
        {
            foreach (var monitor in monitors) monitor.Dispose();
            throw;
        }
    }

    internal static CapturedMonitor CreateWarmUpMonitor()
    {
        var screen = Forms.Screen.AllScreens.First();
        var monitor = new CapturedMonitor(screen, new Bitmap(1, 1, PixelFormat.Format32bppArgb));
        try
        {
            using (var graphics = Graphics.FromImage(monitor.Bitmap))
                graphics.Clear(Color.Black);
            _ = monitor.ImageSource;
            return monitor;
        }
        catch
        {
            monitor.Dispose();
            throw;
        }
    }

    private BitmapSource CreateImageSource()
    {
        var handle = Bitmap.GetHbitmap();
        try
        {
            var source = Imaging.CreateBitmapSourceFromHBitmap(
                handle, nint.Zero, Int32Rect.Empty, BitmapSizeOptions.FromEmptyOptions());
            source.Freeze();
            return source;
        }
        finally
        {
            Infrastructure.NativeMethods.DeleteObject(handle);
        }
    }

    public void Dispose()
    {
        Bitmap.Dispose();
    }
}
