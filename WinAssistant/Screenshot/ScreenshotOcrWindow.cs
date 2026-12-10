using System;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;

namespace WinAssistant.Screenshot;

internal sealed class ScreenshotOcrWindow : Window
{
    private const string Origin = "https://ocr.deskmosaic.local/";
    private const string Entry = Origin + "index.html";
    private const string ResourcePrefix = "ScreenshotOCR/";
    private static ScreenshotOcrWindow? current;
    private readonly WebView2 browser = new();
    private readonly bool english;
    private byte[]? image;
    private bool closed;

    private ScreenshotOcrWindow(byte[] png, bool english)
    {
        image = png;
        this.english = english;
        Title = "OCR";
        Width = 700;
        Height = 480;
        MinWidth = 360;
        MinHeight = 240;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        Content = browser;
        Closed += (_, _) =>
        {
            closed = true;
            image = null;
            browser.Dispose();
            if (current == this) current = null;
        };
    }

    internal static void Open(byte[] png, bool english)
    {
        current?.Close();
        var result = new ScreenshotOcrWindow(png, english);
        current = result;
        result.Show();
        _ = result.InitializeAsync();
    }

    private async Task InitializeAsync()
    {
        try
        {
            var assembly = typeof(ScreenshotOcrWindow).Assembly;
            var resources = assembly.GetManifestResourceNames()
                .Where(name => name.StartsWith(ResourcePrefix, StringComparison.Ordinal))
                .ToDictionary(name => name[ResourcePrefix.Length..].Replace('\\', '/'), StringComparer.Ordinal);
            if (!resources.ContainsKey("index.html")) throw new FileNotFoundException(english ? "OCR resources are missing." : "缺少 OCR 资源。");
            var userData = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "WinAssistant", "ScreenshotOcrWebView");
            var environment = await CoreWebView2Environment.CreateAsync(userDataFolder: userData);
            if (closed) return;
            await browser.EnsureCoreWebView2Async(environment);
            if (closed) return;
            var web = browser.CoreWebView2;
            web.Settings.AreDevToolsEnabled = false;
            web.Settings.AreDefaultContextMenusEnabled = false;
            web.NavigationStarting += (_, args) => args.Cancel = args.Uri != Entry;
            web.NewWindowRequested += (_, args) => args.Handled = true;
            web.PermissionRequested += (_, args) => args.State = CoreWebView2PermissionState.Deny;
            // Serve the page and its dedicated Worker entirely from embedded resources.
            web.AddWebResourceRequestedFilter(Origin + "*", CoreWebView2WebResourceContext.All,
                CoreWebView2WebResourceRequestSourceKinds.All);
            web.WebResourceRequested += (_, args) =>
            {
                var uri = new Uri(args.Request.Uri);
                string path = uri.AbsolutePath.TrimStart('/');
                var stream = args.Request.Method == "GET" && resources.TryGetValue(path, out string? name)
                    ? assembly.GetManifestResourceStream(name) : null;
                string mime = Path.GetExtension(path) switch
                {
                    ".html" => "text/html; charset=utf-8",
                    ".js" or ".mjs" => "text/javascript; charset=utf-8",
                    ".css" => "text/css; charset=utf-8",
                    ".wasm" => "application/wasm",
                    _ => "application/octet-stream"
                };
                args.Response = web.Environment.CreateWebResourceResponse(stream ?? Stream.Null,
                    stream is null ? 404 : 200, stream is null ? "Not Found" : "OK",
                    $"Content-Type: {mime}\r\nX-Content-Type-Options: nosniff");
            };
            web.WebMessageReceived += Receive;
            web.ProcessFailed += (_, _) => ShowLoadError(english ? "The OCR browser process stopped." : "OCR 浏览器进程已停止。");
            web.Navigate(Entry);
        }
        catch (Exception error)
        {
            if (!closed) ShowLoadError(error.Message);
        }
    }

    private async void Receive(object? sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        if (closed || args.Source != Entry) return;
        try
        {
            using var message = JsonDocument.Parse(args.WebMessageAsJson);
            var body = message.RootElement;
            switch (body.GetProperty("action").GetString())
            {
                case "ready" when image is { } png:
                    image = null;
                    var payload = JsonSerializer.Serialize(Convert.ToBase64String(png));
                    await browser.ExecuteScriptAsync($"window.runScreenshotOCR({payload}, {(english ? "true" : "false")})");
                    break;
                case "copy" when body.GetProperty("text").GetString() is { } text:
                    bool copied;
                    try { Clipboard.SetText(text); copied = true; }
                    catch (System.Runtime.InteropServices.ExternalException) { copied = false; }
                    await browser.ExecuteScriptAsync($"window.ocrCopyResult({(copied ? "true" : "false")})");
                    break;
            }
        }
        catch (Exception error)
        {
            if (!closed) ShowLoadError(error.Message);
        }
    }

    private void ShowLoadError(string details)
    {
        image = null;
        Content = new System.Windows.Controls.TextBlock
        {
            Text = (english ? "Could not load OCR." : "无法加载 OCR。") + "\n" + details,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(20)
        };
    }
}
