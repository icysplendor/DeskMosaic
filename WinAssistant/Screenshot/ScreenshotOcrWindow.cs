using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using Microsoft.Win32;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;

using WinAssistant.Translation;

namespace WinAssistant.Screenshot;

internal sealed class ScreenshotOcrWindow : Window
{
    private const string Origin = "https://ocr.deskmosaic.local/";
    private const string Entry = Origin + "index.html";
    private const string ResourcePrefix = "ScreenshotOCR/";
    private static ScreenshotOcrWindow? current;
    private static readonly string ModelDirectory = Path.Combine(TranslationModelDownload.ModelDirectory, "ScreenshotOCR");
    private readonly CancellationTokenSource lifetime = new();
    private ModelArchive[] models = [];
    private bool installing;
    private readonly WebView2 browser = new();
    private readonly bool english;
    private byte[]? image;
    private bool closed;

    private ScreenshotOcrWindow(byte[]? png, bool english)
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
            lifetime.Cancel();
            image = null;
            browser.Dispose();
            if (current == this) current = null;
        };
    }

    internal static void Open(byte[]? png, bool english)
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
            using var catalog = assembly.GetManifestResourceStream(resources["models.json"])!;
            models = JsonSerializer.Deserialize<ModelArchive[]>(catalog, new JsonSerializerOptions(JsonSerializerDefaults.Web))
                ?? throw new InvalidDataException("Could not read the OCR model catalog.");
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
            // Serve the page, its Worker and installed models over the same local origin.
            web.AddWebResourceRequestedFilter(Origin + "*", CoreWebView2WebResourceContext.All,
                CoreWebView2WebResourceRequestSourceKinds.All);
            web.WebResourceRequested += (_, args) =>
            {
                var uri = new Uri(args.Request.Uri);
                string path = uri.AbsolutePath.TrimStart('/');
                Stream? stream = null;
                if (args.Request.Method == "GET")
                {
                    if (models.FirstOrDefault(model => model.Asset == path) is { } model)
                    {
                        var local = Path.Combine(ModelDirectory, model.Name);
                        if (File.Exists(local)) stream = File.OpenRead(local);
                    }
                    else if (resources.TryGetValue(path, out string? name))
                        stream = assembly.GetManifestResourceStream(name);
                }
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
                    $"Content-Type: {mime}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff");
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
                case "ready":
                    await ShowModelStateAsync();
                    break;
                case "download" when !installing:
                    await InstallAsync(import: false);
                    break;
                case "import" when !installing:
                    await InstallAsync(import: true);
                    break;
                case "source":
                    if (models.FirstOrDefault(model => model.Asset == body.GetProperty("asset").GetString()) is { } source)
                        Process.Start(new ProcessStartInfo(source.PreferredURL) { UseShellExecute = true });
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

    private async Task ShowModelStateAsync()
    {
        foreach (var model in models)
        {
            if (!await model.Download.IsVerifiedAsync(Path.Combine(ModelDirectory, model.Name), lifetime.Token))
            {
                await ModelStateAsync("missing");
                return;
            }
        }
        if (closed) return;
        if (image is not { } png)
        {
            await ModelStateAsync("installed");
            return;
        }
        image = null;
        var payload = JsonSerializer.Serialize(Convert.ToBase64String(png));
        await browser.ExecuteScriptAsync($"window.runScreenshotOCR({payload}, {(english ? "true" : "false")})");
    }

    private async Task InstallAsync(bool import)
    {
        installing = true;
        try
        {
            if (import)
            {
                var picker = new OpenFileDialog
                {
                    Filter = english ? "OCR model archives (*.tar)|*.tar" : "OCR 模型压缩包 (*.tar)|*.tar",
                    Multiselect = true
                };
                if (picker.ShowDialog(this) != true || closed) return;
                await ModelStateAsync("importing");
                await ImportAsync(picker.FileNames);
            }
            else
            {
                await ModelStateAsync("downloading");
                foreach (var model in models)
                    await model.Download.DownloadAsync(null, ModelDirectory, lifetime.Token);
            }
            await ShowModelStateAsync();
        }
        catch (Exception error)
        {
            if (!closed) await ModelStateAsync("failed", error.Message);
        }
        finally { installing = false; }
    }

    private async Task ImportAsync(string[] paths)
    {
        var selected = new Dictionary<ModelArchive, string>();
        foreach (string path in paths)
        {
            var model = models.FirstOrDefault(model => model.Size == new FileInfo(path).Length);
            if (model is null || !await model.Download.IsVerifiedAsync(path, lifetime.Token))
                throw new InvalidDataException(english ? $"Invalid OCR model archive: {Path.GetFileName(path)}"
                    : $"模型文件大小或校验值不匹配：{Path.GetFileName(path)}");
            selected[model] = path;
        }
        Directory.CreateDirectory(ModelDirectory);
        foreach (var (model, path) in selected)
        {
            var temporary = Path.Combine(ModelDirectory, $"{Guid.NewGuid():N}.part");
            try
            {
                await using (var input = File.OpenRead(path))
                await using (var output = File.Create(temporary))
                    await input.CopyToAsync(output, lifetime.Token);
                if (!await model.Download.IsVerifiedAsync(temporary, lifetime.Token))
                    throw new InvalidDataException(model.Name);
                File.Move(temporary, Path.Combine(ModelDirectory, model.Name), overwrite: true);
            }
            finally { File.Delete(temporary); }
        }
    }

    private async Task ModelStateAsync(string state, string detail = "")
    {
        if (closed) return;
        await browser.ExecuteScriptAsync($"window.ocrModelState('{state}', {(english ? "true" : "false")}, {JsonSerializer.Serialize(detail)})");
    }

    private sealed record ModelArchive(string Asset, string Name, long Size, string Sha256, string PreferredURL, string FallbackURL)
    {
        internal TranslationModelDownload Download => new(FallbackURL, Name, Size, Sha256, PreferredURL);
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
