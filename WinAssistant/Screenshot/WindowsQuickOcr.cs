using Windows.Graphics.Imaging;
using Windows.Media.Ocr;
using Windows.Storage.Streams;

namespace WinAssistant.Screenshot;

internal static class WindowsQuickOcr
{
    // Windows.Media.Ocr availability varies with language features and package
    // identity. Null requests the optional offline fallback. Empty means no text.
    internal static async Task<string?> ReadAsync(byte[] png, bool english, CancellationToken token)
    {
        try
        {
            var languages = OcrEngine.AvailableRecognizerLanguages;
            var preferred = languages.FirstOrDefault(language =>
                language.LanguageTag.StartsWith(english ? "en-" : "zh-", StringComparison.OrdinalIgnoreCase));
            var engine = preferred == null ? null : OcrEngine.TryCreateFromLanguage(preferred);
            engine ??= OcrEngine.TryCreateFromUserProfileLanguages();
            if (engine == null && languages.Count > 0) engine = OcrEngine.TryCreateFromLanguage(languages[0]);
            if (engine == null) return null;

            using var stream = new InMemoryRandomAccessStream();
            using (var writer = new DataWriter(stream))
            {
                writer.WriteBytes(png);
                await writer.StoreAsync().AsTask(token);
                writer.DetachStream();
            }
            stream.Seek(0);
            var decoder = await BitmapDecoder.CreateAsync(stream).AsTask(token);
            var transform = new BitmapTransform();
            uint side = Math.Max(decoder.PixelWidth, decoder.PixelHeight);
            if (side > OcrEngine.MaxImageDimension)
            {
                double scale = (double)OcrEngine.MaxImageDimension / side;
                transform.ScaledWidth = Math.Max(1u, (uint)(decoder.PixelWidth * scale));
                transform.ScaledHeight = Math.Max(1u, (uint)(decoder.PixelHeight * scale));
            }
            using var bitmap = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8,
                BitmapAlphaMode.Ignore, transform, ExifOrientationMode.IgnoreExifOrientation,
                ColorManagementMode.DoNotColorManage).AsTask(token);
            var result = await engine.RecognizeAsync(bitmap).AsTask(token);
            return string.Join("\n", result.Lines.Select(line => WindowsOcrText.CleanLine(line.Text)).Where(line => line.Length > 0));
        }
        catch (Exception error)
        {
            // No screenshot data or recognized text in diagnostics.
            System.Diagnostics.Debug.WriteLine($"Windows OCR unavailable: {error.HResult:X}");
            return null;
        }
    }
}
