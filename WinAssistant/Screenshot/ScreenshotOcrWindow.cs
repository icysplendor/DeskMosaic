using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Net.Http.Json;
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
    private bool recognizing;
    private readonly WebView2 browser = new();
    private readonly bool english;
    private byte[]? image;
    private bool closed;
    private double automaticHeight;

    private ScreenshotOcrWindow(byte[]? png, bool english)
    {
        image = png;
        this.english = english;
        Title = "OCR";
        Width = png == null ? 700 : 560;
        Height = png == null ? 520 : 320;
        MinWidth = 360;
        MinHeight = png == null ? 240 : 176;
        automaticHeight = Height;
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
                    if (models.FirstOrDefault(model => model.Group == "quick" && model.Asset == path) is { } model)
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
                case "download" or "import" or "remove" when !installing && !recognizing:
                    await ManageAsync(body.GetProperty("action").GetString()!, body.GetProperty("group").GetString()!);
                    break;
                case "fit" when image != null && WindowState == WindowState.Normal:
                    // A manually resized window keeps its chosen size across tab changes.
                    if (Math.Abs(ActualHeight - automaticHeight) < 1 && Math.Abs(ActualWidth - 560) < 1)
                    {
                        double chrome = ActualHeight - browser.ActualHeight;
                        double target = Math.Clamp(body.GetProperty("height").GetInt32(), 0, 480) + chrome;
                        Height = automaticHeight = Math.Max(MinHeight, target);
                    }
                    break;
                case "recognize" when !recognizing && image is { } png:
                    await RecognizeAsync(png);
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

    private ModelArchive[] Group(string group) => models.Where(model => model.Group == group).ToArray();

    private async Task<bool> InstalledAsync(string group, bool verify)
    {
        var files = Group(group);
        if (files.Length != 2) return false;
        foreach (var file in files)
        {
            if (!file.Download.HasExpectedSize(file.PathOnDisk)) return false;
            if (verify && !await file.Download.IsVerifiedAsync(file.PathOnDisk, lifetime.Token)) return false;
        }
        return true;
    }

    private async Task ShowModelStateAsync(string error = "")
    {
        // Don't read 1.82 GB to offer a tab. Verify the large files only before inference.
        bool quick = await InstalledAsync("quick", true);
        bool fine = await InstalledAsync("fine", false);
        if (closed) return;
        var png = quick && image != null ? Convert.ToBase64String(image) : "";
        var present = models.Where(file => File.Exists(file.PathOnDisk)).Select(file => file.Group).ToArray();
        await InvokePageAsync("ocrState", english, image != null, quick, fine, png, error, present);
    }

    private Task InvokePageAsync(string method, params object[] arguments) =>
        closed ? Task.CompletedTask : browser.ExecuteScriptAsync($"window.{method}(...{JsonSerializer.Serialize(arguments)})");

    private async Task ManageAsync(string action, string group)
    {
        var files = Group(group);
        if (files.Length != 2) return;
        installing = true;
        try
        {
            if (action == "import")
            {
                var picker = new OpenFileDialog
                {
                    Filter = group == "fine" ? "GGUF (*.gguf)|*.gguf" : "PP-OCR (*.tar)|*.tar",
                    Multiselect = true
                };
                if (picker.ShowDialog(this) != true || closed) return;
                await InvokePageAsync("ocrProgress", group, action, 0);
                await ImportAsync(picker.FileNames, files);
            }
            else
            {
                for (int i = 0; i < files.Length; i++)
                {
                    await InvokePageAsync("ocrProgress", group, action, i + 1);
                    lifetime.Token.ThrowIfCancellationRequested();
                    if (action == "remove") File.Delete(files[i].PathOnDisk);
                    else
                    {
                        int index = i + 1;
                        var progress = new Progress<int>(percent =>
                        {
                            if (installing && !closed) _ = InvokePageAsync("ocrPercent", index, percent);
                        });
                        await files[i].Download.DownloadAsync(progress, ModelDirectory, lifetime.Token);
                    }
                }
            }
            await ShowModelStateAsync();
        }
        catch (Exception error)
        {
            if (!closed) await ShowModelStateAsync(error.Message);
        }
        finally { installing = false; }
    }

    private async Task RecognizeAsync(byte[] png)
    {
        recognizing = true;
        try
        {
            if (!await InstalledAsync("fine", true))
                throw new InvalidDataException(english ? "Reinstall PaddleOCR-VL-1.8 in OCR models." : "请在 OCR 模型中重新安装 PaddleOCR-VL-1.8。");
            string model = models.Single(m => m.Asset == "vl").PathOnDisk;
            string projector = models.Single(m => m.Asset == "vision").PathOnDisk;
            string text = await Task.Run(() => ReadImageAsync(model, projector, png, lifetime.Token), lifetime.Token);
            await InvokePageAsync("ocrFineResult", text, "");
        }
        catch (Exception error)
        {
            if (!closed) await InvokePageAsync("ocrFineResult", "", error.Message);
        }
        finally { recognizing = false; }
    }

    private static async Task<string> ReadImageAsync(string model, string projector, byte[] png, CancellationToken token)
    {
        using var http = new HttpClient(new HttpClientHandler { UseProxy = false, AllowAutoRedirect = false })
            { Timeout = TimeSpan.FromMinutes(5) };
        var key = Guid.NewGuid().ToString("N");
        Task<TranslationEngine.LocalServer> Launch(bool gpu)
        {
            var path = BundledTranslationRuntime.Resolve(null, gpu ? "llama-vulkan" : "llama", "llama-server.exe");
            return TranslationEngine.StartServer(http, path, model,
                ["--mmproj", projector, "--api-key", key, "--ctx-size", "8192", "--parallel", "1",
                 "--no-webui", "--poll", "0", "--threads", Math.Clamp(Environment.ProcessorCount / 2, 1, 4).ToString(),
                 "--device", gpu ? "Vulkan0" : "none", "--gpu-layers", gpu ? "all" : "0"],
                gpu ? "Vulkan" : "CPU", token);
        }
        async Task<TranslationEngine.LocalServer> Start()
        {
            try { return await Launch(true); }
            catch (Exception error) when (!token.IsCancellationRequested)
            {
                Debug.WriteLine(error);
                return await Launch(false);
            }
        }

        using var server = await Start();
        using var request = new HttpRequestMessage(HttpMethod.Post, server.Url + "/v1/chat/completions");
        request.Headers.Authorization = new("Bearer", key);
        request.Content = JsonContent.Create(new
        {
            model = "PaddleOCR-VL-1.8", temperature = 0, max_tokens = 4096,
            messages = new[] { new { role = "user", content = new object[] {
                new { type = "image_url", image_url = new { url = "data:image/png;base64," + Convert.ToBase64String(png) } },
                new { type = "text", text = "OCR:" }
            } } }
        });
        using var response = await http.SendAsync(request, token);
        response.EnsureSuccessStatusCode();
        using var json = JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(token));
        return json.RootElement.GetProperty("choices")[0].GetProperty("message").GetProperty("content").GetString() ?? "";
    }

    private async Task ImportAsync(string[] paths, ModelArchive[] files)
    {
        var selected = new Dictionary<ModelArchive, string>();
        foreach (string path in paths)
        {
            var model = files.FirstOrDefault(model => model.Size == new FileInfo(path).Length);
            if (model is null || !await model.Download.IsVerifiedAsync(path, lifetime.Token))
                throw new InvalidDataException(english ? $"Invalid OCR model archive: {Path.GetFileName(path)}"
                    : $"模型文件大小或校验值不匹配：{Path.GetFileName(path)}");
            selected[model] = path;
        }
        if (selected.Count != files.Length)
            throw new InvalidDataException(english ? "Select both model files." : "请同时选择两个模型文件。");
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

    private sealed record ModelArchive(string Asset, string Name, long Size, string Sha256, string PreferredURL, string FallbackURL)
    {
        internal string Group => Name.EndsWith(".gguf", StringComparison.Ordinal) ? "fine" : "quick";
        internal string PathOnDisk => Path.Combine(ModelDirectory, Name);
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
