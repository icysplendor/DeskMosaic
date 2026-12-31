using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows;
using WinAssistant.Notebook;

namespace WinAssistant;
internal sealed class AgentPreferences
{
    public bool Enabled { get; set; } = true;
    public bool Notify { get; set; } = true;
    public int Minutes { get; set; } = 10;
    public Dictionary<string, int> Rights { get; set; } = new();
    public string Salt { get; set; } = "";
    public string PasswordHash { get; set; } = "";
    public List<string> Tokens { get; set; } = new();
}

internal static class AgentHost
{
    private const int Port = 19885;
    internal static readonly string Address = $"127.0.0.1:{Port}";
    internal static readonly string Instructions = $"http://{Address}/ 请读取接入指南并按需查阅接口文档，使用已有凭据连接 DeskMosaic。首次配对时请单独向我索取密码，勿在回复中显示密码或令牌。";
    static readonly string FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinAssistant", "agent.json");
    internal static readonly AgentPreferences Config = Load();
    internal static readonly SessionAudio Audio = new();
    internal static Func<string, JsonElement, object>? Translation;
    internal static Func<string?> InputName = () => null;
    internal static NotebookWindow? Notebook;
    static TcpListener? listener;
    static readonly SemaphoreSlim Slots = new(8);
    static readonly Queue<long> Attempts = new();
    internal static bool Running => listener != null;

    internal static string Resource(string file)
    {
        using var reader = new StreamReader(typeof(AgentHost).Assembly.GetManifestResourceStream("NotebookWeb/" + file)!);
        return reader.ReadToEnd();
    }

    static AgentPreferences Load()
    {
        if (!File.Exists(FileName))
            return new();
        try
        {
            return JsonSerializer.Deserialize<AgentPreferences>(File.ReadAllBytes(FileName)) ?? new()
            {
                Enabled = false
            };
        }
        catch
        {
            return new()
            {
                Enabled = false
            };
        }
    }

    internal static void Save()
    {
        Directory.CreateDirectory(Path.GetDirectoryName(FileName)!);
        NotebookService.AtomicWrite(FileName, JsonSerializer.SerializeToUtf8Bytes(Config));
        Audio.Minutes = Config.Minutes;
    }

    static string Hash(string token) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(token)));
    static string Derive(string password) => Convert.ToHexString(Rfc2898DeriveBytes.Pbkdf2(password, Convert.FromHexString(Config.Salt), 150000, HashAlgorithmName.SHA256, 32));
    internal static bool SetPassword(string password)
    {
        if (!Regex.IsMatch(password, @"\A[a-zA-Z0-9]{4,64}\z"))
            return false;
        Config.Salt = Convert.ToHexString(RandomNumberGenerator.GetBytes(16));
        Config.PasswordHash = Derive(password);
        Config.Tokens.Clear();
        Save();
        return true;
    }

    internal static void Restart()
    {
        listener?.Stop();
        listener = null;
        Audio.Minutes = Config.Minutes;
        Audio.Enabled = Config.Enabled;
        if (!Config.Enabled)
            return;
        var server = new TcpListener(IPAddress.Loopback, Port)
        {
            ExclusiveAddressUse = true
        };
        try
        {
            server.Start(16);
        }
        catch (SocketException)
        {
            return;
        }

        listener = server;
        _ = Serve(server);
    }

    static async Task Serve(TcpListener server)
    {
        try
        {
            while (server == listener)
            {
                var client = await server.AcceptTcpClientAsync();
                if (!Slots.Wait(0))
                {
                    client.Dispose();
                    continue;
                }

                _ = Task.Run(async () =>
                {
                    try
                    {
                        await Handle(client, server);
                    }
                    catch (Exception)
                    { /* Never log request data. */
                    }
                    finally
                    {
                        client.Dispose();
                        Slots.Release();
                    }
                });
            }
        }
        catch (SocketException)
        {
        }
        catch (ObjectDisposedException)
        {
        }
    }

    record Reply(int Status, byte[] Data, string Type = "application/json");
    static Reply Json(object body, int status = 200) => new(status, JsonSerializer.SerializeToUtf8Bytes(body));
    static async Task Handle(TcpClient client, TcpListener server)
    {
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(25));
        var ct = timeout.Token;
        var stream = client.GetStream();
        using var buffer = new MemoryStream();
        byte[] chunk = new byte[8192];
        int end = -1;
        while (end < 0)
        {
            int n = await stream.ReadAsync(chunk, ct);
            if (n == 0)
                return;
            buffer.Write(chunk, 0, n);
            end = buffer.GetBuffer().AsSpan(0, (int)buffer.Length).IndexOf("\r\n\r\n"u8);
            if (end > 8192 || end < 0 && buffer.Length > 8192)
                return;
        }

        var lines = Encoding.ASCII.GetString(buffer.GetBuffer(), 0, end).Split("\r\n");
        var first = lines[0].Split(' ');
        var headers = lines.Skip(1).Select(s => s.Split(':', 2)).ToDictionary(p => p[0].Trim(), p => p[1].Trim(), StringComparer.OrdinalIgnoreCase);
        bool publicGuide = first.Length == 3 && first[0] == "GET" && first[1] == "/";
        if (headers.GetValueOrDefault("Host") != Address || headers.ContainsKey("Origin") || headers.ContainsKey("Transfer-Encoding") ||
            (!publicGuide && headers.ContainsKey("Sec-Fetch-Site")))
            return;
        int length = int.Parse(headers.GetValueOrDefault("Content-Length", "0"));
        if (length < 0 || length > 8388608 || buffer.Length - end - 4 > length)
            return;
        var body = new byte[length];
        int have = (int)buffer.Length - end - 4;
        Array.Copy(buffer.GetBuffer(), end + 4, body, 0, have);
        await stream.ReadExactlyAsync(body.AsMemory(have), ct);
        Reply reply;
        try
        {
            var data = JsonSerializer.Deserialize<JsonElement>(length == 0 ? "{}"u8.ToArray() : body);
            reply = await Application.Current.Dispatcher.InvokeAsync(() => Route(server, first, headers, data)).Task.Unwrap();
        }
        catch
        {
            reply = Json(new { error = "invalid_or_busy" }, 400);
        }

        if (listener != server)
            return;
        var head = $"HTTP/1.1 {reply.Status} {(reply.Status == 200 ? "OK" : "Error")}\r\nContent-Type: {reply.Type}\r\nContent-Length: {reply.Data.Length}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n";
        await stream.WriteAsync(Encoding.ASCII.GetBytes(head), ct);
        await stream.WriteAsync(reply.Data, ct);
    }

    static async Task<Reply> Route(TcpListener server, string[] request, Dictionary<string, string> headers, JsonElement args)
    {
        if (server != listener)
            return Json(new { error = "disabled" }, 403);
        string path = request[1];
        if (request[0] == "GET")
            return path switch
            {
                "/health" => Json(new { service = "DeskMosaic", version = 1 }),
                "/" => new(200, Encoding.UTF8.GetBytes(Resource("SKILL.md")), "text/plain; charset=utf-8"),
                "/skill.md" => new(200, Encoding.UTF8.GetBytes(Resource("SKILL.md")), "text/markdown; charset=utf-8"),
                "/openapi.json" => new(200, Encoding.UTF8.GetBytes(Resource("openapi.json"))),
                _ => Json(new { error = "not_found" }, 404)};
        if (request[0] != "POST" || !path.StartsWith("/api/v1/", StringComparison.Ordinal) || headers.GetValueOrDefault("Content-Type", "").Split(';')[0] != "application/json" || args.ValueKind != JsonValueKind.Object)
            return Json(new { error = "invalid_request" }, 400);
        var tool = path[8..];
        if (tool == "pair")
        {
            while (Attempts.TryPeek(out long t) && Environment.TickCount64 - t > 60000)
                Attempts.Dequeue();
            if (Attempts.Count >= 5)
                return Json(new { error = "retry_later" }, 429);
            Attempts.Enqueue(Environment.TickCount64);
            string password = args.GetProperty("password").GetString()!;
            if (Config.PasswordHash == "" || password.Length > 64 || Config.PasswordHash != Derive(password))
                return Json(new { error = "pairing_denied" }, 401);
            var token = Convert.ToHexString(RandomNumberGenerator.GetBytes(32));
            Config.Tokens.Add(Hash(token));
            Save();
            return Json(new { token });
        }

        var auth = headers.GetValueOrDefault("Authorization", "");
        if (!auth.StartsWith("Bearer ", StringComparison.Ordinal) || auth.Length != 71 || !Config.Tokens.Contains(Hash(auth[7..])))
            return Json(new { error = "unauthorized" }, 401);
        if (tool is "transcript" or "status" or "audio")
        {
            if (Translation is null)
                return tool == "status" ? Json(new { capture = false, running = false, recording = false }) : Json(new { error = "no_session" }, 409);
            var response = Translation(tool, args);
            if (tool == "audio")
            {
                var bytes = await Task.Run(() => Audio.Clip(args));
                return bytes is null ? Json(new { error = "range_unavailable" }, 416) : new(200, bytes, "audio/wav");
            }

            return Json(response);
        }

        if (tool is "books" or "history" or "undo" || Notebook is null)
            return Json(new { error = "not_found" }, 404);
        var result = await Notebook.AgentRequest(tool, args);
        return new(result.TryGetProperty("error", out _) ? 409 : 200, JsonSerializer.SerializeToUtf8Bytes(result));
    }
}
