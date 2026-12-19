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
using WinAssistant.Settings;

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
    private static readonly Dictionary<string, int> Transfers = new();
    private static readonly Dictionary<string, string> Errors = new();
    private Dictionary<string, string> activePaths = new();
    private int refresh;
    private bool ready;
    private bool failed;
    private bool showingResult;
    private bool recognizing;
    private readonly Task<string?>? systemResult;
    private readonly WebView2 browser = new();
    private readonly bool english;
    private byte[]? image;
    private bool closed;
    private double automaticHeight;

    private ScreenshotOcrWindow(byte[]? png, bool english)
    {
        image = png;
        if (png != null) systemResult = Task.Run(() => WindowsQuickOcr.ReadAsync(png, english, lifetime.Token));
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
        if (png == null) ReleaseIdleServer();
        var result = new ScreenshotOcrWindow(png, english);
        current = result;
        result.Show();
        _ = result.WatchStartupAsync();
        _ = result.InitializeAsync();
    }

    private async Task WatchStartupAsync()
    {
        try { await Task.Delay(TimeSpan.FromSeconds(15), lifetime.Token); }
        catch (OperationCanceledException) { return; }
        if (!ready) ShowLoadError(english ? "The local OCR page did not respond." : "本地 OCR 页面启动超时。");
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
            if (closed || failed) return;
            await browser.EnsureCoreWebView2Async(environment);
            if (closed || failed) return;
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
                        var local = activePaths.GetValueOrDefault(model.Asset);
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
        if (failed || closed || args.Source != Entry) return;
        try
        {
            using var message = JsonDocument.Parse(args.WebMessageAsJson);
            var body = message.RootElement;
            switch (body.GetProperty("action").GetString())
            {
                case "ready":
                    ready = true;
                    await ShowModelStateAsync();
                    break;
                case "download" or "choose" or "remove" or "unlink" when !showingResult:
                    await ManageAsync(body.GetProperty("action").GetString()!, body.GetProperty("asset").GetString()!);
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

    private async Task ShowModelStateAsync()
    {
        if (!ready || closed || showingResult) return;
        int generation = ++refresh;
        var paths = new Dictionary<string, string>();
        var external = new List<string>();
        foreach (var model in models)
        {
            if (image != null && model.Group == "quick") continue;
            var path = ResolvePath(model);
            if (!model.Download.HasExpectedSize(path)) continue;
            if (model.Group == "quick" && !await model.Download.IsVerifiedAsync(path, lifetime.Token)) continue;
            paths[model.Asset] = path;
            if (!path.Equals(model.PathOnDisk, StringComparison.OrdinalIgnoreCase)) external.Add(model.Asset);
        }
        if (closed || generation != refresh) return;
        activePaths = paths;
        bool fine = paths.ContainsKey("vl") && paths.ContainsKey("vision");
        showingResult = image != null;
        await InvokePageAsync("ocrState", english, showingResult, "Windows OCR", fine, paths, external, Transfers, Errors);
        if (showingResult) await DeliverQuickResultAsync();
    }

    private async Task DeliverQuickResultAsync()
    {
        if (systemResult == null) return;
        string? text = await systemResult;
        if (closed || failed) return;
        string fallback = "";
        if (text == null && image is { } png)
        {
            try
            {
                foreach (var file in models.Where(m => m.Group == "quick"))
                {
                    var path = ResolvePath(file);
                    if (!await file.Download.IsVerifiedAsync(path, lifetime.Token)) break;
                    activePaths[file.Asset] = path;
                }
                if (activePaths.ContainsKey("det.tar") && activePaths.ContainsKey("rec.tar"))
                    fallback = Convert.ToBase64String(png);
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                Debug.WriteLine(error);
            }
        }
        if (!closed) await InvokePageAsync("ocrSystemResult", text ?? "", text == null, fallback);
    }

    private static string ResolvePath(ModelArchive file)
    {
        var configured = ConfigurationStore.Shared.Configuration.OcrModelPaths.GetValueOrDefault(file.Asset);
        return file.Download.HasExpectedSize(configured) ? configured! : file.PathOnDisk;
    }

    private Task InvokePageAsync(string method, params object[] arguments) =>
        closed ? Task.CompletedTask : browser.ExecuteScriptAsync($"window.{method}(...{JsonSerializer.Serialize(arguments)})");

    private static void Report(string asset, int percent)
    {
        if (!Transfers.ContainsKey(asset)) return;
        Transfers[asset] = percent;
        if (current is { ready: true, showingResult: false } window)
            _ = window.InvokePageAsync("ocrProgress", asset, percent);
    }

    private async Task ManageAsync(string action, string asset)
    {
        var model = models.SingleOrDefault(m => m.Asset == asset);
        if (model == null || !Transfers.TryAdd(asset, 0)) return;
        Errors.Remove(asset);
        try
        {
            string? path = null;
            if (action == "choose")
            {
                var picker = new OpenFileDialog
                {
                    Title = model.Name,
                    Filter = model.Group == "fine" ? "GGUF (*.gguf)|*.gguf" : "PP-OCR (*.tar)|*.tar"
                };
                if (picker.ShowDialog(this) != true || closed) return;
                Report(asset, -1);
                if (!await model.Download.IsVerifiedAsync(picker.FileName, lifetime.Token))
                    throw new InvalidDataException(english ? "Choose the matching model file." : "请选择此行对应的模型文件。");
                path = picker.FileName;
            }
            else if (action == "download")
            {
                // Like translation downloads, the transfer outlives the settings window.
                Report(asset, 0);
                path = await model.Download.DownloadAsync(new Progress<int>(p => Report(asset, p)), ModelDirectory);
            }
            else if (action == "remove")
            {
                // Never delete a path supplied by the file picker.
                File.Delete(model.PathOnDisk);
            }
            ConfigurationStore.Shared.Update(config =>
            {
                if (path == null) config.OcrModelPaths.Remove(asset);
                else config.OcrModelPaths[asset] = path;
            });
        }
        catch (OperationCanceledException) when (closed && action == "choose") { }
        catch (Exception error) { Errors[asset] = error.Message; }
        finally
        {
            Transfers.Remove(asset);
            if (current is { } window)
            {
                try { await window.ShowModelStateAsync(); }
                catch (Exception error) { if (!window.closed) window.ShowLoadError(error.Message); }
            }
        }
    }

    // Only the dispatcher owns the idle slot. Active requests retain their own cancellation.
    private sealed record ModelFile(string Path, long Size, DateTime Modified)
    {
        internal static ModelFile Inspect(string path)
        {
            var file = new FileInfo(path);
            return new(file.FullName, file.Length, file.LastWriteTimeUtc);
        }
    }

    private sealed record WarmServer(ModelFile Model, ModelFile Projector, string Key, TranslationEngine.LocalServer Server,
        CancellationTokenSource Lifetime) : IDisposable
    {
        public void Dispose()
        {
            Server.Dispose();
            Lifetime.Dispose();
        }
    }
    private static WarmServer? idle;
    private static readonly CancellationTokenSource shutdown = new();
    private static readonly System.Windows.Threading.DispatcherTimer idleTimer = new() { Interval = TimeSpan.FromSeconds(60) };

    static ScreenshotOcrWindow() => idleTimer.Tick += (_, _) => ReleaseIdleServer();

    private static void ReleaseIdleServer()
    {
        idleTimer.Stop();
        idle?.Dispose();
        idle = null;
    }

    internal static void StopRecognition()
    {
        shutdown.Cancel();
        current?.lifetime.Cancel();
        ReleaseIdleServer();
    }

    private async Task RecognizeAsync(byte[] png)
    {
        recognizing = true;
        var token = lifetime.Token;
        WarmServer? active = null;
        try
        {
            using var http = new HttpClient(new HttpClientHandler { UseProxy = false, AllowAutoRedirect = false })
                { Timeout = TimeSpan.FromMinutes(5) };
            var model = ModelFile.Inspect(activePaths["vl"]);
            var projector = ModelFile.Inspect(activePaths["vision"]);
            if (idle != null && idle.Model == model && idle.Projector == projector && !idle.Server.Process.HasExited)
            {
                idleTimer.Stop();
                active = idle;
                idle = null;
            }
            else
            {
                ReleaseIdleServer();
                foreach (var file in models.Where(m => m.Group == "fine"))
                {
                    if (!await file.Download.IsVerifiedAsync(activePaths[file.Asset], token))
                        throw new InvalidDataException(english ? "Reinstall PaddleOCR-VL-1.8 in OCR models." : "请在 OCR 模型中重新安装 PaddleOCR-VL-1.8。");
                }
                var key = Guid.NewGuid().ToString("N");
                active = await Task.Run(() => StartAsync(http, model, projector, key, token), token);
            }
            using var cancel = token.Register(active.Lifetime.Cancel);
            string backend = active.Server.Backend;
            await InvokePageAsync("ocrFineBackend", backend);
            string text = await Task.Run(() => ReadImageAsync(http, active.Server.Url, active.Key, png, token), token);
            token.ThrowIfCancellationRequested();
            cancel.Dispose();
            idle = active;
            active = null;
            idleTimer.Start();
            await InvokePageAsync("ocrFineResult", text, "");
        }
        catch (Exception error)
        {
            if (!closed) await InvokePageAsync("ocrFineResult", "", error.Message);
        }
        finally
        {
            active?.Dispose();
            recognizing = false;
        }
    }

    private static async Task<WarmServer> StartAsync(HttpClient http, ModelFile model, ModelFile projector,
        string key, CancellationToken request)
    {
        // Detach from the window after startup so closing a completed result keeps the server warm.
        var startup = CancellationTokenSource.CreateLinkedTokenSource(shutdown.Token);
        using var cancel = request.Register(startup.Cancel);
        var token = startup.Token;
        Task<TranslationEngine.LocalServer> Launch(bool gpu)
        {
            var path = BundledTranslationRuntime.Resolve(null, gpu ? "llama-vulkan" : "llama", "llama-server.exe");
            return TranslationEngine.StartServer(http, path, model.Path,
                ["--mmproj", projector.Path, "--api-key", key, "--ctx-size", "8192", "--parallel", "1",
                 "--no-webui", "--poll", "0", "--threads", Math.Clamp(Environment.ProcessorCount / 2, 1, 4).ToString(),
                 "--device", gpu ? "Vulkan0" : "none", "--gpu-layers", gpu ? "all" : "0"],
                gpu ? "Vulkan GPU" : "CPU", token);
        }
        try
        {
            TranslationEngine.LocalServer server;
            try { server = await Launch(true); }
            catch (Exception error) when (!token.IsCancellationRequested)
            {
                Debug.WriteLine(error);
                server = await Launch(false);
            }
            return new(model, projector, key, server, startup);
        }
        catch
        {
            cancel.Dispose();
            startup.Dispose();
            throw;
        }
    }

    private static async Task<string> ReadImageAsync(HttpClient http, string url, string key, byte[] png, CancellationToken token)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, url + "/v1/chat/completions");
        request.Headers.Authorization = new("Bearer", key);
        request.Content = JsonContent.Create(new
        {
            model = "PaddleOCR-VL-1.8", temperature = 0, cache_prompt = false, max_tokens = 4096,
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

    private sealed record ModelArchive(string Asset, string Name, long Size, string Sha256, string PreferredURL, string FallbackURL)
    {
        internal string Group => Name.EndsWith(".gguf", StringComparison.Ordinal) ? "fine" : "quick";
        internal string PathOnDisk => Path.Combine(ModelDirectory, Name);
        internal TranslationModelDownload Download => new(FallbackURL, Name, Size, Sha256, PreferredURL);
    }

    private void ShowLoadError(string details)
    {
        if (failed || closed) return;
        failed = true;
        var panel = new System.Windows.Controls.StackPanel();
        panel.Children.Add(new System.Windows.Controls.TextBlock
        {
            Text = (english ? "Could not load OCR." : "无法加载 OCR。") + "\n" + details,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(20)
        });
        var retry = new System.Windows.Controls.Button
        {
            Content = english ? "Retry" : "重试",
            HorizontalAlignment = HorizontalAlignment.Center
        };
        retry.Click += (_, _) => Open(image, english);
        panel.Children.Add(retry);
        Content = panel;
    }
}
